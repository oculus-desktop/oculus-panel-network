/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* Tailscale in the network popover: connect or disconnect, and pick an exit node. Hidden until Tailscale is turned on. */
public class Network.Widgets.TailscaleSection : Gtk.Box {
    public TailscaleClient client { get; construct; }
    public signal void settings_requested ();

    private Gtk.Image image;
    private Gtk.Switch toggle;
    private Gtk.Label status_label;
    private Gtk.Revealer exit_revealer;
    private Gtk.DropDown exit_dropdown;
    private string[] exit_addresses = {};
    private bool updating = false;
    private bool dirty = true;

    public TailscaleSection (TailscaleClient client) {
        Object (client: client, orientation: Gtk.Orientation.VERTICAL, spacing: 0);
    }

    construct {
        image = new Gtk.Image.from_icon_name ("com.oculusdesktop.tailscale-symbolic") {
            pixel_size = 24
        };

        var title = new Gtk.Label (_("Tailscale")) {
            halign = START,
            xalign = 0
        };

        status_label = new Gtk.Label ("") {
            halign = START,
            xalign = 0
        };
        status_label.add_css_class (Granite.STYLE_CLASS_SMALL_LABEL);
        status_label.add_css_class (Granite.STYLE_CLASS_DIM_LABEL);

        var labels = new Gtk.Box (VERTICAL, 0) {
            hexpand = true,
            valign = CENTER
        };
        labels.append (title);
        labels.append (status_label);

        toggle = new Gtk.Switch () {
            valign = CENTER
        };
        toggle.update_property_value ({ LABEL }, { _("Tailscale") });

        var row = new Gtk.Box (HORIZONTAL, 12) {
            margin_top = 6,
            margin_bottom = 6,
            margin_start = 12,
            margin_end = 12
        };
        row.append (image);
        row.append (labels);
        row.append (toggle);

        var exit_label = new Gtk.Label (_("Exit node")) {
            hexpand = true,
            xalign = 0
        };

        exit_dropdown = new Gtk.DropDown (new Gtk.StringList (null), null) {
            valign = CENTER
        };

        var exit_row = new Gtk.Box (HORIZONTAL, 12) {
            margin_bottom = 6,
            margin_start = 12,
            margin_end = 12
        };
        exit_row.append (exit_label);
        exit_row.append (exit_dropdown);

        exit_revealer = new Gtk.Revealer () {
            child = exit_row
        };

        append (row);
        append (exit_revealer);
        append (new Gtk.Separator (HORIZONTAL) {
            margin_top = 3,
            margin_bottom = 3
        });

        toggle.notify["active"].connect (() => {
            if (!updating) {
                // Signing in needs the browser, which Settings handles
                if (client.state == "NeedsLogin" || client.state == "NeedsMachineAuth") {
                    // Putting the switch back lands here again, maybe after this handler has returned,
                    // and there is nothing to disconnect
                    if (toggle.active) {
                        toggle.active = false;
                        settings_requested ();
                    }
                    return;
                }
                client.request_connected (toggle.active);
            }
        });

        exit_dropdown.notify["selected"].connect (() => {
            if (!updating && exit_dropdown.selected < exit_addresses.length) {
                client.request_exit_node (exit_addresses[exit_dropdown.selected]);
            }
        });

        client.changed.connect (changed);
        map.connect (refresh);
        changed ();
    }

    /* Whether there is anything to show is always followed, the rest only while it can be seen */
    private void changed () {
        dirty = true;
        visible = client.available;
        if (get_mapped ()) {
            refresh ();
        }
    }

    private void refresh () {
        if (!dirty) {
            return;
        }
        dirty = false;
        updating = true;

        toggle.active = client.state == "Running" || client.state == "Starting";
        switch (client.state) {
            case "Running":
                status_label.label = client.exit_node != "" ? _("Connected, using an exit node")
                    : client.exit_node_paused ? _("Connected, exit node paused")
                    : _("Connected");
                break;
            case "Starting":
                status_label.label = _("Connecting…");
                break;
            case "NeedsLogin":
            case "NeedsMachineAuth":
                status_label.label = _("Sign in required");
                break;
            default:
                status_label.label = _("Off");
                break;
        }

        toggle.sensitive = !client.managed;
        if (client.managed) {
            status_label.label = _("%s, managed by your parent").printf (status_label.label);
        }

        if (client.exit_node_paused) {
            image.icon_name = "com.oculusdesktop.tailscale-paused-symbolic";
        } else if (client.connected && client.exit_node != "") {
            image.icon_name = "com.oculusdesktop.tailscale-exit-node-symbolic";
        } else if (client.state == "Running" || client.state == "Starting") {
            image.icon_name = "com.oculusdesktop.tailscale-symbolic";
        } else {
            image.icon_name = "com.oculusdesktop.tailscale-disconnected-symbolic";
        }

        // Exit nodes: "None" plus every peer that offers to be one
        string[] names = { _("None") };
        exit_addresses = {};
        exit_addresses += "";
        uint selected = 0;

        try {
            var parser = new Json.Parser ();
            parser.load_from_data (client.peers);
            foreach (var element in parser.get_root ().get_array ().get_elements ()) {
                var peer = element.get_object ();
                if (!peer.get_boolean_member ("exit_node_option")) {
                    continue;
                }

                var name = peer.get_string_member ("name");
                var ip = peer.get_string_member ("ip");
                names += peer.get_boolean_member ("online") ? name : _("%s (offline)").printf (name);
                exit_addresses += ip;
                if (client.exit_node != "" && client.exit_node == ip) {
                    selected = exit_addresses.length - 1;
                }
            }
        } catch (Error e) {
            warning ("Could not read the Tailscale devices: %s", e.message);
        }

        // A new list closes an open dropdown, so it is replaced only when its entries differ
        if (!lists (names)) {
            exit_dropdown.model = new Gtk.StringList (names);
        }
        exit_dropdown.selected = selected;
        exit_revealer.reveal_child = client.connected && exit_addresses.length > 1;
        exit_dropdown.sensitive = !client.managed;

        updating = false;
    }

    private bool lists (string[] names) {
        var model = (Gtk.StringList) exit_dropdown.model;
        if (model.get_n_items () != names.length) {
            return false;
        }
        for (int i = 0; i < names.length; i++) {
            if (model.get_string (i) != names[i]) {
                return false;
            }
        }
        return true;
    }
}
