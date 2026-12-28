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
        assert_true (get_monotonic_time () < deadline);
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
    assert_cmpint ((int) found.length, CompareOperator.GT, 0);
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
    assert_cmpint ((int) Posix.write (fd, event, 8), CompareOperator.EQ, 8);
}

private int open_radio () {
    int fds[2];
    assert_cmpint ((int) Posix.socketpair (Posix.AF_UNIX, Posix.SOCK_SEQPACKET, 0, fds), CompareOperator.EQ, 0);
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
    GLib.Test.log_set_fatal_handler ((domain, level, message) => !("GtkIconSize" in message));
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
    var saved = bus.add_connection ("Home cable", "802-3-ethernet");
    var device = bus.add_device ("enp1s0", 1, 30); // disconnected
    bus.set_prop (device, DEVICE_IFACE, "AvailableConnections", FakeSystemBus.paths ({ saved }));
    bus.add_device ("veth12", 1, 100);
    bus.add_device ("virbr0", 14, 100);

    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
    var window = show (popover);

    /* Virtual and unknown devices get no tile */
    assert_cmpint ((int) popover.network_interface.length (), CompareOperator.EQ, 2);
    var ethernet = (Network.EtherInterface) popover.network_interface.nth_data (1);
    var toggle = toggle_named (ethernet, ethernet.display_title);
    assert_nonnull (toggle);
    var button = button_of (toggle);
    wait_for (() => ethernet.state == Network.State.WIRED_UNPLUGGED);
    assert_false (button.active);
    assert_true (button.sensitive);
    assert_cmpstr (toggle.icon_name, CompareOperator.EQ, "panel-network-wired-offline-symbolic");

    button.clicked ();
    wait_for (() => called ("ActivateConnection " + saved));

    bus.set_device_state (device, 40);
    wait_for (() => popover.state == Network.State.CONNECTING_WIRED);
    assert_true (button.active);
    assert_cmpstr (toggle.icon_name, CompareOperator.EQ, "panel-network-wired-acquiring-symbolic");

    bus.set_device_state (device, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_WIRED);
    assert_true (button.active);
    assert_true (button.sensitive);
    assert_true (toggle.icon_name.has_prefix ("panel-network-wired-connected-symbolic"));

    button.clicked ();
    wait_for (() => called ("Disconnect " + device));

    bus.set_device_state (device, 20); // unavailable: no cable
    wait_for (() => !button.sensitive);
    assert_true (ethernet.state == Network.State.WIRED_UNPLUGGED);
    assert_cmpstr (toggle.icon_name, CompareOperator.EQ, "panel-network-wired-no-route-symbolic");

    bus.set_device_state (device, 120);
    wait_for (() => popover.state == Network.State.FAILED);
    assert_false (button.sensitive);
    assert_false (button.active);
    assert_cmpstr (toggle.icon_name, CompareOperator.EQ, "panel-network-wired-error-symbolic");

    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (false));
    wait_for (() => popover.state == Network.State.DISCONNECTED_AIRPLANE_MODE);
    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (true));
    wait_for (() => popover.state == Network.State.FAILED);

    /* Two adapters get names that tell them apart, and unplugging one leaves the other */
    var second = bus.add_device ("enp2s0", 1, 100);
    wait_for (() => popover.network_interface.length () == 3);
    var one = popover.network_interface.nth_data (1).display_title;
    var two = popover.network_interface.nth_data (2).display_title;
    assert_true (one != two);
    assert_nonnull (toggle_named (popover, two));
    assert_true (popover.state == Network.State.CONNECTED_WIRED);

    bus.remove_device (second);
    wait_for (() => popover.network_interface.length () == 2);
    assert_cmpint ((int) all (popover, typeof (Network.EtherInterface)).length, CompareOperator.EQ, 1);
    assert_true (popover.state == Network.State.FAILED);

    bus.remove_device (device);
    wait_for (() => popover.network_interface.length () == 1);
    assert_cmpint ((int) all (popover, typeof (Network.EtherInterface)).length, CompareOperator.EQ, 0);
    assert_true (popover.state == Network.State.DISCONNECTED);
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
    var modem = MM_PATH + "/Modem/0";
    bus.add (modem, MODEM_IFACE, "State", new Variant.int32 (8));
    var device = bus.add_device ("wwan0", 8, 30, modem);

    var popover = new Network.Widgets.PopoverWidget (false);
    wait_for (() => popover.loaded);
    var window = show (popover);
    var tile = (Network.ModemInterface) popover.network_interface.nth_data (1);
    var button = first<Gtk.ToggleButton> (tile);
    assert_true (tile.sensitive);
    assert_false (button.active);
    assert_cmpstr (button.icon_name, CompareOperator.EQ, "panel-network-cellular-disconnected-symbolic");
    assert_true (popover.state == Network.State.FAILED_MOBILE);
    settle (); // let the ModemManager proxy come up

    button.active = true;
    wait_for (() => called ("ActivateConnection /"));

    bus.set_device_state (device, 50);
    wait_for (() => popover.state == Network.State.CONNECTING_MOBILE);
    assert_true (button.active);
    assert_cmpstr (button.icon_name, CompareOperator.EQ, "panel-network-cellular-acquiring-symbolic");

    bus.set_device_state (device, 100);
    wait_for (() => popover.state == Network.State.CONNECTED_MOBILE_WEAK);
    assert_true (button.icon_name.has_prefix ("panel-network-cellular-connected-symbolic"));

    int[] signals = { 40, 70, 90 };
    Network.State[] states = { CONNECTED_MOBILE_OK, CONNECTED_MOBILE_GOOD, CONNECTED_MOBILE_EXCELLENT };
    for (int i = 0; i < signals.length; i++) {
        modem_properties (modem, signals[i], -1);
        wait_for (() => popover.state == states[i]);
        assert_true (tile.signal_quality == signals[i]);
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
    assert_null (popover.extra_info);

    bus.remove_device (cable);
    wait_for (() => popover.extra_info == "LTE");

    bus.set_device_state (device, 120);
    wait_for (() => !tile.sensitive);
    assert_cmpstr (button.icon_name, CompareOperator.EQ, "panel-network-cellular-error-symbolic");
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
    wait_for (() => popover.loaded);
    var window = show (popover);
    var wifi = (Network.WifiInterface) popover.network_interface.nth_data (1);
    var revealer = first<Gtk.Revealer> (wifi);
    wait_for (() => all (wifi, typeof (Network.WifiMenuItem)).length == 3);
    assert_true (revealer.reveal_child);
    assert_true (wifi.hidden_sensitivity);

    /* Strongest first */
    var list = first<Gtk.ListBox> (wifi);
    assert_true (list.get_row_at_index (0) == network_row (wifi, "Home"));
    assert_true (list.get_row_at_index (2) == network_row (wifi, "Cafe"));
    assert_cmpstr (network_row (wifi, "Cafe").tooltip_text, CompareOperator.EQ, "Unsecured");
    assert_cmpstr (network_row (wifi, "Home").tooltip_text, CompareOperator.EQ, "WPA encrypted");
    assert_cmpstr (row_icon (network_row (wifi, "Cafe")), CompareOperator.EQ, "panel-network-wireless-signal-weak-symbolic");
    assert_cmpstr (row_icon (network_row (wifi, "Home")), CompareOperator.EQ, "panel-network-wireless-signal-good-symbolic");

    /* A second access point of the same network joins its row, which shows the stronger signal */
    var nearer = bus.add_access_point (device, "Cafe", 90);
    wait_for (() => network_row (wifi, "Cafe").strength == 90);
    assert_cmpint ((int) all (wifi, typeof (Network.WifiMenuItem)).length, CompareOperator.EQ, 3);
    assert_cmpstr (network_row (wifi, "Cafe").ap.get_path (), CompareOperator.EQ, nearer);
    bus.remove_access_point (device, nearer);
    wait_for (() => network_row (wifi, "Cafe").strength == 20);

    /* Opening the popover scans */
    popover.opened ();
    wait_for (() => called ("RequestScan " + device));
    popover.closed ();

    /* An open network connects at once */
    activate_row (network_row (wifi, "Cafe"));
    wait_for (() => called ("AddAndActivateConnection " + device));
    assert_cmpstr (bus.last_body ("AddAndActivateConnection").get_child_value (2).get_string (), CompareOperator.EQ, cafe);
    assert_null (dialog ());

    /* A protected one asks first, and cancelling adds nothing */
    var before = additions ().length;
    activate_row (network_row (wifi, "Home"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.CANCEL);
    wait_for (() => dialog () == null);
    settle ();
    assert_cmpint ((int) additions ().length, CompareOperator.EQ, before);

    activate_row (network_row (wifi, "Home"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => additions ().length == before + 1);
    assert_cmpstr (additions ()[before], CompareOperator.EQ, "AddAndActivateConnection " + device);
    var settings = bus.last_body ("AddAndActivateConnection").get_child_value (0);
    var security = settings.lookup_value ("802-11-wireless-security", null);
    assert_cmpstr (security.lookup_value ("key-mgmt", null).get_string (), CompareOperator.EQ, "wpa-psk");

    before = additions ().length;
    activate_row (network_row (wifi, "Office"));
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => additions ().length == before + 1);
    settings = bus.last_body ("AddAndActivateConnection").get_child_value (0);
    security = settings.lookup_value ("802-11-wireless-security", null);
    assert_cmpstr (security.lookup_value ("key-mgmt", null).get_string (), CompareOperator.EQ, "wpa-eap");
    assert_nonnull (settings.lookup_value ("802-1x", null));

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
    assert_cmpint ((int) aps.length, CompareOperator.EQ, flags.length);
    foreach (unowned var ap in aps.data) {
        var index = int.parse (NM.Utils.ssid_to_utf8 (ap.ssid.get_data ()).substring (3));
        var row = new Network.WifiMenuItem (ap, blank);
        assert_cmpstr (row.tooltip_text, CompareOperator.EQ, labels[index]);
        string[] icons = { "weak", "ok", "good", "excellent", "excellent" };
        assert_cmpstr (row_icon (row), CompareOperator.EQ, "panel-network-wireless-signal-%s-symbolic".printf (icons[index]));

        var spinner = first<Gtk.Spinner> (row);
        row.active = true;
        row.state = NM.DeviceState.CONFIG;
        assert_true (spinner.spinning);
        row.state = NM.DeviceState.FAILED;
        assert_false (spinner.spinning);
        var error_image = (Gtk.Image) all (row.child, typeof (Gtk.Image))[0];
        assert_true (error_image.visible);
        assert_cmpstr (error_image.tooltip_text, CompareOperator.EQ, "Unable to connect");
    }
}

private void test_wifi_states_and_switch () {
    radios = {};
    var saved = bus.add_connection ("Home", "802-11-wireless", "Home");
    var device = bus.add_device ("wlan0", 2, 30);
    var home = bus.add_access_point (device, "Home", 90, 0, 0x100 | 0x8);

    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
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
    assert_true (first<Gtk.CheckButton> (row).active);

    /* Already connected: choosing it again does nothing */
    var before = additions ().length;
    var activations = activation_count ();
    activate_row (row);
    settle ();
    assert_cmpint ((int) additions ().length, CompareOperator.EQ, before);
    assert_true (activation_count () == activations);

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
    assert_cmpstr (radio_request (radio), CompareOperator.EQ, "1 3 1");

    radio_event (radio, 0, 1, 0, true, false);
    wait_for (() => !wifi_switch.active);
    assert_true (wifi_switch.sensitive);
    settle ();
    wifi_switch.active = true;
    wait_for (() => called ("Set WirelessEnabled true"));

    /* A hardware switch can't be undone from here */
    radio_event (radio, 0, 1, 2, false, true);
    wait_for (() => !wifi_switch.sensitive);
    assert_false (wifi_switch.active);
    radio_event (radio, 0, 1, 1, false, false);
    wait_for (() => wifi_switch.sensitive && wifi_switch.active);

    bus.set_device_state (device, 20);
    wait_for (() => !revealer.reveal_child);
    assert_false (wifi.hidden_sensitivity);
    assert_true (popover.state == Network.State.DISCONNECTED);

    bus.set_device_state (device, 120);
    wait_for (() => popover.state == Network.State.FAILED_WIFI);
    assert_false (revealer.reveal_child);

    /* Coming back scans, and gives up on the spinner after a while */
    bus.set_device_state (device, 30);
    wait_for (() => popover.state == Network.State.DISCONNECTED);
    bus.set_device_state (device, 40);
    wait_for (() => popover.state == Network.State.CONNECTING_WIFI);
    var placeholder = first<Gtk.Stack> (wifi);
    assert_cmpstr (placeholder.visible_child_name, CompareOperator.EQ, "scanning");
    wait_for (() => placeholder.visible_child_name == "no-aps");

    bus.remove_device (device);
    wait_for (() => popover.network_interface.length () == 1);
    assert_cmpint ((int) all (popover, typeof (Network.WifiInterface)).length, CompareOperator.EQ, 0);
    window.destroy ();
}

private void test_hidden_network () {
    allow_libnma_critical ();
    bus.reset ();
    var device = bus.add_device ("wlan0", 2, 30);
    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
    var window = show (popover);
    var hidden = menu_item (popover, "Connect to Hidden Network…");
    assert_nonnull (hidden);
    assert_true (hidden.visible);

    hidden.clicked ();
    wait_for (() => dialog () != null);
    dialog ().response (Gtk.ResponseType.CANCEL);
    wait_for (() => dialog () == null);
    settle ();
    assert_cmpint ((int) additions ().length, CompareOperator.EQ, 0);

    hidden.clicked ();
    wait_for (() => dialog () != null);
    first<Gtk.Entry> (dialog ()).text = "Attic";
    dialog ().response (Gtk.ResponseType.OK);
    wait_for (() => called ("AddAndActivateConnection " + device));
    var wireless = bus.last_body ("AddAndActivateConnection").get_child_value (0).lookup_value ("802-11-wireless", null);
    var name = wireless.lookup_value ("ssid", null).get_data_as_bytes ();
    assert_cmpstr (NM.Utils.ssid_to_utf8 (name.get_data ()), CompareOperator.EQ, "Attic");
    window.destroy ();
}

private void test_vpn () {
    var office = bus.add_connection ("Office VPN", "vpn");
    var tunnel = bus.add_connection ("Tunnel", "wireguard");
    bus.add_connection ("Cable", "802-3-ethernet");
    var already = bus.activate (tunnel, "Tunnel", "wireguard", 2);

    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
    var window = show (popover);
    var vpn = (Network.VpnInterface) popover.network_interface.nth_data (0);
    wait_for (() => all (vpn, typeof (Network.VpnMenuItem)).length == 2);
    assert_true (vpn.visible);

    var office_toggle = toggle_named (vpn, "Office VPN");
    var tunnel_toggle = toggle_named (vpn, "Tunnel");
    var office_button = button_of (office_toggle);
    assert_cmpstr (tunnel_toggle.icon_name, CompareOperator.EQ, "panel-network-vpn-connected-symbolic");
    assert_true (button_of (tunnel_toggle).active);
    assert_cmpstr (office_toggle.icon_name, CompareOperator.EQ, "panel-network-vpn-disconnected-symbolic");
    assert_false (office_button.active);
    wait_for (() => popover.secure);

    uint32[] wireguard_states = { 1, 3, 4, 0 };
    string[] wireguard_icons = { "acquiring", "disconnected", "disconnected", "error" };
    for (int i = 0; i < wireguard_states.length; i++) {
        bus.set_active_state (already, wireguard_states[i]);
        wait_for (() => tunnel_toggle.icon_name == "panel-network-vpn-%s-symbolic".printf (wireguard_icons[i]));
        assert_true (button_of (tunnel_toggle).active == (i == 0));
        wait_for (() => !popover.secure);
    }

    /* Choosing the connected one disconnects it, any other one connects */
    bus.set_active_state (already, 2);
    wait_for (() => button_of (tunnel_toggle).active);
    button_of (tunnel_toggle).clicked ();
    wait_for (() => called ("DeactivateConnection " + already));
    bus.deactivate (already);
    wait_for (() => !button_of (tunnel_toggle).active);
    assert_cmpstr (tunnel_toggle.icon_name, CompareOperator.EQ, "panel-network-vpn-disconnected-symbolic");

    office_button.clicked ();
    wait_for (() => called ("ActivateConnection " + office));

    var active = bus.activate (office, "Office VPN", "vpn", 1, 1);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-acquiring-symbolic");
    assert_true (office_button.active);
    assert_false (popover.secure);
    bus.set_vpn_state (active, 5);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-connected-symbolic" && popover.secure);
    bus.set_vpn_state (active, 6);
    wait_for (() => office_toggle.icon_name == "panel-network-vpn-error-symbolic");
    assert_false (office_button.active);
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
    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
    var window = show (popover);
    var airplane = toggle_named (popover, "Airplane Mode");

    var action = new SimpleAction.stateful ("airplane-mode", null, new Variant.boolean (false));
    popover.action_group.add_action (action);
    action.set_state (new Variant.boolean (true));
    assert_cmpstr (airplane.icon_name, CompareOperator.EQ, "panel-network-airplane-mode-symbolic");
    action.set_state (new Variant.boolean (false));
    assert_cmpstr (airplane.icon_name, CompareOperator.EQ, "panel-network-airplane-mode-disabled-symbolic");

    int shown = 0;
    popover.settings_shown.connect (() => shown++);
    forget_opened_links ();
    menu_item (popover, "Network Settings…").clicked ();
    assert_cmpint ((int) shown, CompareOperator.EQ, 1);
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
    radios = {};
    radio_blocked = 0;
    forget_opened_links ();
    var saved = bus.add_connection ("Home cable", "802-3-ethernet");
    var device = bus.add_device ("enp1s0", 1, 100);
    bus.set_prop (device, DEVICE_IFACE, "AvailableConnections", FakeSystemBus.paths ({ saved }));

    var indicator = get_indicator (Module.open (null, 0), Wingpanel.ServerType.SESSION);
    assert_true (indicator.code_name == Wingpanel.Indicator.NETWORK);
    assert_true (indicator.visible);
    var display = indicator.get_display_widget ();
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    wait_for (() => popover.loaded);
    var window = show (popover);
    var image = first<Gtk.Image> (display);
    var radio = radios[0];

    wait_for (() => image.icon_name == "panel-network-wired-connected-symbolic");
    assert_true (display.tooltip_markup.has_prefix ("Connected to"));
    assert_true ("Middle-click to turn airplane mode on" in display.tooltip_markup);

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
    assert_cmpstr (string.joinv (",", requests), CompareOperator.EQ, "1 3 1,3 3 1,4 3 1,5 3 1");

    radio_event (radio, 0, 1, 2, true, false);
    var airplane = toggle_named (popover, "Airplane Mode");
    wait_for (() => airplane.icon_name == "panel-network-airplane-mode-symbolic");
    bus.set_prop (NM_PATH, NM_IFACE, "NetworkingEnabled", FakeSystemBus.yes (false));
    wait_for (() => image.icon_name == "panel-network-airplane-mode-symbolic");
    assert_true (display.tooltip_markup.has_prefix ("Disconnected"));
    assert_true ("Middle-click to turn airplane mode off" in display.tooltip_markup);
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
    radio_blocked = 1;
    var indicator = new Network.Indicator (true);
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    wait_for (() => popover.loaded);
    var airplane = toggle_named (popover, "Airplane Mode");
    assert_cmpstr (airplane.icon_name, CompareOperator.EQ, "panel-network-airplane-mode-symbolic");
    var window = show (popover);
    wait_for (() => button_of (airplane).active);
    window.destroy ();
    radio_blocked = -1;
}

private void test_greeter_indicator () {
    bus.add_device ("wlan0", 2, 30);
    var indicator = new Network.Indicator (false);
    var display = indicator.get_display_widget ();
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    wait_for (() => popover.loaded);

    /* On the login screen there's nothing to open, and no middle-click hint */
    wait_for (() => display.tooltip_markup == "Disconnected");
    foreach (unowned var widget in all (popover, typeof (Wingpanel.PopoverMenuItem))) {
        assert_not_reached ();
    }
    assert_cmpint ((int) popover.network_interface.length (), CompareOperator.EQ, 2);
}

/* Updates of the Wi-Fi section, each of which says what it settled on */
private int wifi_updates;

private void count_wifi_updates () {
    wifi_updates = 0;
    Log.set_default_handler ((domain, level, message) => {
        if ("New network state" in message) {
            wifi_updates++;
        }
    });
}

private int scans () {
    int count = 0;
    foreach (var call in bus.calls ()) {
        if (call.has_prefix ("RequestScan ")) {
            count++;
        }
    }
    return count;
}

private uint rows_in (Gtk.Widget root) {
    return all (root, typeof (Network.WifiMenuItem)).length;
}

private Network.WifiInterface wifi_of (Network.Widgets.PopoverWidget popover) {
    wait_for (() => popover.network_interface.length () == 2);
    return (Network.WifiInterface) popover.network_interface.nth_data (1);
}

/* Popovers of earlier cases live on and follow the fake too: counting needs a process of its own */
private bool alone () {
    if (GLib.Test.subprocess ()) {
        return true;
    }
    GLib.Test.trap_subprocess (null, 0, 0);
    GLib.Test.trap_assert_passed ();
    return false;
}

/* The first widgets of a process take GTK tens of milliseconds by themselves: not what is measured here */
private void warm_up () {
    var popover = new Network.Widgets.PopoverWidget (true);
    wait_for (() => popover.loaded);
    settle ();
}

private void test_load_does_not_block () {
    if (!alone ()) {
        return;
    }
    bus.add_device ("enp1s0", 1, 100);
    warm_up ();
    bus.delay ("GetManagedObjects", "/org/freedesktop", 400);

    var stall = new Test.Stall ();
    var popover = new Network.Widgets.PopoverWidget (true);
    assert_true (stall.finish (900) < Test.Stall.LIMIT_MS);
    wait_for (() => popover.network_interface.length () == 2);
    wait_for (() => popover.state == Network.State.CONNECTED_WIRED);
}

/* The network monitor asks NetworkManager for its properties, synchronously: not on the main loop */
private void test_monitor_does_not_block () {
    if (!alone ()) {
        return;
    }
    warm_up ();
    bus.delay ("GetAll", NM_PATH, 400);

    var stall = new Test.Stall ();
    var indicator = new Network.Indicator (true);
    assert_true (stall.finish (900) < Test.Stall.LIMIT_MS);
    assert_nonnull (indicator);
}

private void test_wifi_burst () {
    if (!alone ()) {
        return;
    }
    var device = bus.add_device ("wlan0", 2, 100);
    for (int i = 0; i < 40; i++) {
        bus.add_access_point (device, "net%d".printf (i), 50);
    }

    count_wifi_updates ();
    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var wifi = wifi_of (popover);
    wait_for (() => rows_in (wifi) == 40);
    settle ();
    assert_cmpint (wifi_updates, CompareOperator.LE, 3);

    /* Access points arriving together share updates, and a row by name */
    wifi_updates = 0;
    for (int i = 0; i < 40; i++) {
        bus.add_access_point (device, "more%d".printf (i % 20), 40);
    }
    /* Let them all reach libnm's queue before the main loop turns */
    Thread.usleep (200 * 1000);
    wait_for (() => rows_in (wifi) == 60);
    settle ();
    /* libnm hands them over in a few turns of the loop, not one, but far from one each */
    assert_cmpint (wifi_updates, CompareOperator.LE, 20);
}

private void test_wifi_scans_only_on_open () {
    if (!alone ()) {
        return;
    }
    var device = bus.add_device ("wlan0", 2, 30);
    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    var wifi = wifi_of (popover);
    bus.add_access_point (device, "one", 50);
    bus.add_access_point (device, "two", 50);
    wait_for (() => rows_in (wifi) == 2);
    settle ();
    assert_cmpint (scans (), CompareOperator.EQ, 0);

    popover.opened ();
    wait_for (() => scans () > 0);
    bus.add_access_point (device, "three", 50);
    wait_for (() => rows_in (wifi) == 3);
    settle ();
    assert_cmpint (scans (), CompareOperator.EQ, 1);

    /* Wi-Fi coming back while open is worth another look */
    bus.set_device_state (device, 20);
    wait_for (() => popover.state == Network.State.DISCONNECTED && !first<Gtk.Revealer> (wifi).reveal_child);
    bus.set_device_state (device, 30);
    wait_for (() => scans () == 2);
    popover.closed ();
}

/* Opened before NetworkManager has answered: the scan is owed */
private void test_opened_while_loading () {
    if (!alone ()) {
        return;
    }
    bus.add_device ("wlan0", 2, 30);
    bus.delay ("GetManagedObjects", "/org/freedesktop", 200);
    var popover = new Network.Widgets.PopoverWidget (true);
    popover.opened ();
    wait_for (() => scans () == 1);
    popover.closed ();
}

private void test_wifi_closed_does_no_work () {
    if (!alone ()) {
        return;
    }
    var device = bus.add_device ("wlan0", 2, 30);
    var popover = new Network.Widgets.PopoverWidget (true);
    var wifi = wifi_of (popover);
    settle ();

    count_wifi_updates ();
    var home = bus.add_access_point (device, "Home", 90);
    bus.add_access_point (device, "Cafe", 20);
    settle ();
    assert_cmpint (wifi_updates, CompareOperator.EQ, 0);
    assert_cmpuint (rows_in (wifi), CompareOperator.EQ, 0);

    var window = show (popover);
    wait_for (() => rows_in (wifi) == 2);
    var cafe = network_row (wifi, "Cafe");
    window.child = null;
    window.destroy ();

    /* Removed and added while closed: put right on the next opening, without rebuilding the rest */
    bus.remove_access_point (device, home);
    bus.add_access_point (device, "Attic", 60);
    settle ();
    window = show (popover);
    wait_for (() => network_row (wifi, "Attic") != null && network_row (wifi, "Home") == null);
    assert_cmpuint (rows_in (wifi), CompareOperator.EQ, 2);
    assert_true (network_row (wifi, "Cafe") == cafe);
}

private void test_removed_devices_are_freed () {
    var cable = bus.add_device ("enp1s0", 1, 100);
    var modem = bus.add_device ("wwan0", 8, 30, MM_PATH + "/Modem/0");
    var wlan = bus.add_device ("wlan0", 2, 30);
    bus.add_access_point (wlan, "Home", 90);
    var popover = new Network.Widgets.PopoverWidget (true);
    var window = show (popover);
    wait_for (() => popover.network_interface.length () == 4);
    settle ();

    bool[] freed = new bool[3];
    popover.network_interface.nth_data (1).weak_ref (() => freed[0] = true);
    popover.network_interface.nth_data (2).weak_ref (() => freed[1] = true);
    popover.network_interface.nth_data (3).weak_ref (() => freed[2] = true);
    var radio = radios[radios.length - 1];

    bus.remove_device (cable);
    bus.remove_device (modem);
    bus.remove_device (wlan);
    wait_for (() => popover.network_interface.length () == 1);
    settle ();
    assert_true (freed[0]);
    assert_true (freed[1]);
    assert_true (freed[2]);
    /* The Wi-Fi section's rfkill reader is closed too */
    uint8 event[8] = {};
    Posix.fcntl (radio, Posix.F_SETFL, Posix.O_NONBLOCK);
    assert_cmpint ((int) Posix.read (radio, event, 8), CompareOperator.EQ, 0);
}

/* A network that wants a sign-in page first opens it, once, in a session only */
private void test_captive_portal () {
    if (!alone ()) {
        return;
    }
    bus.add_device ("enp1s0", 1, 100);
    var indicator = new Network.Indicator (true);
    var greeter = new Network.Indicator (false);
    var popover = (Network.Widgets.PopoverWidget) indicator.get_widget ();
    var other = (Network.Widgets.PopoverWidget) greeter.get_widget ();
    wait_for (() => popover.loaded && other.loaded);
    settle ();
    assert_cmpstr (opened_links (), CompareOperator.EQ, "");

    bus.set_prop (NM_PATH, NM_IFACE, "Connectivity", FakeSystemBus.u (2));
    wait_for (() => opened_links () == "captive-portal\n");
    bus.set_prop (NM_PATH, NM_IFACE, "Connectivity", FakeSystemBus.u (4));
    settle ();
    assert_cmpstr (opened_links (), CompareOperator.EQ, "captive-portal\n");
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

    write_executable ("capnet", "#!/bin/sh\necho captive-portal >> '%s'\n".printf (opened));
    FileUtils.set_contents (Path.build_filename (applications, "com.oculusdesktop.capnet-assist.desktop"),
        "[Desktop Entry]\nType=Application\nName=Portal\nExec=%s/capnet\n".printf (scratch));

    Environment.set_variable ("XDG_DATA_HOME", scratch, true);
    Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (scratch, "config"), true);
    Environment.set_variable ("XDG_CACHE_HOME", Path.build_filename (scratch, "cache"), true);
}

/* Each case starts with an empty NetworkManager and radios nobody has touched */
private void set_up (void* fixture) {
    bus.reset ();
    radios = {};
    radio_blocked = -1;
    forget_opened_links ();
}

/* A case that stopped half way must not leave its windows to the next one */
private void tear_down (void* fixture) {
    foreach (unowned var window in Gtk.Window.list_toplevels ()) {
        ((Gtk.Window) window).destroy ();
    }
}

int main (string[] args) {
    /* Before anything reads them */
    try {
        install_fake_handlers ();
    } catch (Error e) {
        error (e.message);
    }
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    Environment.set_variable ("LANGUAGE", "C", true);
    Environment.set_variable ("GDK_DEBUG", "no-portals", true);
    RFKillManager.opener = open_radio;

    /* A bus of the test's own, standing in for the session and the system one. Up before GTK, and it unsets
     * DISPLAY, so keep that */
    if (Environment.find_program_in_path ("dbus-daemon") == null) {
        return 77;
    }
    var test_bus = new TestDBus (TestDBusFlags.NONE);
    var display = Environment.get_variable ("DISPLAY");
    test_bus.up ();
    var address = test_bus.get_bus_address ();
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", address, true);
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }

    GLib.Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    if (!Gtk.init_check ()) {
        test_bus.stop ();
        return 77;
    }

    DBusConnection system;
    try {
        bus = new FakeSystemBus (address);
        system = Bus.get_sync (BusType.SYSTEM);
    } catch (Error e) {
        error (e.message);
    }

    var plugin_suite = new TestSuite ("plugin");
    plugin_suite.add (new TestCase ("wired", set_up, (fixture) => test_wired (), tear_down));
    plugin_suite.add (new TestCase ("modem", set_up, (fixture) => test_modem (), tear_down));
    plugin_suite.add (new TestCase ("wifi-networks", set_up, (fixture) => test_wifi_networks (), tear_down));
    plugin_suite.add (new TestCase ("wifi-security-labels", set_up, (fixture) => test_wifi_security_labels (), tear_down));
    plugin_suite.add (new TestCase ("wifi-states", set_up, (fixture) => test_wifi_states_and_switch (), tear_down));
    plugin_suite.add (new TestCase ("wifi-hidden", set_up, (fixture) => test_hidden_network (), tear_down));
    plugin_suite.add (new TestCase ("vpn", set_up, (fixture) => test_vpn (), tear_down));
    plugin_suite.add (new TestCase ("links", set_up, (fixture) => test_airplane_and_settings_links (), tear_down));
    plugin_suite.add (new TestCase ("indicator", set_up, (fixture) => test_indicator (), tear_down));
    plugin_suite.add (new TestCase ("indicator-greeter", set_up, (fixture) => test_greeter_indicator (), tear_down));
    plugin_suite.add (new TestCase ("indicator-airplane-at-start", set_up, (fixture) => test_started_in_airplane_mode (), tear_down));
    plugin_suite.add (new TestCase ("load-does-not-block", set_up, (fixture) => test_load_does_not_block (), tear_down));
    plugin_suite.add (new TestCase ("monitor-does-not-block", set_up, (fixture) => test_monitor_does_not_block (), tear_down));
    plugin_suite.add (new TestCase ("wifi-burst", set_up, (fixture) => test_wifi_burst (), tear_down));
    plugin_suite.add (new TestCase ("wifi-scan-on-open", set_up, (fixture) => test_wifi_scans_only_on_open (), tear_down));
    plugin_suite.add (new TestCase ("opened-while-loading", set_up, (fixture) => test_opened_while_loading (), tear_down));
    plugin_suite.add (new TestCase ("wifi-closed", set_up, (fixture) => test_wifi_closed_does_no_work (), tear_down));
    plugin_suite.add (new TestCase ("devices-freed", set_up, (fixture) => test_removed_devices_are_freed (), tear_down));
    plugin_suite.add (new TestCase ("captive-portal", set_up, (fixture) => test_captive_portal (), tear_down));
    TestSuite.get_root ().add_suite ((owned) plugin_suite);
    var status = GLib.Test.run ();
    /* The private bus goes away with the test: that must not end it first */
    system.exit_on_close = false;
    test_bus.stop ();
    /* Releasing the bus would wait on the connections still held */
    Process.exit (status);
}
