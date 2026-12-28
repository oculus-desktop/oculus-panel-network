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
        assert_true (get_monotonic_time () < deadline);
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

    assert_true (client.available);
    assert_false (client.connected);
    assert_true (section.visible);
    assert_false (toggle.active);
    assert_true (toggle.sensitive);
    assert_true (has_label (section, "Off"));
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "com.oculusdesktop.tailscale-disconnected-symbolic");

    toggle.active = true;
    wait_for (() => fake.calls ().length == 1);
    assert_cmpstr (fake.calls ()[0], CompareOperator.EQ, "Up");

    fake.state = "Starting";
    wait_for (() => client.state == "Starting");
    assert_true (has_label (section, "Connecting…"));
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "com.oculusdesktop.tailscale-symbolic");

    fake.state = "Running";
    wait_for (() => client.connected);
    assert_true (has_label (section, "Connected"));
    assert_true (toggle.active);
    /* Following the service must not call back into it */
    assert_cmpint ((int) fake.calls ().length, CompareOperator.EQ, 1);

    toggle.active = false;
    wait_for (() => fake.calls ().length == 2);
    assert_cmpstr (fake.calls ()[1], CompareOperator.EQ, "Down");
}

private void test_exit_nodes () {
    var dropdown = find<Gtk.DropDown> (section);
    var revealer = find<Gtk.Revealer> (section);
    var image = find<Gtk.Image> (section);

    fake.state = "Running";
    fake.peers = PEERS;
    wait_for (() => client.peers == PEERS);

    var model = (Gtk.StringList) dropdown.model;
    assert_cmpint ((int) model.get_n_items (), CompareOperator.EQ, 3);
    assert_cmpstr (model.get_string (0), CompareOperator.EQ, "None");
    assert_cmpstr (model.get_string (1), CompareOperator.EQ, "server");
    assert_cmpstr (model.get_string (2), CompareOperator.EQ, "attic (offline)");
    assert_cmpint ((int) dropdown.selected, CompareOperator.EQ, 0);
    assert_true (revealer.reveal_child);

    var before = fake.calls ().length;
    dropdown.selected = 2;
    wait_for (() => fake.calls ().length == before + 1);
    assert_cmpstr (fake.calls ()[before], CompareOperator.EQ, "SetExitNode 100.0.0.3");

    fake.exit_node = "100.0.0.2";
    wait_for (() => client.exit_node == "100.0.0.2");
    assert_cmpint ((int) dropdown.selected, CompareOperator.EQ, 1);
    assert_true (has_label (section, "Connected, using an exit node"));
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "com.oculusdesktop.tailscale-exit-node-symbolic");

    fake.exit_node = "";
    fake.exit_node_paused = true;
    wait_for (() => client.exit_node_paused);
    assert_true (has_label (section, "Connected, exit node paused"));
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "com.oculusdesktop.tailscale-paused-symbolic");
    fake.exit_node_paused = false;
    wait_for (() => !client.exit_node_paused);
}

private void test_sign_in_goes_to_settings () {
    var toggle = find<Gtk.Switch> (section);
    fake.state = "NeedsLogin";
    wait_for (() => client.state == "NeedsLogin");
    assert_true (has_label (section, "Sign in required"));

    int requested = 0;
    var handler = section.settings_requested.connect (() => requested++);
    var before = fake.calls ().length;
    toggle.active = true;
    assert_cmpint ((int) requested, CompareOperator.EQ, 1);
    assert_false (toggle.active);

    /* Give a wrong call the chance to arrive. Signing in is never attempted from the panel, and the switch going back
     * off is not a disconnect. */
    var until = get_monotonic_time () + 200 * TimeSpan.MILLISECOND;
    wait_for (() => get_monotonic_time () > until);
    assert_cmpint ((int) fake.calls ().length, CompareOperator.EQ, before);
    section.disconnect (handler);
}

private void test_managed_and_disabled () {
    fake.state = "Running";
    fake.managed = true;
    wait_for (() => client.managed && client.connected);
    assert_false (find<Gtk.Switch> (section).sensitive);
    assert_false (find<Gtk.DropDown> (section).sensitive);
    assert_true (has_label (section, "Connected, managed by your parent"));

    fake.state = "Disabled";
    wait_for (() => client.state == "Disabled");
    assert_false (client.available);
    assert_false (section.visible);
}

private void test_closed_and_in_place () {
    var dropdown = find<Gtk.DropDown> (section);
    var revealer = find<Gtk.Revealer> (section);

    /* The section shows up as soon as there is something to show, but nothing is filled in while it is closed */
    window.child = null;
    var closed_model = dropdown.model;
    fake.state = "Running";
    fake.peers = PEERS;
    wait_for (() => client.peers == PEERS);
    assert_true (section.visible);
    assert_true (dropdown.model == closed_model);
    assert_false (revealer.reveal_child);

    window.child = section;
    wait_for (() => revealer.reveal_child);
    var model = (Gtk.StringList) dropdown.model;
    assert_cmpint ((int) model.get_n_items (), CompareOperator.EQ, 3);

    /* The same devices keep their list, with the new address */
    var moved = PEERS.replace ("100.0.0.3", "100.0.0.9");
    fake.peers = moved;
    wait_for (() => client.peers == moved);
    assert_true (dropdown.model == model);
    var before = fake.calls ().length;
    dropdown.selected = 2;
    wait_for (() => fake.calls ().length == before + 1);
    assert_cmpstr (fake.calls ()[before], CompareOperator.EQ, "SetExitNode 100.0.0.9");
}

private Gtk.Window window;
private DBusConnection connection;
private uint object_id;
private uint name_id;

/* A service that has just been started, and a section that has just found it */
private void set_up (void* fixture) {
    fake = new FakeTailscale ();
    try {
        object_id = connection.register_object ("/com/oculusdesktop/Tailscale1", fake);
    } catch (IOError e) {
        error (e.message);
    }
    name_id = Bus.own_name_on_connection (connection, "com.oculusdesktop.tailscale", BusNameOwnerFlags.NONE);
    fake.attach (connection);

    client = new Network.TailscaleClient ();
    section = new Network.Widgets.TailscaleSection (client);
    assert_false (section.visible);
    /* In an open popover */
    window = new Gtk.Window () { child = section };
    window.present ();
}

private void tear_down (void* fixture) {
    /* Also called for a case that a filtered run leaves out, which was never set up */
    if (object_id == 0) {
        return;
    }
    window.destroy ();
    window = null;
    section = null;
    client = null;
    Bus.unown_name (name_id);
    connection.unregister_object (object_id);
    object_id = 0;
}

int main (string[] args) {
    /* A bus of the test's own: up before GTK, and it unsets DISPLAY, so keep that */
    if (Environment.find_program_in_path ("dbus-daemon") == null) {
        return 77;
    }
    var test_bus = new TestDBus (TestDBusFlags.NONE);
    var display = Environment.get_variable ("DISPLAY");
    test_bus.up ();
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }

    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    if (!Gtk.init_check ()) {
        test_bus.stop ();
        return 77;
    }

    try {
        connection = Bus.get_sync (BusType.SESSION);
    } catch (Error e) {
        error (e.message);
    }

    var tailscale_suite = new TestSuite ("tailscale");
    tailscale_suite.add (new TestCase ("off-and-on", set_up, (fixture) => test_off_and_on (), tear_down));
    tailscale_suite.add (new TestCase ("exit-nodes", set_up, (fixture) => test_exit_nodes (), tear_down));
    tailscale_suite.add (new TestCase ("sign-in", set_up, (fixture) => test_sign_in_goes_to_settings (), tear_down));
    tailscale_suite.add (new TestCase ("managed-and-disabled", set_up,
                                       (fixture) => test_managed_and_disabled (), tear_down));
    tailscale_suite.add (new TestCase ("closed-and-in-place", set_up,
                                       (fixture) => test_closed_and_in_place (), tear_down));
    TestSuite.get_root ().add_suite ((owned) tailscale_suite);
    var status = Test.run ();
    /* The private bus goes away with the test: that must not end it first */
    connection.exit_on_close = false;
    test_bus.stop ();
    Process.exit (status);
}
