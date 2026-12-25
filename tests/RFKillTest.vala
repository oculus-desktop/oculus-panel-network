/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

/* RFKillManager against a socket standing in for /dev/rfkill */

private struct Event {
    uint32 idx;
    uint8 type;
    uint8 op;
    uint8 soft;
    uint8 hard;
}

private const uint8 ADD = 0;
private const uint8 DELETE = 1;
private const uint8 CHANGE = 2;
private const uint8 CHANGE_ALL = 3;

private class Kernel {
    public RFKillManager manager = new RFKillManager ();
    private int fds[2];

    public Kernel () {
        assert_cmpint ((int) Posix.socketpair (Posix.AF_UNIX, Posix.SOCK_SEQPACKET, 0, fds), CompareOperator.EQ, 0);
        Posix.fcntl (fds[0], Posix.F_SETFL, Posix.O_NONBLOCK);
    }

    public void send (uint32 idx, RFKillDeviceType type, uint8 op, bool soft = false, bool hard = false) {
        var event = Event () { idx = idx, type = (uint8) type, op = op, soft = soft ? 1 : 0, hard = hard ? 1 : 0 };
        assert_cmpint ((int) Posix.write (fds[0], &event, sizeof (Event)), CompareOperator.EQ, (int) sizeof (Event));
    }

    /* What the manager wrote back, or false when it wrote nothing */
    public bool receive (out Event event) {
        event = Event ();
        return Posix.read (fds[0], &event, sizeof (Event)) == sizeof (Event);
    }

    public void start () {
        manager.watch (fds[1]);
    }

    public void dispatch () {
        while (MainContext.default ().iteration (false)) {}
    }

    ~Kernel () {
        Posix.close (fds[0]);
    }
}

private void test_initial_state_and_events () {
    var kernel = new Kernel ();
    kernel.send (0, WLAN, ADD);
    kernel.send (1, BLUETOOTH, ADD, true);

    int added = 0;
    int changed = 0;
    int deleted = 0;
    kernel.manager.device_added.connect (() => added++);
    kernel.manager.device_changed.connect (() => changed++);
    kernel.manager.device_deleted.connect (() => deleted++);
    kernel.start ();

    assert_cmpint ((int) added, CompareOperator.EQ, 2);
    unowned var first = kernel.manager.get_devices ().nth_data (0);
    assert_true (first.device_type == RFKillDeviceType.WLAN);
    assert_false (first.software_lock);
    assert_false (first.hardware_lock);
    assert_true (kernel.manager.get_devices ().nth_data (1).software_lock);

    kernel.send (0, WLAN, CHANGE, true, true);
    kernel.dispatch ();
    assert_cmpint ((int) changed, CompareOperator.EQ, 1);
    var device = kernel.manager.get_devices ().nth_data (0);
    assert_true (device.software_lock);
    assert_true (device.hardware_lock);

    /* Events for devices that were never announced are ignored */
    kernel.send (9, WLAN, CHANGE, true);
    kernel.send (9, WLAN, DELETE);
    kernel.dispatch ();
    assert_cmpint ((int) changed, CompareOperator.EQ, 1);
    assert_cmpint ((int) deleted, CompareOperator.EQ, 0);

    kernel.send (0, WLAN, DELETE);
    kernel.dispatch ();
    assert_cmpint ((int) deleted, CompareOperator.EQ, 1);
    assert_cmpint ((int) kernel.manager.get_devices ().length (), CompareOperator.EQ, 1);
    assert_true (kernel.manager.get_devices ().nth_data (0).device_type == RFKillDeviceType.BLUETOOTH);
}

private void test_airplane_mode_reading () {
    var kernel = new Kernel ();
    kernel.send (0, WLAN, ADD, true);
    kernel.send (1, WMAN, ADD);
    kernel.send (2, BLUETOOTH, ADD);
    kernel.start ();
    assert_false (kernel.manager.airplane_mode);

    /* Bluetooth staying on doesn't keep airplane mode off */
    kernel.send (1, WMAN, CHANGE, true);
    kernel.dispatch ();
    assert_true (kernel.manager.airplane_mode);

    /* Every radio switched off by a hardware key counts too */
    kernel.send (0, WLAN, CHANGE, false, true);
    kernel.send (1, WMAN, CHANGE, false, true);
    kernel.dispatch ();
    assert_true (kernel.manager.airplane_mode);
}

private void test_airplane_mode_writing () {
    var kernel = new Kernel ();
    kernel.send (0, WLAN, ADD);
    kernel.send (1, BLUETOOTH, ADD, false, true);
    kernel.start ();
    Event event;

    kernel.manager.airplane_mode = true;
    RFKillDeviceType[] radios = { WLAN, UWB, WIMAX, WMAN };
    foreach (var type in radios) {
        assert_true (kernel.receive (out event));
        assert_true (event.type == type);
        assert_true (event.op == CHANGE_ALL);
        assert_cmpint ((int) event.soft, CompareOperator.EQ, 1);
    }
    assert_false (kernel.receive (out event));

    /* Leaving airplane mode also unlocks a Bluetooth adapter the hardware key took down */
    kernel.manager.airplane_mode = false;
    foreach (var type in radios) {
        assert_true (kernel.receive (out event));
        assert_true (event.type == type);
        assert_cmpint ((int) event.soft, CompareOperator.EQ, 0);
    }
    assert_true (kernel.receive (out event));
    assert_true (event.type == RFKillDeviceType.BLUETOOTH);
    assert_cmpint ((int) event.soft, CompareOperator.EQ, 0);
    assert_false (kernel.receive (out event));
}

private void test_single_device_lock () {
    var kernel = new Kernel ();
    kernel.send (7, WLAN, ADD);
    kernel.start ();

    kernel.manager.get_devices ().nth_data (0).software_lock = true;

    Event event;
    assert_true (kernel.receive (out event));
    assert_cmpint ((int) event.idx, CompareOperator.EQ, 7);
    assert_true (event.op == CHANGE);
    assert_cmpint ((int) event.soft, CompareOperator.EQ, 1);
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/rfkill/events", test_initial_state_and_events);
    Test.add_func ("/rfkill/airplane-mode/read", test_airplane_mode_reading);
    Test.add_func ("/rfkill/airplane-mode/write", test_airplane_mode_writing);
    Test.add_func ("/rfkill/device-lock", test_single_device_lock);
    return Test.run ();
}
