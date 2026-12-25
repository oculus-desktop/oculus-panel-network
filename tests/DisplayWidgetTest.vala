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
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wired-connected-symbolic");
    widget.update_state (CONNECTED_WIRED, true);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wired-secure-symbolic");
    widget.update_state (CONNECTED_WIFI_WEAK, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-weak-symbolic");
    widget.update_state (CONNECTED_WIFI_OK, true);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-ok-secure-symbolic");
    widget.update_state (CONNECTED_WIFI_GOOD, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-good-symbolic");
    widget.update_state (CONNECTED_WIFI_EXCELLENT, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-excellent-symbolic");
    widget.update_state (CONNECTED_MOBILE_WEAK, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-cellular-signal-weak-symbolic");
    widget.update_state (CONNECTED_MOBILE_OK, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-cellular-signal-ok-symbolic");
    widget.update_state (CONNECTED_MOBILE_GOOD, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-cellular-signal-good-symbolic");
    widget.update_state (CONNECTED_MOBILE_EXCELLENT, true);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-cellular-signal-excellent-secure-symbolic");
    widget.update_state (DISCONNECTED_AIRPLANE_MODE, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-airplane-mode-symbolic");
    widget.update_state (CONNECTING_WIRED, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wired-acquiring-symbolic");
    widget.update_state (WIRED_UNPLUGGED, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wired-offline-symbolic");
    widget.update_state (FAILED_WIFI, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-offline-symbolic");
    widget.update_state (FAILED_MOBILE, false);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-cellular-offline-symbolic");
}

private void wait_for_icon_change (Gtk.Image image) {
    var before = image.icon_name;
    var deadline = get_monotonic_time () + 5 * TimeSpan.SECOND;
    while (image.icon_name == before) {
        assert_true (get_monotonic_time () < deadline);
        MainContext.default ().iteration (true);
    }
}

private void test_connecting_animation () {
    var widget = new Network.Widgets.DisplayWidget ();
    var image = image_at (widget, 0);
    var tick = Timeout.add (50, () => true);

    widget.update_state (CONNECTING_WIFI, false);
    wait_for_icon_change (image);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-ok-symbolic");
    wait_for_icon_change (image);
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wireless-signal-good-symbolic");

    widget.update_state (CONNECTING_MOBILE, false);
    wait_for_icon_change (image);
    assert_true (image.icon_name.has_prefix ("panel-network-cellular-signal-"));

    /* A settled state stops the animation */
    widget.update_state (CONNECTED_WIRED, false);
    var until = get_monotonic_time () + 700 * TimeSpan.MILLISECOND;
    while (get_monotonic_time () < until) {
        MainContext.default ().iteration (true);
    }
    assert_cmpstr (image.icon_name, CompareOperator.EQ, "panel-network-wired-connected-symbolic");
    Source.remove (tick);
}

private void test_extra_info_and_tailscale () {
    var widget = new Network.Widgets.DisplayWidget ();
    var tailscale = image_at (widget, 1);
    var revealer = (Gtk.Revealer) widget.get_last_child ();

    widget.update_state (CONNECTED_WIRED, false, "5G");
    assert_true (revealer.reveal_child);
    assert_cmpstr (((Gtk.Label) revealer.child).label, CompareOperator.EQ, "5G");
    widget.update_state (CONNECTED_WIRED, false);
    assert_false (revealer.reveal_child);

    assert_false (tailscale.visible);
    widget.update_tailscale (true, false);
    assert_true (tailscale.visible);
    assert_cmpstr (tailscale.tooltip_text, CompareOperator.EQ, "Using a Tailscale exit node");
    widget.update_tailscale (false, true);
    assert_true (tailscale.visible);
    assert_cmpstr (tailscale.icon_name, CompareOperator.EQ, "com.oculusdesktop.tailscale-paused-symbolic");
    assert_cmpstr (tailscale.tooltip_text, CompareOperator.EQ, "Tailscale exit node paused");
    widget.update_tailscale (false, false);
    assert_false (tailscale.visible);
}

private void test_settings_toggle () {
    var toggle = new Network.SettingsToggle () {
        action_name = "test.toggle",
        icon_name = "network-vpn-symbolic",
        text = "Office VPN"
    };
    var button = (Gtk.ToggleButton) toggle.get_first_child ();
    var label = (Gtk.Label) toggle.get_last_child ();

    assert_cmpstr (button.action_name, CompareOperator.EQ, "test.toggle");
    assert_cmpstr (button.icon_name, CompareOperator.EQ, "network-vpn-symbolic");
    assert_cmpstr (label.label, CompareOperator.EQ, "Office VPN");
    assert_true (label.mnemonic_widget == button);

    var action = new SimpleAction.stateful ("toggle", null, new Variant.boolean (false));
    action.activate.connect (() => action.set_state (new Variant.boolean (!action.get_state ().get_boolean ())));
    var group = new SimpleActionGroup ();
    group.add_action (action);
    toggle.insert_action_group ("test", group);

    button.clicked ();
    assert_true (action.get_state ().get_boolean ());
    assert_true (button.active);
}

private void test_state_priority () {
    /* Lower wins: what is still connecting shows over what is already up, and failures over being offline */
    Network.State[] order = {
        CONNECTING_WIRED, CONNECTING_WIFI, CONNECTING_MOBILE, CONNECTED_WIRED, CONNECTED_WIFI_GOOD,
        CONNECTED_MOBILE_GOOD, FAILED, DISCONNECTED_AIRPLANE_MODE, DISCONNECTED
    };
    for (int i = 1; i < order.length; i++) {
        assert_cmpint (order[i - 1].get_priority (), CompareOperator.LT, order[i].get_priority ());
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
