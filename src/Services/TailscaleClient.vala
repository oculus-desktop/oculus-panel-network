/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* Read-only view of the oculus-tailscale session service (never started from here), plus the few calls the panel
 * makes. Everything else about Tailscale lives in Settings > Network. */
public class Network.TailscaleClient : Object {
    /* "Running", "Stopped", "NeedsLogin", "NeedsMachineAuth", "Starting", "Disabled" or "Unavailable" */
    public string state { get; private set; default = "Disabled"; }
    public string exit_node { get; private set; default = ""; }
    public bool exit_node_paused { get; private set; default = false; }
    /* A parent manages this computer: Tailscale can't be changed from this account */
    public bool managed { get; private set; default = false; }
    public string peers { get; private set; default = "[]"; }

    /* Tailscale has been turned on, so the panel has something to show */
    public bool available {
        get { return state != "Disabled" && state != "Unavailable"; }
    }

    public bool connected {
        get { return state == "Running"; }
    }

    public signal void changed ();

    private DBusProxy? proxy = null;

    construct {
        DBusProxy.create_for_bus.begin (
            BusType.SESSION, DBusProxyFlags.DO_NOT_AUTO_START, null,
            "com.oculusdesktop.tailscale", "/com/oculusdesktop/Tailscale1", "com.oculusdesktop.Tailscale1", null,
            (obj, res) => {
                try {
                    proxy = DBusProxy.create_for_bus.end (res);
                    proxy.g_properties_changed.connect (() => update ());
                    proxy.notify["g-name-owner"].connect (() => update ());
                    update ();
                } catch (Error e) {
                    debug ("Tailscale is not available: %s", e.message);
                }
            }
        );
    }

    private string read_string (string name, string fallback) {
        var value = proxy != null ? proxy.get_cached_property (name) : null;
        return value != null ? value.get_string () : fallback;
    }

    private void update () {
        state = proxy != null && proxy.g_name_owner != null ? read_string ("State", "Disabled") : "Disabled";
        exit_node = read_string ("ExitNode", "");
        peers = read_string ("Peers", "[]");

        var paused = proxy != null ? proxy.get_cached_property ("ExitNodePaused") : null;
        exit_node_paused = paused != null && paused.get_boolean ();

        var parent = proxy != null ? proxy.get_cached_property ("Managed") : null;
        managed = parent != null && parent.get_boolean ();

        changed ();
    }

    public void call_method (string method, Variant? parameters = null) {
        if (proxy == null) {
            return;
        }

        proxy.call.begin (method, parameters, DBusCallFlags.NONE, -1, null, (obj, res) => {
            try {
                proxy.call.end (res);
            } catch (Error e) {
                warning ("Tailscale %s failed: %s", method, e.message);
                update ();
            }
        });
    }

    public void request_connected (bool on) {
        call_method (on ? "Up" : "Down");
    }

    public void request_exit_node (string address) {
        call_method ("SetExitNode", new Variant ("(s)", address));
    }
}
