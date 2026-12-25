/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* The indicator and its popover against FakeSystemBus. meson runs it under dbus-run-session: that private bus also
 * stands in for the system bus. Radios are sockets, and settings:// links open a script that records them. */

private FakeSystemBus bus;
private string scratch;
private int[] radios;
/* Whether the Wi-Fi radio a new rfkill reader is told about starts out blocked: -1 for no radio */
private int radio_blocked = -1;

private delegate bool Condition ();

private void wait_for (Condition condition) {
    var deadline = get_monotonic_time () + 8 * TimeSpan.SECOND;
    while (!condition ()) {
        assert (get_monotonic_time () < deadline);
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (1000);
        }
    }
}

/* For checking that something does not happen */
private void settle () {
    var until = get_monotonic_time () + 250 * TimeSpan.MILLISECOND;
    wait_for (() => get_monotonic_time () > until);
}

private Gtk.Widget[] all (Gtk.Widget root, Type type) {
    Gtk.Widget[] found = {};
    if (root.get_type ().is_a (type)) {
        found += root;
    }
    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        foreach (unowned var widget in all (child, type)) {
            found += widget;
        }
    }
    return found;
}

private T first<T> (Gtk.Widget root) {
    var found = all (root, typeof (T));
    assert (found.length > 0);
    return (T) found[0];
}

/* The popover's menu entry reading text, or null */
private Wingpanel.PopoverMenuItem? menu_item (Gtk.Widget root, string text) {
    foreach (unowned var widget in all (root, typeof (Wingpanel.PopoverMenuItem))) {
        foreach (unowned var label in all (widget, typeof (Gtk.Label))) {
            if (((Gtk.Label) label).label == text) {
                return (Wingpanel.PopoverMenuItem) widget;
            }
        }
    }
    return null;
}

/* The SettingsToggle whose label reads text, or null */
private Network.SettingsToggle? toggle_named (Gtk.Widget root, string text) {
    foreach (unowned var widget in all (root, typeof (Network.SettingsToggle))) {
        if (((Network.SettingsToggle) widget).text == text) {
            return (Network.SettingsToggle) widget;
        }
    }
    return null;
}

private Gtk.ToggleButton button_of (Network.SettingsToggle toggle) {
    return (Gtk.ToggleButton) toggle.get_first_child ();
}

private bool called (string entry) {
    foreach (var call in bus.calls ()) {
        if (call == entry) {
            return true;
        }
    }
    return false;
}

private string[] additions () {
    string[] found = {};
    foreach (var call in bus.calls ()) {
        if (call.has_prefix ("AddAndActivateConnection ")) {
            found += call;
        }
    }
    return found;
}

private int activation_count () {
    int count = 0;
    foreach (var call in bus.calls ()) {
        if (call.has_prefix ("ActivateConnection ")) {
            count++;
        }
    }
    return count;
}

private string opened_links () {
    string contents = "";
    try {
        FileUtils.get_contents (Path.build_filename (scratch, "opened"), out contents);
    } catch (FileError e) {
        return "";
    }
    return contents;
}

private void forget_opened_links () {
    FileUtils.remove (Path.build_filename (scratch, "opened"));
}

private void middle_click (Gtk.Widget widget) {
    var controllers = widget.observe_controllers ();
    for (uint i = 0; i < controllers.get_n_items (); i++) {
        var gesture = controllers.get_item (i) as Gtk.GestureClick;
        if (gesture != null && gesture.button == Gdk.BUTTON_MIDDLE) {
            gesture.pressed (1, 1, 1);
            return;
        }
    }
    assert_not_reached ();
}

private void radio_event (int fd, uint32 idx, uint8 type, uint8 op, bool soft, bool hard) {
    uint8 event[8] = {};
    Memory.copy (event, &idx, 4);
    event[4] = type;
    event[5] = op;
    event[6] = soft ? 1 : 0;
    event[7] = hard ? 1 : 0;
    assert (Posix.write (fd, event, 8) == 8);
}

private int open_radio () {
    int fds[2];
    assert (Posix.socketpair (Posix.AF_UNIX, Posix.SOCK_SEQPACKET, 0, fds) == 0);
    Posix.fcntl (fds[0], Posix.F_SETFL, Posix.O_NONBLOCK);
    radios += fds[0];
    if (radio_blocked >= 0) {
        radio_event (fds[0], 0, 1, 0, radio_blocked == 1, false);
    }
    return fds[1];
}

/* The next request written to the radio, as "type op soft", or "" */
private string radio_request (int fd) {
    uint8 event[8] = {};
    if (Posix.read (fd, event, 8) != 8) {
        return "";
    }
    return "%u %u %u".printf (event[4], event[5], event[6]);
}

private Gtk.Window show (Gtk.Widget widget) {
    var window = new Gtk.Window () { child = widget };
    window.present ();
    return window;
}

/* libnma's own dialog layout names an icon size GTK 4 doesn't have, which would otherwise end the test */
private void allow_libnma_critical () {
    Test.log_set_fatal_handler ((domain, level, message) => !("GtkIconSize" in message));
}

private Gtk.Dialog? dialog () {
    var toplevels = Gtk.Window.get_toplevels ();
    for (uint i = 0; i < toplevels.get_n_items (); i++) {
        var window = toplevels.get_item (i);
        if (window is Gtk.Dialog && ((Gtk.Widget) window).visible) {
            return (Gtk.Dialog) window;
        }
    }
    return null;
}

private void test_wired () {
    bus.reset ();
    var saved = bus.add_connection ("Home cable", "802-3-ethernet");
    var device = bus.add_device ("enp1s0", 1, 30); // disconnected
    bus.set_prop (device, DEVICE_IFACE, "AvailableConnections", FakeSystemBus.paths ({ saved }));
    bus.add_device ("veth12", 1, 100);
    bus.add_device ("virbr0", 14, 100);

    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);

    /* Virtual and unknown devices get no tile */
    assert (popover.network_interface.length () == 2);
    var ethernet = (Network.EtherInterface) popover.network_interface.nth_data (1);
    var toggle = toggle_named (ethernet, ethernet.display_title);
    assert (toggle != null);
    var button = button_of (toggle);
    wait_for (() => ethernet.state == Network.State.WIRED_UNPLUGGED);
    assert (!button.active && button.sensitive);
    assert (toggle.icon_name == "panel-network-wired-offline-symbolic");

    button.clicked ();
    wait_for (() => called ("ActivateConnection " + saved));

    bus.set_device_state (device, 40);
    wait_for (() => popover.state == Network.State.CONNECTING_WIRED);
    assert (button.active && toggle.icon_name == "panel-network-wired-acquiring-symbolic");

    bus.set_device_state (device, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_WIRED);
    assert (button.active && button.sensitive);
    assert (toggle.icon_name.has_prefix ("panel-network-wired-connected-symbolic"));

    button.clicked ();
    wait_for (() => called ("Disconnect " + device));

    bus.set_device_state (device, 20); // unavailable: no cable
    wait_for (() => !button.sensitive);
    assert (ethernet.state == Network.State.WIRED_UNPLUGGED);
    assert (toggle.icon_name == "panel-network-wired-no-route-symbolic");

    bus.set_device_state (device, 120);
    wait_for (() => popover.state == Network.State.FAILED);
    assert (!button.sensitive && !button.active);
    assert (toggle.icon_name == "panel-network-wired-error-symbolic");

    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (false));
    wait_for (() => popover.state == Network.State.DISCONNECTED_AIRPLANE_MODE);
    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (true));
    wait_for (() => popover.state == Network.State.FAILED);

    /* Two adapters get names that tell them apart, and unplugging one leaves the other */
    var second = bus.add_device ("enp2s0", 1, 100);
    wait_for (() => popover.network_interface.length () == 3);
    var one = popover.network_interface.nth_data (1).display_title;
    var two = popover.network_interface.nth_data (2).display_title;
    assert (one != two);
    assert (toggle_named (popover, two) != null);
    assert (popover.state == Network.State.CONNECTED_WIRED);

    bus.remove_device (second);
    wait_for (() => popover.network_interface.length () == 2);
    assert (all (popover, typeof (Network.EtherInterface)).length == 1);
    assert (popover.state == Network.State.FAILED);

    bus.remove_device (device);
    wait_for (() => popover.network_interface.length () == 1);
    assert (all (popover, typeof (Network.EtherInterface)).length == 0);
    assert (popover.state == Network.State.DISCONNECTED);
    window.destroy ();
}

private void modem_properties (string modem, int quality, int64 technology) {
    var changed = new VariantBuilder (new VariantType ("a{sv}"));
    if (quality >= 0) {
        changed.add ("{sv}", "SignalQuality", new Variant ("(ub)", (uint32) quality, true));
    }
    if (technology >= 0) {
        changed.add ("{sv}", "AccessTechnologies", FakeSystemBus.u ((uint32) technology));
    }
    bus.emit (modem, "org.freedesktop.DBus.Properties", "PropertiesChanged",
        new Variant ("(s@a{sv}@as)", MODEM_IFACE, changed.end (), new Variant.strv ({})));
}

private void test_modem () {
    bus.reset ();
    var modem = MM_PATH + "/Modem/0";
    bus.add (modem, MODEM_IFACE, "State", new Variant.int32 (8));
    var device = bus.add_device ("wwan0", 8, 30, modem);

    var popover = new Network.Widgets.PopoverWidget (false);
    var window = show (popover);
    var tile = (Network.ModemInterface) popover.network_interface.nth_data (1);
    var button = first<Gtk.ToggleButton> (tile);
    assert (tile.sensitive && !button.active);
    assert (button.icon_name == "panel-network-cellular-disconnected-symbolic");
    assert (popover.state == Network.State.FAILED_MOBILE);
    settle (); // let the ModemManager proxy come up

    button.active = true;
    wait_for (() => called ("ActivateConnection /"));

    bus.set_device_state (device, 50);
    wait_for (() => popover.state == Network.State.CONNECTING_MOBILE);
    assert (button.active && button.icon_name == "panel-network-cellular-acquiring-symbolic");

    bus.set_device_state (device, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_MOBILE_WEAK);
    assert (button.icon_name.has_prefix ("panel-network-cellular-connected-symbolic"));

    int[] signals = { 40, 70, 90 };
    Network.State[] states = { CONNECTED_MOBILE_OK, CONNECTED_MOBILE_GOOD, CONNECTED_MOBILE_EXCELLENT };
    for (int i = 0; i < signals.length; i++) {
        modem_properties (modem, signals[i], -1);
        wait_for (() => popover.state == states[i]);
        assert (tile.signal_quality == signals[i]);
    }

    uint32[] technologies = { 1 << 2, 1 << 4, 1 << 5, 1 << 8, 1 << 9, 1 << 14 };
    string[] names = { "G", "E", "3G", "H", "H+", "LTE" };
    for (int i = 0; i < names.length; i++) {
        modem_properties (modem, -1, technologies[i]);
        wait_for (() => popover.extra_info == names[i]);
    }
    /* POTS and combinations have no badge */
    modem_properties (modem, -1, 1);
    wait_for (() => popover.extra_info == null);
    modem_properties (modem, -1, 1 << 14);
    wait_for (() => popover.extra_info == "LTE");
    modem_properties (modem, -1, 3);
    wait_for (() => popover.extra_info == null);
    modem_properties (modem, -1, 1 << 14);
    wait_for (() => popover.extra_info == "LTE");

    button.active = false;
    wait_for (() => called ("Disconnect " + device));

    bus.set_device_state (device, 110);
    wait_for (() => !button.active && popover.state == Network.State.FAILED_MOBILE);

    /* A wired connection takes over the panel: the mobile badge goes with the modem */
    bus.set_device_state (device, 100);
    wait_for (() => popover.extra_info == "LTE");
    var cable = bus.add_device ("enp1s0", 1, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_WIRED);
    assert (popover.extra_info == null);

    bus.remove_device (cable);
    wait_for (() => popover.extra_info == "LTE");

    bus.set_device_state (device, 120);
    wait_for (() => !tile.sensitive);
    assert (button.icon_name == "panel-network-cellular-error-symbolic");
    window.destroy ();
}

private Network.WifiMenuItem? network_row (Gtk.Widget root, string name) {
    foreach (unowned var widget in all (root, typeof (Network.WifiMenuItem))) {
        var row = (Network.WifiMenuItem) widget;
        if (NM.Utils.ssid_to_utf8 (row.ssid.get_data ()) == name) {
            return row;
        }
    }
    return null;
}

private void activate_row (Network.WifiMenuItem row) {
    ((Gtk.ListBox) row.get_parent ()).row_activated (row);
}

private string row_icon (Network.WifiMenuItem row) {
    var images = all (row.child, typeof (Gtk.Image));
    return ((Gtk.Image) images[images.length - 1]).icon_name;
}

private void test_wifi_networks () {
    allow_libnma_critical ();
    bus.reset ();
    radios = {};
    var device = bus.add_device ("wlan0", 2, 30);
    var cafe = bus.add_access_point (device, "Cafe", 20);
    bus.add_access_point (device, "Home", 60, 0, 0x100 | 0x8); // PSK, CCMP
    bus.add_access_point (device, "Office", 40, 0, 0x200); // 802.1X

    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var wifi = (Network.WifiInterface) popover.network_interface.nth_data (1);
    var revealer = first<Gtk.Revealer> (wifi);
    wait_for (() => all (wifi, typeof (Network.WifiMenuItem)).length == 3);
    assert (revealer.reveal_child && wifi.hidden_sensitivity);

    /* Strongest first */
    var list = first<Gtk.ListBox> (wifi);
    assert (list.get_row_at_index (0) == network_row (wifi, "Home"));
    assert (list.get_row_at_index (2) == network_row (wifi, "Cafe"));
    assert (network_row (wifi, "Cafe").tooltip_text == "Unsecured");
    assert (network_row (wifi, "Home").tooltip_text == "WPA encrypted");
    assert (row_icon (network_row (wifi, "Cafe")) == "panel-network-wireless-signal-weak-symbolic");
    assert (row_icon (network_row (wifi, "Home")) == "panel-network-wireless-signal-good-symbolic");

    /* A second access point of the same network joins its row, which shows the stronger signal */
    var nearer = bus.add_access_point (device, "Cafe", 90);
    wait_for (() => network_row (wifi, "Cafe").strength == 90);
    assert (all (wifi, typeof (Network.WifiMenuItem)).length == 3);
    assert (network_row (wifi, "Cafe").ap.get_path () == nearer);
    bus.remove_access_point (device, nearer);
    wait_for (() => network_row (wifi, "Cafe").strength == 20);

    /* Opening the popover scans */
    popover.opened ();
    wait_for (() => called ("RequestScan " + device));
    popover.closed ();

    /* An open network connects at once */
    activate_row (network_row (wifi, "Cafe"));
    wait_for (() => called ("AddAndActivateConnection " + device));
    assert (bus.last_body ("AddAndActivateConnection").get_child_value (2).get_string () == cafe);
    assert (dialog () == null);

    /* A protected one asks first, and cancelling adds nothing */
    var before = additions ().length;
    activate_row (network_row (wifi, "Home"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.CANCEL);
    wait_for (() => dialog () == null);
    settle ();
    assert (additions ().length == before);

    activate_row (network_row (wifi, "Home"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => additions ().length == before + 1);
    assert (additions ()[before] == "AddAndActivateConnection " + device);
    var settings = bus.last_body ("AddAndActivateConnection").get_child_value (0);
    var security = settings.lookup_value ("802-11-wireless-security", null);
    assert (security.lookup_value ("key-mgmt", null).get_string () == "wpa-psk");

    before = additions ().length;
    activate_row (network_row (wifi, "Office"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => additions ().length == before + 1);
    settings = bus.last_body ("AddAndActivateConnection").get_child_value (0);
    security = settings.lookup_value ("802-11-wireless-security", null);
    assert (security.lookup_value ("key-mgmt", null).get_string () == "wpa-eap");
    assert (settings.lookup_value ("802-1x", null) != null);

    /* A network that goes away leaves the list */
    bus.remove_access_point (device, cafe);
    wait_for (() => network_row (wifi, "Cafe") == null);

    window.destroy ();
}

private void test_wifi_security_labels () {
    var blank = new Gtk.CheckButton ();
    bus.reset ();
    var device = bus.add_device ("wlan0", 2, 30);
    uint32[] flags = { 0x10, 0x20, 0x400, 0x800, 0x8 };
    string[] labels = {
        "40/64-bit WEP encrypted", "104/128-bit WEP encrypted", "WPA3 encrypted", "Passwordless encrypted", "Encrypted"
    };
    uint8[] strengths = { 10, 30, 55, 80, 100 };
    for (int i = 0; i < flags.length; i++) {
        bus.add_access_point (device, "net%d".printf (i), strengths[i], 0, flags[i]);
    }

    NM.Client client;
    try {
        client = new NM.Client ();
    } catch (Error e) {
        error (e.message);
    }
    var aps = ((NM.DeviceWifi) client.get_devices ()[0]).get_access_points ();
    assert (aps.length == flags.length);
    foreach (unowned var ap in aps.data) {
        var index = int.parse (NM.Utils.ssid_to_utf8 (ap.ssid.get_data ()).substring (3));
        var row = new Network.WifiMenuItem (ap, blank);
        assert (row.tooltip_text == labels[index]);
        string[] icons = { "weak", "ok", "good", "excellent", "excellent" };
        assert (row_icon (row) == "panel-network-wireless-signal-%s-symbolic".printf (icons[index]));

        var spinner = first<Gtk.Spinner> (row);
        row.active = true;
        row.state = NM.DeviceState.CONFIG;
        assert (spinner.spinning);
        row.state = NM.DeviceState.FAILED;
        assert (!spinner.spinning);
        var error_image = (Gtk.Image) all (row.child, typeof (Gtk.Image))[0];
        assert (error_image.visible && error_image.tooltip_text == "Unable to connect");
    }
}

private void test_wifi_states_and_switch () {
    bus.reset ();
    radios = {};
    var saved = bus.add_connection ("Home", "802-11-wireless", "Home");
    var device = bus.add_device ("wlan0", 2, 30);
    var home = bus.add_access_point (device, "Home", 90, 0, 0x100 | 0x8);

    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var wifi = (Network.WifiInterface) popover.network_interface.nth_data (1);
    var radio = radios[radios.length - 1];
    var wifi_switch = first<Granite.SwitchModelButton> (wifi);
    var revealer = first<Gtk.Revealer> (wifi);
    wait_for (() => network_row (wifi, "Home") != null);
    var row = network_row (wifi, "Home");

    /* A saved network is activated, not added again */
    activate_row (row);
    wait_for (() => called ("ActivateConnection " + saved));

    bus.set_device_state (device, 50);
    wait_for (() => popover.state == Network.State.CONNECTING_WIFI);

    bus.set_prop (device, WIRELESS_IFACE, "ActiveAccessPoint", FakeSystemBus.path (home));
    bus.set_device_state (device, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_WIFI_EXCELLENT && wifi.active_ap_name == "Home");
    assert (first<Gtk.CheckButton> (row).active);

    /* Already connected: choosing it again does nothing */
    var before = additions ().length;
    var activations = activation_count ();
    activate_row (row);
    settle ();
    assert (additions ().length == before && activation_count () == activations);

    uint8[] strengths = { 10, 40, 70 };
    Network.State[] states = { CONNECTED_WIFI_WEAK, CONNECTED_WIFI_OK, CONNECTED_WIFI_GOOD };
    for (int i = 0; i < states.length; i++) {
        bus.set_prop (home, AP_IFACE, "Strength", new Variant.byte (strengths[i]));
        /* The strength is read when the device reports a change */
        bus.set_device_state (device, 90);
        wait_for (() => popover.state == Network.State.CONNECTING_WIFI);
        bus.set_device_state (device, 100);
        wait_for (() => popover.state == states[i]);
    }

    /* Turning Wi-Fi off blocks the radio and tells NetworkManager */
    wifi_switch.active = false;
    wait_for (() => called ("Set WirelessEnabled false"));
    assert (radio_request (radio) == "1 3 1");

    radio_event (radio, 0, 1, 0, true, false);
    wait_for (() => !wifi_switch.active);
    assert (wifi_switch.sensitive);
    settle ();
    wifi_switch.active = true;
    wait_for (() => called ("Set WirelessEnabled true"));

    /* A hardware switch can't be undone from here */
    radio_event (radio, 0, 1, 2, false, true);
    wait_for (() => !wifi_switch.sensitive);
    assert (!wifi_switch.active);
    radio_event (radio, 0, 1, 1, false, false);
    wait_for (() => wifi_switch.sensitive && wifi_switch.active);

    bus.set_device_state (device, 20);
    wait_for (() => !revealer.reveal_child);
    assert (!wifi.hidden_sensitivity);
    assert (popover.state == Network.State.DISCONNECTED);

    bus.set_device_state (device, 120);
    wait_for (() => popover.state == Network.State.FAILED_WIFI);
    assert (!revealer.reveal_child);

    /* Coming back scans, and gives up on the spinner after a while */
    bus.set_device_state (device, 30);
    wait_for (() => popover.state == Network.State.DISCONNECTED);
    bus.set_device_state (device, 40);
    wait_for (() => popover.state == Network.State.CONNECTING_WIFI);
    var placeholder = first<Gtk.Stack> (wifi);
    assert (placeholder.visible_child_name == "scanning");
    wait_for (() => placeholder.visible_child_name == "no-aps");

    bus.remove_device (device);
    wait_for (() => popover.network_interface.length () == 1);
    assert (all (popover, typeof (Network.WifiInterface)).length == 0);
    window.destroy ();
}

private void test_hidden_network () {
    allow_libnma_critical ();
    bus.reset ();
    var device = bus.add_device ("wlan0", 2, 30);
    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var hidden = menu_item (popover, "Connect to Hidden Network…");
    assert (hidden != null && hidden.visible);

    hidden.clicked ();
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.CANCEL);
    wait_for (() => dialog () == null);
    settle ();
    assert (additions ().length == 0);

    hidden.clicked ();
    wait_for (() => dialog () != null);
    first<Gtk.Entry> (dialog ()).text = "Attic";
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => called ("AddAndActivateConnection " + device));
    var wireless = bus.last_body ("AddAndActivateConnection").get_child_value (0).lookup_value ("802-11-wireless", null);
    var name = wireless.lookup_value ("ssid", null).get_data_as_bytes ();
    assert (NM.Utils.ssid_to_utf8 (name.get_data ()) == "Attic");
    window.destroy ();
}

private void test_vpn () {
    bus.reset ();
    var office = bus.add_connection ("Office VPN", "vpn");
    var tunnel = bus.add_connection ("Tunnel", "wireguard");
    bus.add_connection ("Cable", "802-3-ethernet");
    var already = bus.activate (tunnel, "Tunnel", "wireguard", 2);

    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var vpn = (Network.VpnInterface) popover.network_interface.nth_data (0);
    wait_for (() => all (vpn, typeof (Network.VpnMenuItem)).length == 2);
    assert (vpn.visible);

    var office_toggle = toggle_named (vpn, "Office VPN");
    var tunnel_toggle = toggle_named (vpn, "Tunnel");
    var office_button = button_of (office_toggle);
    assert (tunnel_toggle.icon_name == "panel-network-vpn-connected-symbolic" && button_of (tunnel_toggle).active);
    assert (office_toggle.icon_name == "panel-network-vpn-disconnected-symbolic" && !office_button.active);
    wait_for (() => popover.secure);

    uint32[] wireguard_states = { 1, 3, 4, 0 };
    string[] wireguard_icons = { "acquiring", "disconnected", "disconnected", "error" };
    for (int i = 0; i < wireguard_states.length; i++) {
        bus.set_active_state (already, wireguard_states[i]);
        wait_for (() => tunnel_toggle.icon_name == "panel-network-vpn-%s-symbolic".printf (wireguard_icons[i]));
        assert (button_of (tunnel_toggle).active == (i == 0));
        wait_for (() => !popover.secure);
    }

    /* Choosing the connected one disconnects it, any other one connects */
    bus.set_active_state (already, 2);
    wait_for (() => button_of (tunnel_toggle).active);
    button_of (tunnel_toggle).clicked ();
    wait_for (() => called ("DeactivateConnection " + already));
    bus.deactivate (already);
    wait_for (() => !button_of (tunnel_toggle).active);
    assert (tunnel_toggle.icon_name == "panel-network-vpn-disconnected-symbolic");

    office_button.clicked ();
    wait_for (() => called ("ActivateConnection " + office));

    var active = bus.activate (office, "Office VPN", "vpn", 1, 1);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-acquiring-symbolic");
    assert (office_button.active && !popover.secure);
    bus.set_vpn_state (active, 5);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-connected-symbolic" && popover.secure);
    bus.set_vpn_state (active, 6);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-error-symbolic");
    assert (!office_button.active);
    wait_for (() => !popover.secure);
    bus.set_vpn_state (active, 7);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-disconnected-symbolic");
    bus.deactivate (active);
    settle ();

    bus.rename_connection (office, "Work VPN", "vpn");
    wait_for (() => office_toggle.text == "Work VPN");

    bus.remove_connection (office);
    wait_for (() => all (vpn, typeof (Network.VpnMenuItem)).length == 1);
    bus.remove_connection (tunnel);
    wait_for (() => !vpn.visible);
    bus.add_connection ("New VPN", "vpn");
    wait_for (() => vpn.visible && toggle_named (vpn, "New VPN") != null);
    window.destroy ();
}

private void test_airplane_and_settings_links () {
    bus.reset ();
    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var airplane = toggle_named (popover, "Airplane Mode");

    var action = new SimpleAction.stateful ("airplane-mode", null, new Variant.boolean (false));
    popover.action_group.add_action (action);
    action.set_state (new Variant.boolean (true));
    assert (airplane.icon_name == "panel-network-airplane-mode-symbolic");
    action.set_state (new Variant.boolean (false));
    assert (airplane.icon_name == "panel-network-airplane-mode-disabled-symbolic");

    int shown = 0;
    popover.settings_shown.connect (() => shown++);
    forget_opened_links ();
    menu_item (popover, "Network Settings…").clicked ();
    assert (shown == 1);
    wait_for (() => opened_links () == "settings://network\n");

    /* Middle-click on a tile opens its own page */
    forget_opened_links ();
    var gtk_popover = new Gtk.Popover ();
    var toggle = new Network.SettingsToggle () { settings_uri = "settings://network/vpn" };
    gtk_popover.child = toggle;
    middle_click (toggle);
    wait_for (() => opened_links () == "settings://network/vpn\n");
    window.destroy ();
}

private void test_indicator () {
    bus.reset ();
    radios = {};
    radio_blocked = 0;
    forget_opened_links ();
    var saved = bus.add_connection ("Home cable", "802-3-ethernet");
    var device = bus.add_device ("enp1s0", 1, 100);
    bus.set_prop (device, DEVICE_IFACE, "AvailableConnections", FakeSystemBus.paths ({ saved }));

    var indicator = get_indicator (Module.open (null, 0), Wingpanel.ServerType.SESSION);
    assert (indicator.code_name == Wingpanel.Indicator.NETWORK && indicator.visible);
    var display = indicator.get_display_widget ();
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    var window = show (popover);
    var image = first<Gtk.Image> (display);
    var radio = radios[0];

    wait_for (() => image.icon_name == "panel-network-wired-connected-symbolic");
    assert (display.tooltip_markup.has_prefix ("Connected to"));
    assert ("Middle-click to turn airplane mode on" in display.tooltip_markup);

    bus.set_device_state (device, 40);
    wait_for (() => display.tooltip_markup.has_prefix ("Connecting to"));
    bus.set_device_state (device, 120);
    wait_for (() => display.tooltip_markup.has_prefix ("Failed to connect"));
    bus.set_device_state (device, 20);
    wait_for (() => display.tooltip_markup.has_prefix ("Disconnected"));

    middle_click (display);
    string[] requests = {};
    for (var request = radio_request (radio); request != ""; request = radio_request (radio)) {
        requests += request;
    }
    assert (string.joinv (",", requests) == "1 3 1,3 3 1,4 3 1,5 3 1");

    radio_event (radio, 0, 1, 2, true, false);
    var airplane = toggle_named (popover, "Airplane Mode");
    wait_for (() => airplane.icon_name == "panel-network-airplane-mode-symbolic");
    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (false));
    wait_for (() => image.icon_name == "panel-network-airplane-mode-symbolic");
    assert (display.tooltip_markup.has_prefix ("Disconnected"));
    assert ("Middle-click to turn airplane mode off" in display.tooltip_markup);
    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (true));

    var wifi = bus.add_device ("wlan0", 2, 30);
    var home = bus.add_access_point (wifi, "Home", 90);
    bus.set_device_state (device, 30);
    bus.set_prop (wifi, WIRELESS_IFACE, "ActiveAccessPoint", FakeSystemBus.path (home));
    bus.set_device_state (wifi, 50);
    wait_for (() => display.tooltip_markup.has_prefix ("Connecting to “Home”"));
    bus.set_device_state (wifi, 100);
    wait_for (() => display.tooltip_markup.has_prefix ("Connected to “Home”"));

    indicator.opened ();
    wait_for (() => called ("RequestScan " + wifi));
    indicator.closed ();

    /* A radio coming or going changes what airplane mode means */
    radio_event (radio, 0, 1, 1, false, false);
    wait_for (() => airplane.icon_name == "panel-network-airplane-mode-symbolic");
    radio_event (radio, 1, 1, 0, false, false);
    wait_for (() => airplane.icon_name == "panel-network-airplane-mode-disabled-symbolic");
    window.destroy ();
    radio_blocked = -1;
}

private void test_started_in_airplane_mode () {
    bus.reset ();
    radio_blocked = 1;
    var indicator = new Network.Indicator (true);
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    var airplane = toggle_named (popover, "Airplane Mode");
    assert (airplane.icon_name == "panel-network-airplane-mode-symbolic");
    var window = show (popover);
    wait_for (() => button_of (airplane).active);
    window.destroy ();
    radio_blocked = -1;
}

private void test_greeter_indicator () {
    bus.reset ();
    bus.add_device ("wlan0", 2, 30);
    var indicator = new Network.Indicator (false);
    var display = indicator.get_display_widget ();
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();

    /* On the login screen there's nothing to open, and no middle-click hint */
    wait_for (() => display.tooltip_markup == "Disconnected");
    foreach (unowned var widget in all (popover, typeof (Wingpanel.PopoverMenuItem))) {
        assert_not_reached ();
    }
    assert (popover.network_interface.length () == 2);
}

private void write_executable (string name, string contents) throws Error {
    var file = Path.build_filename (scratch, name);
    FileUtils.set_contents (file, contents);
    FileUtils.chmod (file, 0755);
}

private void install_fake_handlers () throws Error {
    scratch = DirUtils.make_tmp ("network-test-XXXXXX");
    var applications = Path.build_filename (scratch, "applications");
    DirUtils.create_with_parents (applications, 0700);
    var opened = Path.build_filename (scratch, "opened");
    write_executable ("settings", "#!/bin/sh\necho \"$1\" >> '%s'\n".printf (opened));
    FileUtils.set_contents (Path.build_filename (applications, "fake-settings.desktop"),
        "[Desktop Entry]\nType=Application\nName=Settings\nExec=%s/settings %%u\nMimeType=x-scheme-handler/settings;\n"
        .printf (scratch));
    FileUtils.set_contents (Path.build_filename (applications, "mimeapps.list"),
        "[Default Applications]\nx-scheme-handler/settings=fake-settings.desktop\n");

    Environment.set_variable ("XDG_DATA_HOME", scratch, true);
    Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (scratch, "config"), true);
    Environment.set_variable ("XDG_CACHE_HOME", Path.build_filename (scratch, "cache"), true);
}

int main (string[] args) {
    /* Before anything reads them */
    try {
        install_fake_handlers ();
    } catch (Error e) {
        error (e.message);
    }
    var address = Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS");
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", address, true);
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    Environment.set_variable ("LANGUAGE", "C", true);
    Environment.set_variable ("GDK_DEBUG", "no-portals", true);
    RFKillManager.opener = open_radio;

    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    if (!Gtk.init_check ()) {
        return 77;
    }

    DBusConnection system;
    try {
        bus = new FakeSystemBus (address);
        system = Bus.get_sync (BusType.SYSTEM);
    } catch (Error e) {
        error (e.message);
    }

    Test.add_func ("/plugin/wired", test_wired);
    Test.add_func ("/plugin/modem", test_modem);
    Test.add_func ("/plugin/wifi/networks", test_wifi_networks);
    Test.add_func ("/plugin/wifi/security-labels", test_wifi_security_labels);
    Test.add_func ("/plugin/wifi/states", test_wifi_states_and_switch);
    Test.add_func ("/plugin/wifi/hidden", test_hidden_network);
    Test.add_func ("/plugin/vpn", test_vpn);
    Test.add_func ("/plugin/links", test_airplane_and_settings_links);
    Test.add_func ("/plugin/indicator", test_indicator);
    Test.add_func ("/plugin/indicator/greeter", test_greeter_indicator);
    Test.add_func ("/plugin/indicator/airplane-at-start", test_started_in_airplane_mode);
    var status = Test.run ();
    /* The private bus goes away with the test: that must not end it first */
    system.exit_on_close = false;
    return status;
}
