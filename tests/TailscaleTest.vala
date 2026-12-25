/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* The Tailscale client and popover section against a fake oculus-tailscale service on a private bus.
 * meson runs it under dbus-run-session, so the person's own session is never touched. */

[DBus (name = "com.oculusdesktop.Tailscale1")]
public class FakeTailscale : Object {
    public string state { get; set; default = "Stopped"; }
    public string exit_node { get; set; default = ""; }
    public bool exit_node_paused { get; set; default = false; }
    public bool managed { get; set; default = false; }
    public string peers { get; set; default = "[]"; }

    private string[] log = {};
    private DBusConnection connection;

    [DBus (visible = false)]
    public void attach (DBusConnection connection) {
        this.connection = connection;
        notify.connect ((pspec) => emit (pspec.name));
    }

    [DBus (visible = false)]
    public string[] calls () {
        return log;
    }

    public void up () throws Error { log += "Up"; }
    public void down () throws Error { log += "Down"; }
    [DBus (name = "SetExitNode")]
    public void choose_exit_node (string address) throws Error { log += "SetExitNode " + address; }

    private void emit (string property) {
        string name;
        Variant value;
        switch (property) {
            case "state": name = "State"; value = state; break;
            case "exit-node": name = "ExitNode"; value = exit_node; break;
            case "exit-node-paused": name = "ExitNodePaused"; value = exit_node_paused; break;
            case "managed": name = "Managed"; value = managed; break;
            default: name = "Peers"; value = peers; break;
        }

        var changed = new VariantBuilder (new VariantType ("a{sv}"));
        changed.add ("{sv}", name, value);
        try {
            connection.emit_signal (null, "/com/oculusdesktop/Tailscale1", "org.freedesktop.DBus.Properties",
                "PropertiesChanged", new Variant ("(s@a{sv}@as)", "com.oculusdesktop.Tailscale1", changed.end (),
                new Variant.strv ({})));
        } catch (Error e) {
            error (e.message);
        }
    }
}

private FakeTailscale fake;
private Network.TailscaleClient client;
private Network.Widgets.TailscaleSection section;

private delegate bool Condition ();

private void wait_for (Condition condition) {
    var deadline = get_monotonic_time () + 5 * TimeSpan.SECOND;
    while (!condition ()) {
        assert (get_monotonic_time () < deadline);
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (1000);
        }
    }
}

private T? find<T> (Gtk.Widget widget) {
    if (widget.get_type ().is_a (typeof (T))) {
        return widget;
    }

    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        T? found = find<T> (child);
        if (found != null) {
            return found;
        }
    }

    return null;
}

private bool has_label (Gtk.Widget widget, string text) {
    if (widget is Gtk.Label && ((Gtk.Label) widget).label == text) {
        return true;
    }

    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        if (has_label (child, text)) {
            return true;
        }
    }

    return false;
}

private const string PEERS = """[
    {"name": "laptop", "ip": "100.0.0.1", "online": true, "exit_node_option": false},
    {"name": "server", "ip": "100.0.0.2", "online": true, "exit_node_option": true},
    {"name": "attic", "ip": "100.0.0.3", "online": false, "exit_node_option": true}
]""";

private void test_off_and_on () {
    var toggle = find<Gtk.Switch> (section);
    var image = find<Gtk.Image> (section);
    wait_for (() => client.state == "Stopped");

    assert (client.available && !client.connected);
    assert (section.visible);
    assert (!toggle.active && toggle.sensitive);
    assert (has_label (section, "Off"));
    assert (image.icon_name == "com.oculusdesktop.tailscale-disconnected-symbolic");

    toggle.active = true;
    wait_for (() => fake.calls ().length == 1);
    assert (fake.calls ()[0] == "Up");

    fake.state = "Starting";
    wait_for (() => client.state == "Starting");
    assert (has_label (section, "Connecting…"));
    assert (image.icon_name == "com.oculusdesktop.tailscale-symbolic");

    fake.state = "Running";
    wait_for (() => client.connected);
    assert (has_label (section, "Connected"));
    assert (toggle.active);
    /* Following the service must not call back into it */
    assert (fake.calls ().length == 1);

    toggle.active = false;
    wait_for (() => fake.calls ().length == 2);
    assert (fake.calls ()[1] == "Down");
}

private void test_exit_nodes () {
    var dropdown = find<Gtk.DropDown> (section);
    var revealer = find<Gtk.Revealer> (section);
    var image = find<Gtk.Image> (section);

    fake.state = "Running";
    fake.peers = PEERS;
    wait_for (() => client.peers == PEERS);

    var model = (Gtk.StringList) dropdown.model;
    assert (model.get_n_items () == 3);
    assert (model.get_string (0) == "None");
    assert (model.get_string (1) == "server");
    assert (model.get_string (2) == "attic (offline)");
    assert (dropdown.selected == 0);
    assert (revealer.reveal_child);

    var before = fake.calls ().length;
    dropdown.selected = 2;
    wait_for (() => fake.calls ().length == before + 1);
    assert (fake.calls ()[before] == "SetExitNode 100.0.0.3");

    fake.exit_node = "100.0.0.2";
    wait_for (() => client.exit_node == "100.0.0.2");
    assert (dropdown.selected == 1);
    assert (has_label (section, "Connected, using an exit node"));
    assert (image.icon_name == "com.oculusdesktop.tailscale-exit-node-symbolic");

    fake.exit_node = "";
    fake.exit_node_paused = true;
    wait_for (() => client.exit_node_paused);
    assert (has_label (section, "Connected, exit node paused"));
    assert (image.icon_name == "com.oculusdesktop.tailscale-paused-symbolic");
    fake.exit_node_paused = false;
    wait_for (() => !client.exit_node_paused);
}

private void test_sign_in_goes_to_settings () {
    var toggle = find<Gtk.Switch> (section);
    fake.state = "NeedsLogin";
    wait_for (() => client.state == "NeedsLogin");
    assert (has_label (section, "Sign in required"));

    int requested = 0;
    var handler = section.settings_requested.connect (() => requested++);
    var before = fake.calls ().length;
    toggle.active = true;
    assert (requested == 1);
    assert (!toggle.active);

    /* Give a wrong call the chance to arrive. Signing in is never attempted from the panel. (The switch going back
     * currently sends a "Down" as well, which is not asserted either way.) */
    var until = get_monotonic_time () + 200 * TimeSpan.MILLISECOND;
    wait_for (() => get_monotonic_time () > until);
    var calls = fake.calls ();
    for (var i = before; i < calls.length; i++) {
        assert (calls[i] != "Up");
    }
    section.disconnect (handler);
}

private void test_managed_and_disabled () {
    fake.state = "Running";
    fake.managed = true;
    wait_for (() => client.managed && client.connected);
    assert (!find<Gtk.Switch> (section).sensitive);
    assert (!find<Gtk.DropDown> (section).sensitive);
    assert (has_label (section, "Connected, managed by your parent"));

    fake.state = "Disabled";
    wait_for (() => client.state == "Disabled");
    assert (!client.available);
    assert (!section.visible);
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    if (!Gtk.init_check ()) {
        return 77;
    }

    DBusConnection connection;
    fake = new FakeTailscale ();
    try {
        connection = Bus.get_sync (BusType.SESSION);
        connection.register_object ("/com/oculusdesktop/Tailscale1", fake);
        connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
            new Variant ("(su)", "com.oculusdesktop.tailscale", 0), null, DBusCallFlags.NONE, -1);
    } catch (Error e) {
        error (e.message);
    }
    fake.attach (connection);

    client = new Network.TailscaleClient ();
    section = new Network.Widgets.TailscaleSection (client);
    assert (!section.visible);

    Test.add_func ("/tailscale/off-and-on", test_off_and_on);
    Test.add_func ("/tailscale/exit-nodes", test_exit_nodes);
    Test.add_func ("/tailscale/sign-in", test_sign_in_goes_to_settings);
    Test.add_func ("/tailscale/managed-and-disabled", test_managed_and_disabled);
    var status = Test.run ();
    /* The private bus goes away with the test: that must not end it first */
    connection.exit_on_close = false;
    return status;
}
