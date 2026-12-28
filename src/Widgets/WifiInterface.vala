/*
* SPDX-License-Identifier: LGPL-2.1-or-later
* SPDX-FileCopyrightText: 2015-2025 elementary, Inc. (https://elementary.io)
*/

public class Network.WifiInterface : Network.WidgetNMInterface {
    private static Polkit.Permission? permission = null;

    public NM.Client nm_client { get; construct; }

    public NM.DeviceWifi? wifi_device;
    public bool hidden_sensitivity { get; set; default = true; }

    public string active_ap_name { get; private set; }

    private Granite.SwitchModelButton wifi_item;
    private Gtk.Revealer revealer;

    private RFKillManager rfkill;
    private NM.AccessPoint? active_ap;
    private Gtk.ListBox wifi_list;
    private WifiMenuItem? active_wifi_item;
    private Gtk.CheckButton blank_item;
    private Gtk.Stack placeholder;

    private bool locked;
    private bool software_locked;
    private bool hardware_locked;

    private uint timeout_scan = 0;
    private Cancellable wifi_scan_cancellable = new Cancellable ();
    private bool scanning_open = false;
    private NM.DeviceState last_device_state = NM.DeviceState.UNKNOWN;

    /* One row for each network name, and the row each access point is in */
    private HashTable<Bytes, WifiMenuItem> rows_by_ssid = new HashTable<Bytes, WifiMenuItem> (Bytes.hash, (a, b) => a.compare (b) == 0);
    private HashTable<NM.AccessPoint, WifiMenuItem> rows_by_ap =
        new HashTable<NM.AccessPoint, WifiMenuItem> (direct_hash, direct_equal);
    private uint update_id = 0;

    public WifiInterface (NM.Client nm_client, NM.Device? _device) {
        Object (nm_client: nm_client);

        device = _device;

        wifi_device = (NM.DeviceWifi) device;

        blank_item = new Gtk.CheckButton ();

        active_wifi_item = null;

        /* Monitor killswitch status */
        rfkill = new RFKillManager ();
        rfkill.open ();
        rfkill.device_added.connect (queue_update);
        rfkill.device_changed.connect (queue_update);
        rfkill.device_deleted.connect (queue_update);

        wifi_device.notify["active-access-point"].connect (queue_update);
        wifi_device.access_point_added.connect (access_points_changed);
        wifi_device.access_point_removed.connect (access_point_removed_cb);
        wifi_device.state_changed.connect (update);

        /* The list is only filled in while it can be seen */
        map.connect (update);

        update ();
    }

    /* The device is gone: stop watching the radios, which otherwise keeps a descriptor open */
    public void detach () {
        cancel_scanning ();
        cancel_scan ();
        rfkill.close ();
    }

    private void access_points_changed () {
        if (get_mapped ()) {
            queue_update ();
        }
    }

    /* Taken out at once, so that there is never a row for an access point that can't be joined */
    private void access_point_removed_cb (Object ap) {
        var row = rows_by_ap[(NM.AccessPoint) ap];
        if (row != null) {
            remove_access_point ((NM.AccessPoint) ap, row);
            access_points_changed ();
        }
    }

    /* Signals come in bursts: one update for all of them */
    private void queue_update () {
        if (update_id == 0) {
            update_id = Idle.add (() => {
                update_id = 0;
                update ();
                return Source.REMOVE;
            });
        }
    }

    construct {
        // FIXME: use Granite.Placeholder in GTK4
        var no_aps = new Gtk.Label (_("No Access Points Available")) {
            justify = CENTER,
            max_width_chars = 30,
            use_markup = true,
            visible = true,
            wrap_mode = WORD_CHAR,
            wrap = true
        };

        var scanning = new Gtk.Label (_("Scanning for Access Points…")) {
            halign = START,
            hexpand = true,
            justify = CENTER,
            max_width_chars = 30,
            use_markup = true,
            visible = true,
            wrap_mode = WORD_CHAR,
            wrap = true
        };

        var spinner = new Gtk.Spinner ();
        spinner.start ();

        var scanning_box = new Gtk.Box (HORIZONTAL, 6) {
            valign = CENTER
        };
        scanning_box.append (scanning);
        scanning_box.append (spinner);

        placeholder = new Gtk.Stack () {
            margin_end = 12,
            margin_start = 12
        };
        placeholder.add_named (no_aps, "no-aps");
        placeholder.add_named (scanning_box, "scanning");
        placeholder.visible_child_name = "no-aps";

        wifi_list = new Gtk.ListBox ();
        wifi_list.set_sort_func (sort_func);
        wifi_list.set_placeholder (placeholder);

        wifi_item = new Granite.SwitchModelButton (display_title);
        wifi_item.add_css_class (Granite.STYLE_CLASS_H4_LABEL);

        var scrolled_box = new Gtk.ScrolledWindow () {
            child = wifi_list,
            hscrollbar_policy = NEVER,
            max_content_height = 512,
            propagate_natural_height = true
        };

        revealer = new Gtk.Revealer () {
            child = scrolled_box
        };

        orientation = Gtk.Orientation.VERTICAL;
        append (wifi_item);
        append (revealer);

        bind_property ("display-title", wifi_item, "text");

        wifi_list.row_activated.connect ((row) => {
            if (row is WifiMenuItem) {
                wifi_activate_cb.begin ((WifiMenuItem) row);
            }
        });

        wifi_item.notify["active"].connect (() => {
            var active = wifi_item.active;
            if (active != !software_locked) {
                rfkill.set_software_lock (RFKillDeviceType.WLAN, !active);
                nm_client.dbus_set_property.begin (
                    NM.DBUS_PATH, NM.DBUS_INTERFACE,
                    "WirelessEnabled", active,
                    -1, null, (obj, res) => {
                        try {
                            ((NM.Client) obj).dbus_set_property.end (res);
                        } catch (Error e) {
                            warning ("Error activating wifi item: %s", e.message);
                        }
                    }
                );
            }
        });
    }

    private void update () {
        if (get_mapped ()) {
            sync_access_points ();
        }

        /* Before the state, which is read along with the network's name */
        active_ap = wifi_device.get_active_access_point ();
        if (active_ap != null && active_ap.ssid != null) {
            active_ap_name = NM.Utils.ssid_to_utf8 (active_ap.ssid.get_data ());
        }

        switch (wifi_device.state) {
        case NM.DeviceState.UNKNOWN:
        case NM.DeviceState.UNMANAGED:
        case NM.DeviceState.FAILED:
            state = State.FAILED_WIFI;
            if (active_wifi_item != null) {
                active_wifi_item.state = wifi_device.state;
            }
            cancel_scan ();
            break;

        case NM.DeviceState.DEACTIVATING:
        case NM.DeviceState.UNAVAILABLE:
            cancel_scan ();
            state = State.DISCONNECTED;
            break;
        case NM.DeviceState.DISCONNECTED:
            set_scan_placeholder ();
            state = State.DISCONNECTED;
            break;

        case NM.DeviceState.PREPARE:
        case NM.DeviceState.CONFIG:
        case NM.DeviceState.NEED_AUTH:
        case NM.DeviceState.IP_CONFIG:
        case NM.DeviceState.IP_CHECK:
        case NM.DeviceState.SECONDARIES:
            set_scan_placeholder ();
            state = State.CONNECTING_WIFI;
            break;

        case NM.DeviceState.ACTIVATED:
            set_scan_placeholder ();

            /* That can happen if active_ap has not been added yet, at startup. */
            if (active_ap != null) {
                state = strength_to_state (active_ap.get_strength ());
            } else {
                state = State.CONNECTED_WIFI_WEAK;
            }
            break;
        }

        debug ("New network state: %s", state.to_string ());

        /* Wifi */
        software_locked = false;
        hardware_locked = false;
        foreach (var device in rfkill.get_devices ()) {
            if (device.device_type != RFKillDeviceType.WLAN) {
                continue;
            }

            if (device.software_lock) {
                software_locked = true;
            }

            if (device.hardware_lock) {
                hardware_locked = true;
            }
        }

        locked = hardware_locked || software_locked;

        update_active_ap ();

        wifi_item.set_sensitive (!hardware_locked);
        wifi_item.active = !locked;

        if (wifi_device.state == NM.DeviceState.UNAVAILABLE || state == Network.State.FAILED_WIFI) {
            revealer.reveal_child = false;
            hidden_sensitivity = false;
        } else {
            revealer.reveal_child = true;
            hidden_sensitivity = true;
        }

        /* Wi-Fi coming on while the popover is open is worth a look */
        if (scanning_open && wifi_device.state == NM.DeviceState.DISCONNECTED
            && last_device_state == NM.DeviceState.UNAVAILABLE) {
            request_scan ();
        }
        last_device_state = wifi_device.state;
    }

    private async void wifi_activate_cb (WifiMenuItem i) requires (device != null) {
        /* Do not activate connection if it is already activated */
        if (wifi_device.get_active_access_point () == i.ap) {
            return;
        }

        if (permission == null) {
            try {
                permission = yield new Polkit.Permission (
                    "com.oculusdesktop.panel.network.administration",
                    new Polkit.UnixProcess (Posix.getpid ())
                );
            } catch (Error e) {
                warning ("Can't get permission to add Wi-Fi network without prompting for admin: %s", e.message);
            }
        }

        // See if we already have a connection configured for this AP and try connecting if so
        var connections = nm_client.get_connections ();
        var device_connections = wifi_device.filter_connections (connections);
        var ap_connections = i.ap.filter_connections (device_connections);

        var valid_connection = get_valid_connection (i.ap, ap_connections);
        if (valid_connection != null) {
            nm_client.activate_connection_async.begin (valid_connection, wifi_device, i.ap.get_path (), null, null);
            return;
        }

        // Always create a proper connection and wireless setting for libnma
        var s_con = new NM.SettingConnection () {
            id = NM.Utils.ssid_to_utf8 (i.ap.get_ssid ().get_data ()),
            uuid = NM.Utils.uuid_generate (),
            type = NM.SettingWireless.SETTING_NAME
        };

        var s_wifi = new NM.SettingWireless () {
            ssid = i.ap.get_ssid ()
        };

        var connection = NM.SimpleConnection.new ();
        connection.add_setting (s_con);
        connection.add_setting (s_wifi);

        var flags = i.ap.get_wpa_flags () | i.ap.get_rsn_flags ();
        if (flags != NM.@80211ApSecurityFlags.NONE) {
            if (NM.@80211ApSecurityFlags.KEY_MGMT_OWE in flags ||
                NM.@80211ApSecurityFlags.KEY_MGMT_OWE_TM in flags) {
                var s_wsec = new NM.SettingWirelessSecurity () {
                    key_mgmt = "owe"
                };

                connection.add_setting (s_wsec);
            }

            if (NM.@80211ApSecurityFlags.KEY_MGMT_SAE in flags) {
                var s_wsec = new NM.SettingWirelessSecurity () {
                    key_mgmt = "sae"
                };

                connection.add_setting (s_wsec);
            }

            // If the AP is WPA[2]-Enterprise then we need to set up a minimal 802.1x setting before
            // prompting the user to configure the authentication, otherwise, the dialog works out
            // what sort of credentials to prompt for automatically
            if (NM.@80211ApSecurityFlags.KEY_MGMT_802_1X in flags) {
                var s_wsec = new NM.SettingWirelessSecurity () {
                    key_mgmt = "wpa-eap"
                };

                var s_8021x = new NM.Setting8021x () {
                    phase2_auth = "mschapv2"
                };
                s_8021x.add_eap_method ("ttls");

                connection.add_setting (s_wsec);
                connection.add_setting (s_8021x);
            }

            // In theory, we could just activate normal WEP/WPA connections without spawning a WifiDialog
            // and NM would create its own dialog, but Mutter's focus stealing prevention often hides it
            // so we spawn our own
            var wifi_dialog = new NMA.WifiDialog (nm_client, connection, wifi_device, i.ap, false) {
                deletable = false
            };
            wifi_dialog.transient_for = (Gtk.Window) get_root ();

            wifi_dialog.response.connect ((response) => {
                if (response == Gtk.ResponseType.OK) {
                    // Can't re-use connection because we need credentials etc
                    NM.Device device;
                    NM.AccessPoint? access_point = null;
                    var dialog_connection = wifi_dialog.get_connection (out device, out access_point);

                    connect_to_network.begin (dialog_connection, device, access_point);
                }

                wifi_dialog.destroy ();
            });

            wifi_dialog.present ();
        } else {
            nm_client.add_and_activate_connection_async.begin (
                connection,
                wifi_device,
                i.ap.get_path (),
                null,
                (obj, res) => {
                    try {
                        nm_client.add_and_activate_connection_async.end (res);
                    } catch (Error error) {
                        warning (error.message);
                    }
                }
            );
        }

        /* Do an update at the next iteration of the main loop, so as every
         * signal is flushed (for instance signals responsible for radio button
         * checked) */
        queue_update ();
    }

    public void start_scanning () {
        scanning_open = true;
        request_scan ();
    }

    public void cancel_scanning () {
        scanning_open = false;
        wifi_scan_cancellable.cancel ();
    }

    private void request_scan () {
        wifi_scan_cancellable.cancel ();
        wifi_scan_cancellable = new Cancellable ();
        wifi_device.request_scan_async.begin (wifi_scan_cancellable, null);
    }

    private NM.Connection? get_valid_connection (NM.AccessPoint ap, GenericArray<NM.Connection> ap_connections) {
        for (int i = 0; i < ap_connections.length; i++) {
            weak NM.Connection connection = ap_connections.get (i);
            if (ap.connection_valid (connection)) {
                return connection;
            }
        }

        return null;
    }

    public void connect_to_hidden () {
        var hidden_dialog = new NMA.WifiDialog.for_other (nm_client) {
            deletable = false
        };
        hidden_dialog.transient_for = (Gtk.Window) get_root ();

        hidden_dialog.response.connect ((response) => {
            if (response == Gtk.ResponseType.OK) {
                NM.Device device;
                NM.AccessPoint? access_point = null;
                var dialog_connection = hidden_dialog.get_connection (out device, out access_point);

                connect_to_network.begin (dialog_connection, device, access_point);
            }

            hidden_dialog.destroy ();
        });

        hidden_dialog.present ();
    }

    private async void connect_to_network (NM.Connection connection, NM.Device device, NM.AccessPoint? access_point) {
        NM.Connection? fuzzy = null;
        nm_client.get_connections ().foreach ((possible) => {
            if (connection.compare (possible, NM.SettingCompareFlags.FUZZY | NM.SettingCompareFlags.IGNORE_ID)) {
                fuzzy = possible;
            }
        });

        string? path = access_point?.get_path ();

        if (fuzzy != null) {
            try {
                yield nm_client.activate_connection_async (fuzzy, wifi_device, path, null);
            } catch (Error error) {
                critical (error.message);
            }

            return;
        }

        unowned var setting_wireless = connection.get_setting_wireless ();
        if (setting_wireless != null && setting_wireless.get_mode () == "adhoc") {
            var connection_setting = connection.get_setting_connection ();
            if (connection_setting == null) {
                connection_setting = new NM.SettingConnection ();
            }

            connection.add_setting (connection_setting);
        }

        try {
            yield nm_client.add_and_activate_connection_async (connection, device, path, null);
        } catch (Error error) {
            critical (error.message);
        }
    }

    /* Brings the rows in line with the access points there are, leaving the rest alone */
    private void sync_access_points () {
        var gone = new HashTable<NM.AccessPoint, WifiMenuItem> (direct_hash, direct_equal);
        rows_by_ap.foreach ((ap, row) => gone[ap] = row);

        /* Added before removed, so that a network whose access point is replaced keeps its row */
        foreach (unowned var ap in wifi_device.get_access_points ().data) {
            if (!gone.remove (ap) && !rows_by_ap.contains (ap)) {
                add_access_point (ap);
            }
        }

        gone.foreach ((ap, row) => remove_access_point (ap, row));
    }

    private void add_access_point (NM.AccessPoint ap) {
        /* Sometimes network manager sends a (fake?) AP without a valid ssid. */
        if (ap.ssid == null) {
            return;
        }

        var row = rows_by_ssid[ap.ssid];
        if (row == null) {
            row = new WifiMenuItem (ap, blank_item);
            rows_by_ssid[ap.ssid] = row;
            wifi_list.append (row);
        } else {
            row.add_ap (ap);
        }
        rows_by_ap[ap] = row;
    }

    private void remove_access_point (NM.AccessPoint ap, WifiMenuItem row) {
        var ssid = row.ssid;
        rows_by_ap.remove (ap);
        if (!row.remove_ap (ap)) {
            rows_by_ssid.remove (ssid);
            if (active_wifi_item == row) {
                active_wifi_item = null;
            }
            wifi_list.remove (row);
        }
    }

    private void update_active_ap () {
        debug ("Update active AP");

        if (active_wifi_item != null) {
            if (active_wifi_item.state == NM.DeviceState.CONFIG) {
                active_wifi_item.state = NM.DeviceState.DISCONNECTED;
            }
            active_wifi_item = null;
        }

        if (active_ap == null) {
            debug ("No active AP");
            blank_item.active = true;
        } else {
            debug ("Active ap: %s", active_ap_name);

            var row = active_ap.ssid != null ? rows_by_ssid[active_ap.ssid] : null;
            if (row != null) {
                row.active = true;
                active_wifi_item = row;
                active_wifi_item.state = device.state;
            } else {
                /* This can happen at start, when the access point list is populated. */
                debug ("Active AP not added");
            }
        }
    }

    private Network.State strength_to_state (uint8 strength) {
        if (strength < 30) {
            return Network.State.CONNECTED_WIFI_WEAK;
        } else if (strength < 55) {
            return Network.State.CONNECTED_WIFI_OK;
        } else if (strength < 80) {
            return Network.State.CONNECTED_WIFI_GOOD;
        } else {
            return Network.State.CONNECTED_WIFI_EXCELLENT;
        }
    }

    private void cancel_scan () {
        if (timeout_scan > 0) {
            Source.remove (timeout_scan);
            timeout_scan = 0;
        }
    }

    private void set_scan_placeholder () {
        // this state is the previous state (because this method is called before putting the new state)
        if (state == State.DISCONNECTED) {
            placeholder.visible_child_name = "scanning";
            cancel_scan ();
            timeout_scan = Timeout.add (5000, () => {
                timeout_scan = 0;
                placeholder.visible_child_name = "no-aps";
                return false;
            });
        }
    }

    /* Static: a method here would have the list hold its own section, which then never goes away */
    private static int sort_func (Gtk.ListBoxRow r1, Gtk.ListBoxRow r2) {
        if (r1 == null || r2 == null) {
            return 0;
        }

        var w1 = (WifiMenuItem)r1;
        var w2 = (WifiMenuItem)r2;

        return w2.strength - w1.strength;
    }
}
