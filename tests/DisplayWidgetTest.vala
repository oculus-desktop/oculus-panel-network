/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* The panel icon for each network state, and the popover's settings toggle */

private Gtk.Image image_at (Gtk.Widget widget, int index) {
    var child = widget.get_first_child ();
    for (int i = 0; i < index; i++) {
        child = child.get_next_sibling ();
    }

    return (Gtk.Image) child;
}

private void test_state_icons () {
    var widget = new Network.Widgets.DisplayWidget ();
    var image = image_at (widget, 0);

    widget.update_state (CONNECTED_WIRED, false);
    assert (image.icon_name == "panel-network-wired-connected-symbolic");
    widget.update_state (CONNECTED_WIRED, true);
    assert (image.icon_name == "panel-network-wired-secure-symbolic");
    widget.update_state (CONNECTED_WIFI_WEAK, false);
    assert (image.icon_name == "panel-network-wireless-signal-weak-symbolic");
    widget.update_state (CONNECTED_WIFI_OK, true);
    assert (image.icon_name == "panel-network-wireless-signal-ok-secure-symbolic");
    widget.update_state (CONNECTED_WIFI_GOOD, false);
    assert (image.icon_name == "panel-network-wireless-signal-good-symbolic");
    widget.update_state (CONNECTED_WIFI_EXCELLENT, false);
    assert (image.icon_name == "panel-network-wireless-signal-excellent-symbolic");
    widget.update_state (CONNECTED_MOBILE_WEAK, false);
    assert (image.icon_name == "panel-network-cellular-signal-weak-symbolic");
    widget.update_state (CONNECTED_MOBILE_OK, false);
    assert (image.icon_name == "panel-network-cellular-signal-ok-symbolic");
    widget.update_state (CONNECTED_MOBILE_GOOD, false);
    assert (image.icon_name == "panel-network-cellular-signal-good-symbolic");
    widget.update_state (CONNECTED_MOBILE_EXCELLENT, true);
    assert (image.icon_name == "panel-network-cellular-signal-excellent-secure-symbolic");
    widget.update_state (DISCONNECTED_AIRPLANE_MODE, false);
    assert (image.icon_name == "panel-network-airplane-mode-symbolic");
    widget.update_state (CONNECTING_WIRED, false);
    assert (image.icon_name == "panel-network-wired-acquiring-symbolic");
    widget.update_state (WIRED_UNPLUGGED, false);
    assert (image.icon_name == "panel-network-wired-offline-symbolic");
    widget.update_state (FAILED_WIFI, false);
    assert (image.icon_name == "panel-network-wireless-offline-symbolic");
    widget.update_state (FAILED_MOBILE, false);
    assert (image.icon_name == "panel-network-cellular-offline-symbolic");
}

private void wait_for_icon_change (Gtk.Image image) {
    var before = image.icon_name;
    var deadline = get_monotonic_time () + 5 * TimeSpan.SECOND;
    while (image.icon_name == before) {
        assert (get_monotonic_time () < deadline);
        MainContext.default ().iteration (true);
    }
}

private void test_connecting_animation () {
    var widget = new Network.Widgets.DisplayWidget ();
    var image = image_at (widget, 0);
    var tick = Timeout.add (50, () => true);

    widget.update_state (CONNECTING_WIFI, false);
    wait_for_icon_change (image);
    assert (image.icon_name == "panel-network-wireless-signal-ok-symbolic");
    wait_for_icon_change (image);
    assert (image.icon_name == "panel-network-wireless-signal-good-symbolic");

    widget.update_state (CONNECTING_MOBILE, false);
    wait_for_icon_change (image);
    assert (image.icon_name.has_prefix ("panel-network-cellular-signal-"));

    /* A settled state stops the animation */
    widget.update_state (CONNECTED_WIRED, false);
    var until = get_monotonic_time () + 700 * TimeSpan.MILLISECOND;
    while (get_monotonic_time () < until) {
        MainContext.default ().iteration (true);
    }
    assert (image.icon_name == "panel-network-wired-connected-symbolic");
    Source.remove (tick);
}

private void test_extra_info_and_tailscale () {
    var widget = new Network.Widgets.DisplayWidget ();
    var tailscale = image_at (widget, 1);
    var revealer = (Gtk.Revealer) widget.get_last_child ();

    widget.update_state (CONNECTED_WIRED, false, "5G");
    assert (revealer.reveal_child && ((Gtk.Label) revealer.child).label == "5G");
    widget.update_state (CONNECTED_WIRED, false);
    assert (!revealer.reveal_child);

    assert (!tailscale.visible);
    widget.update_tailscale (true, false);
    assert (tailscale.visible && tailscale.tooltip_text == "Using a Tailscale exit node");
    widget.update_tailscale (false, true);
    assert (tailscale.visible && tailscale.icon_name == "com.oculusdesktop.tailscale-paused-symbolic");
    assert (tailscale.tooltip_text == "Tailscale exit node paused");
    widget.update_tailscale (false, false);
    assert (!tailscale.visible);
}

private void test_settings_toggle () {
    var toggle = new Network.SettingsToggle () {
        action_name = "test.toggle",
        icon_name = "network-vpn-symbolic",
        text = "Office VPN"
    };
    var button = (Gtk.ToggleButton) toggle.get_first_child ();
    var label = (Gtk.Label) toggle.get_last_child ();

    assert (button.action_name == "test.toggle");
    assert (button.icon_name == "network-vpn-symbolic");
    assert (label.label == "Office VPN" && label.mnemonic_widget == button);

    var action = new SimpleAction.stateful ("toggle", null, new Variant.boolean (false));
    action.activate.connect (() => action.set_state (new Variant.boolean (!action.get_state ().get_boolean ())));
    var group = new SimpleActionGroup ();
    group.add_action (action);
    toggle.insert_action_group ("test", group);

    button.clicked ();
    assert (action.get_state ().get_boolean () && button.active);
}

private void test_state_priority () {
    /* Lower wins: what is still connecting shows over what is already up, and failures over being offline */
    Network.State[] order = {
        CONNECTING_WIRED, CONNECTING_WIFI, CONNECTING_MOBILE, CONNECTED_WIRED, CONNECTED_WIFI_GOOD,
        CONNECTED_MOBILE_GOOD, FAILED, DISCONNECTED_AIRPLANE_MODE, DISCONNECTED
    };
    for (int i = 1; i < order.length; i++) {
        assert (order[i - 1].get_priority () < order[i].get_priority ());
    }
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/network/state-priority", test_state_priority);
    if (Gtk.init_check ()) {
        Test.add_func ("/network/display/icons", test_state_icons);
        Test.add_func ("/network/display/animation", test_connecting_animation);
        Test.add_func ("/network/display/extra-info-and-tailscale", test_extra_info_and_tailscale);
        Test.add_func ("/network/settings-toggle", test_settings_toggle);
    } else {
        return 77;
    }

    return Test.run ();
}
