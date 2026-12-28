/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* NetworkManager and ModemManager standing on a private bus. Every incoming call is answered from a message filter,
 * which runs on GDBus's own thread, so synchronous calls from the code under test don't deadlock. */

public const string NM_PATH = "/org/freedesktop/NetworkManager";
public const string NM_IFACE = "org.freedesktop.NetworkManager";
public const string SETTINGS_PATH = "/org/freedesktop/NetworkManager/Settings";
public const string DEVICE_IFACE = "org.freedesktop.NetworkManager.Device";
public const string WIRELESS_IFACE = "org.freedesktop.NetworkManager.Device.Wireless";
public const string AP_IFACE = "org.freedesktop.NetworkManager.AccessPoint";
public const string CONNECTION_IFACE = "org.freedesktop.NetworkManager.Settings.Connection";
public const string ACTIVE_IFACE = "org.freedesktop.NetworkManager.Connection.Active";
public const string VPN_IFACE = "org.freedesktop.NetworkManager.VPN.Connection";
public const string MM_PATH = "/org/freedesktop/ModemManager1";
public const string MODEM_IFACE = "org.freedesktop.ModemManager1.Modem";
/* What activation calls answer with: libnm waits for the objects they name, which no list shows */
private const string REPLY_CONNECTION = "/org/freedesktop/NetworkManager/Settings/reply";
private const string REPLY_ACTIVE = "/org/freedesktop/NetworkManager/ActiveConnection/reply";

private class Props {
    public HashTable<string, Variant> values = new HashTable<string, Variant> (str_hash, str_equal);
}

private class BusObject {
    public HashTable<string, Props> interfaces = new HashTable<string, Props> (str_hash, str_equal);
    public Variant? settings;
}

public class FakeSystemBus {
    private DBusConnection connection;
    private Mutex mutex;
    private HashTable<string, BusObject> objects = new HashTable<string, BusObject> (str_hash, str_equal);
    private string[] log = {};
    private Variant[] bodies = {};
    private int serial = 0;
    /* Replies to this method are held back this long, on GDBus's own thread */
    private string delayed_method = "";
    private string delayed_path = "";
    private uint delay_ms = 0;

    public FakeSystemBus (string address) throws Error {
        connection = new DBusConnection.for_address_sync (address,
            DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
        connection.exit_on_close = false;
        connection.add_filter (filter);
        /* AccountsService too: with no settings portal, Granite asks it for the person's preferences */
        foreach (var name in new string[] { "org.freedesktop.NetworkManager", "org.freedesktop.ModemManager1",
                                            "org.freedesktop.Accounts" }) {
            connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                "RequestName", new Variant ("(su)", name, 0), null, DBusCallFlags.NONE, -1);
        }
        reset ();
    }

    public void reset () {
        mutex.lock ();
        objects.remove_all ();
        log = {};
        bodies = {};
        delayed_method = "";
        delayed_path = "";
        delay_ms = 0;
        mutex.unlock ();

        add (NM_PATH, NM_IFACE, "Version", new Variant.string ("1.58.0"), "State", u (70),
            "Devices", paths ({}), "AllDevices", paths ({}), "ActiveConnections", paths ({}),
            "NetworkingEnabled", yes (true), "WirelessEnabled", yes (true), "WirelessHardwareEnabled", yes (true),
            "Connectivity", u (4));
        add (SETTINGS_PATH, "org.freedesktop.NetworkManager.Settings",
            "Connections", paths ({}), "CanModify", yes (true));

        var general = new VariantBuilder (new VariantType ("a{sv}"));
        general.add ("{sv}", "id", str ("reply"));
        general.add ("{sv}", "uuid", str (Uuid.string_random ()));
        general.add ("{sv}", "type", str ("802-3-ethernet"));
        var all = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        all.add ("{s@a{sv}}", "connection", general.end ());
        add (REPLY_CONNECTION, CONNECTION_IFACE, "Unsaved", yes (true), "Flags", u (0), "Filename", str (""));
        mutex.lock ();
        objects[REPLY_CONNECTION].settings = all.end ();
        mutex.unlock ();
        add (REPLY_ACTIVE, ACTIVE_IFACE, "Connection", path (REPLY_CONNECTION), "Id", str ("reply"),
            "Type", str ("802-3-ethernet"), "State", u (1), "Devices", paths ({}));
    }

    public void delay (string method, string object_path, uint ms) {
        mutex.lock ();
        delayed_method = method;
        delayed_path = object_path;
        delay_ms = ms;
        mutex.unlock ();
    }

    public static Variant u (uint32 v) { return new Variant.uint32 (v); }
    public static Variant yes (bool v) { return new Variant.boolean (v); }
    public static Variant str (string v) { return new Variant.string (v); }
    public static Variant path (string v) { return new Variant.object_path (v); }
    public static Variant paths (string[] v) { return new Variant.objv (v); }
    public static Variant ssid (string v) {
        var bytes = new VariantBuilder (new VariantType ("ay"));
        for (int i = 0; i < v.length; i++) {
            bytes.add ("y", (uint8) v[i]);
        }
        return bytes.end ();
    }

    private string next_path (string kind) {
        return "%s/%s/%d".printf (NM_PATH, kind, ++serial);
    }

    /* Add an interface and its properties (name, value pairs) to an object */
    public void add (string object_path, string iface, ...) {
        var props = new Props ();
        var args = va_list ();
        while (true) {
            string? name = args.arg ();
            if (name == null) {
                break;
            }
            Variant value = args.arg ();
            props.values[name] = value;
        }

        mutex.lock ();
        var object = objects[object_path];
        if (object == null) {
            object = new BusObject ();
            objects[object_path] = object;
        }
        object.interfaces[iface] = props;
        var added = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        added.add ("{s@a{sv}}", iface, dictionary (props));
        mutex.unlock ();

        emit (manager_of (object_path), "org.freedesktop.DBus.ObjectManager", "InterfacesAdded",
            new Variant ("(o@a{sa{sv}})", object_path, added.end ()));
    }

    public void set_prop (string object_path, string iface, string name, Variant value) {
        mutex.lock ();
        objects[object_path].interfaces[iface].values[name] = value;
        mutex.unlock ();

        var changed = new VariantBuilder (new VariantType ("a{sv}"));
        changed.add ("{sv}", name, value);
        emit (object_path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
            new Variant ("(s@a{sv}@as)", iface, changed.end (), new Variant.strv ({})));
    }

    public void remove (string object_path) {
        mutex.lock ();
        string[] interfaces = {};
        objects[object_path].interfaces.foreach ((name) => interfaces += name);
        objects.remove (object_path);
        mutex.unlock ();

        emit (manager_of (object_path), "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved",
            new Variant ("(o^as)", object_path, interfaces));
    }

    public void emit (string object_path, string iface, string name, Variant? parameters) {
        try {
            connection.emit_signal (null, object_path, iface, name, parameters);
            connection.flush_sync ();
        } catch (Error e) {
            error (e.message);
        }
    }

    private static string manager_of (string object_path) {
        return object_path.has_prefix (MM_PATH) ? MM_PATH : "/org/freedesktop";
    }

    private string[] list (string object_path, string iface, string name) {
        mutex.lock ();
        var value = objects[object_path].interfaces[iface].values[name].dup_objv ();
        mutex.unlock ();
        return value;
    }

    private void append (string object_path, string iface, string name, string item) {
        var items = list (object_path, iface, name);
        items += item;
        set_prop (object_path, iface, name, paths (items));
    }

    private void drop (string object_path, string iface, string name, string item) {
        string[] items = {};
        foreach (var existing in list (object_path, iface, name)) {
            if (existing != item) {
                items += existing;
            }
        }
        set_prop (object_path, iface, name, paths (items));
    }

    /* device_type: 1 wired, 2 Wi-Fi, 8 modem, 14 generic */
    public string add_device (string interface_name, uint32 device_type, uint32 state, string udi = "") {
        var object_path = next_path ("Devices");
        if (device_type == 1) {
            add (object_path, "org.freedesktop.NetworkManager.Device.Wired", "HwAddress", str ("02:00:00:00:00:01"),
                "Carrier", yes (true));
        } else if (device_type == 2) {
            add (object_path, WIRELESS_IFACE, "HwAddress", str ("02:00:00:00:00:02"),
                "PermHwAddress", str ("02:00:00:00:00:02"), "AccessPoints", paths ({}),
                "ActiveAccessPoint", path ("/"), "Mode", u (2), "WirelessCapabilities", u (0x7ff),
                "LastScan", new Variant.int64 (-1));
        } else if (device_type == 8) {
            add (object_path, "org.freedesktop.NetworkManager.Device.Modem", "ModemCapabilities", u (8),
                "CurrentCapabilities", u (8));
        }
        add (object_path, DEVICE_IFACE, "Interface", str (interface_name), "DeviceType", u (device_type),
            "State", u (state), "StateReason", new Variant ("(uu)", state, 0), "Managed", yes (true),
            "Udi", str (udi), "Driver", str ("fake"), "AvailableConnections", paths ({}),
            "ActiveConnection", path ("/"), "Capabilities", u (3));
        append (NM_PATH, NM_IFACE, "Devices", object_path);
        append (NM_PATH, NM_IFACE, "AllDevices", object_path);
        return object_path;
    }

    public void remove_device (string device) {
        drop (NM_PATH, NM_IFACE, "Devices", device);
        drop (NM_PATH, NM_IFACE, "AllDevices", device);
        remove (device);
    }

    public void set_device_state (string device, uint32 state) {
        set_prop (device, DEVICE_IFACE, "State", u (state));
        set_prop (device, DEVICE_IFACE, "StateReason", new Variant ("(uu)", state, 0));
        emit (device, DEVICE_IFACE, "StateChanged", new Variant ("(uuu)", state, 0, 0));
    }

    public string add_access_point (string device, string name, uint8 strength, uint32 flags = 0, uint32 rsn = 0) {
        var object_path = next_path ("AccessPoint");
        add (object_path, AP_IFACE, "Flags", u (flags == 0 && rsn == 0 ? 0 : 1), "WpaFlags", u (flags),
            "RsnFlags", u (rsn), "Ssid", ssid (name), "Strength", new Variant.byte (strength), "Frequency", u (2412),
            "HwAddress", str ("02:00:00:00:01:%02x".printf (serial)), "Mode", u (2), "MaxBitrate", u (54000),
            "LastSeen", new Variant.int32 (1));
        append (device, WIRELESS_IFACE, "AccessPoints", object_path);
        return object_path;
    }

    public void remove_access_point (string device, string access_point) {
        drop (device, WIRELESS_IFACE, "AccessPoints", access_point);
        remove (access_point);
    }

    /* A saved connection, WPA for a Wi-Fi one. kind is "802-3-ethernet", "802-11-wireless", "vpn" or "wireguard". */
    public string add_connection (string id, string kind, string? wifi_name = null) {
        var object_path = next_path ("Settings");
        var all = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        var general = new VariantBuilder (new VariantType ("a{sv}"));
        general.add ("{sv}", "id", str (id));
        general.add ("{sv}", "uuid", str (Uuid.string_random ()));
        general.add ("{sv}", "type", str (kind));
        all.add ("{s@a{sv}}", "connection", general.end ());

        var specific = new VariantBuilder (new VariantType ("a{sv}"));
        if (wifi_name != null) {
            specific.add ("{sv}", "ssid", ssid (wifi_name));
            var security = new VariantBuilder (new VariantType ("a{sv}"));
            security.add ("{sv}", "key-mgmt", str ("wpa-psk"));
            all.add ("{s@a{sv}}", "802-11-wireless-security", security.end ());
        } else if (kind == "vpn") {
            specific.add ("{sv}", "service-type", str ("org.freedesktop.NetworkManager.openvpn"));
        }
        all.add ("{s@a{sv}}", kind, specific.end ());

        add (object_path, CONNECTION_IFACE, "Unsaved", yes (false), "Flags", u (0), "Filename", str ("/nonexistent"));
        mutex.lock ();
        objects[object_path].settings = all.end ();
        mutex.unlock ();
        append (SETTINGS_PATH, "org.freedesktop.NetworkManager.Settings", "Connections", object_path);
        return object_path;
    }

    public void rename_connection (string connection_path, string id, string kind) {
        var all = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        var general = new VariantBuilder (new VariantType ("a{sv}"));
        general.add ("{sv}", "id", str (id));
        general.add ("{sv}", "uuid", str (Uuid.string_random ()));
        general.add ("{sv}", "type", str (kind));
        all.add ("{s@a{sv}}", "connection", general.end ());
        all.add ("{s@a{sv}}", kind, new VariantBuilder (new VariantType ("a{sv}")).end ());
        mutex.lock ();
        objects[connection_path].settings = all.end ();
        mutex.unlock ();
        emit (connection_path, CONNECTION_IFACE, "Updated", null);
    }

    public void remove_connection (string connection_path) {
        drop (SETTINGS_PATH, "org.freedesktop.NetworkManager.Settings", "Connections", connection_path);
        remove (connection_path);
    }

    public string activate (string connection_path, string id, string kind, uint32 state, uint32 vpn_state = 0) {
        var object_path = next_path ("ActiveConnection");
        if (kind == "vpn") {
            add (object_path, VPN_IFACE, "VpnState", u (vpn_state), "Banner", str (""));
        }
        add (object_path, ACTIVE_IFACE, "Connection", path (connection_path), "Id", str (id),
            "Uuid", str (Uuid.string_random ()), "Type", str (kind), "State", u (state), "Vpn", yes (kind == "vpn"),
            "Devices", paths ({}));
        append (NM_PATH, NM_IFACE, "ActiveConnections", object_path);
        return object_path;
    }

    public void set_active_state (string active, uint32 state) {
        set_prop (active, ACTIVE_IFACE, "State", u (state));
        emit (active, ACTIVE_IFACE, "StateChanged", new Variant ("(uu)", state, 0));
    }

    public void set_vpn_state (string active, uint32 state) {
        set_prop (active, VPN_IFACE, "VpnState", u (state));
        emit (active, VPN_IFACE, "VpnStateChanged", new Variant ("(uu)", state, 0));
    }

    public void deactivate (string active) {
        drop (NM_PATH, NM_IFACE, "ActiveConnections", active);
        remove (active);
    }

    /* The calls made so far that change something, as "Method argument…" */
    public string[] calls () {
        mutex.lock ();
        var copy = log;
        mutex.unlock ();
        return copy;
    }

    /* What was sent with the last call of that name */
    public Variant last_body (string method) {
        Variant? body = null;
        mutex.lock ();
        for (int i = 0; i < log.length; i++) {
            if (log[i].has_prefix (method + " ")) {
                body = bodies[i];
            }
        }
        mutex.unlock ();
        assert_nonnull (body);
        return body;
    }

    private static Variant dictionary (Props props) {
        var builder = new VariantBuilder (new VariantType ("a{sv}"));
        props.values.foreach ((name, value) => builder.add ("{sv}", name, value));
        return builder.end ();
    }

    private Variant managed_objects (string manager) {
        var all = new VariantBuilder (new VariantType ("a{oa{sa{sv}}}"));
        objects.foreach ((object_path, object) => {
            if (manager_of (object_path) != manager) {
                return;
            }
            var interfaces = new VariantBuilder (new VariantType ("a{sa{sv}}"));
            object.interfaces.foreach ((name, props) => interfaces.add ("{s@a{sv}}", name, dictionary (props)));
            all.add ("{o@a{sa{sv}}}", object_path, interfaces.end ());
        });
        return new Variant ("(@a{oa{sa{sv}}})", all.end ());
    }

    private DBusMessage? filter (DBusConnection conn, owned DBusMessage message, bool incoming) {
        if (!incoming || message.get_message_type () != DBusMessageType.METHOD_CALL) {
            return message;
        }

        var member = message.get_member ();
        var object_path = message.get_path ();
        var body = message.get_body ();
        Variant? result = null;

        mutex.lock ();
        switch (member) {
            case "FindUserById":
            case "FindUserByName":
                result = new Variant ("(o)", "/org/freedesktop/Accounts/User1000");
                break;
            /* Only AccountsService is asked for all its properties */
            case "GetAll":
                result = new Variant ("(@a{sv})", new VariantBuilder (new VariantType ("a{sv}")).end ());
                break;
            case "GetManagedObjects":
                result = managed_objects (object_path);
                break;
            case "GetPermissions":
                result = new Variant ("(@a{ss})", new VariantBuilder (new VariantType ("a{ss}")).end ());
                break;
            case "GetSettings":
                result = new Variant.tuple ({ objects[object_path].settings });
                break;
            case "GetSecrets":
                result = new Variant ("(@a{sa{sv}})", new VariantBuilder (new VariantType ("a{sa{sv}}")).end ());
                break;
            case "Set":
                log += "Set " + body.get_child_value (1).get_string () + " "
                    + body.get_child_value (2).get_variant ().print (false);
                bodies += body;
                result = new Variant.tuple ({});
                break;
            case "ActivateConnection":
                log += "ActivateConnection " + body.get_child_value (0).get_string ();
                bodies += body;
                result = new Variant ("(o)", REPLY_ACTIVE);
                break;
            case "AddAndActivateConnection":
            case "AddAndActivateConnection2":
                log += "AddAndActivateConnection " + body.get_child_value (1).get_string ();
                bodies += body;
                result = new Variant ("(oo)", REPLY_CONNECTION, REPLY_ACTIVE);
                break;
            case "DeactivateConnection":
                log += "DeactivateConnection " + body.get_child_value (0).get_string ();
                bodies += body;
                result = new Variant.tuple ({});
                break;
            case "Disconnect":
            case "RequestScan":
                log += member + " " + object_path;
                bodies += new Variant.tuple ({});
                result = new Variant.tuple ({});
                break;
        }
        uint wait = member == delayed_method && object_path == delayed_path ? delay_ms : 0;
        mutex.unlock ();
        Thread.usleep (wait * 1000);

        DBusMessage reply;
        if (result != null) {
            reply = new DBusMessage.method_reply (message);
            reply.set_body (result);
        } else {
            reply = new DBusMessage.method_error_literal (message, "org.freedesktop.DBus.Error.UnknownMethod",
                "Not faked: " + member);
        }

        try {
            conn.send_message (reply, DBusSendMessageFlags.NONE, null);
        } catch (Error e) {
            warning (e.message);
        }

        return null;
    }
}
