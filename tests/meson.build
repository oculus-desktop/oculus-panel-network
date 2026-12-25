# Built only for `meson test`
src = meson.project_source_root() / 'src'

test_deps = [
    dependency('gio-2.0'),
    dependency('glib-2.0'),
    dependency('gobject-2.0'),
    dependency('granite-7'),
    dependency('gtk4'),
    dependency('json-glib-1.0'),
    meson.get_compiler('vala').find_library('posix'),
]

test('rfkill', executable(
    'test-rfkill',
    'RFKillTest.vala', src / 'rfkill.vala',
    dependencies: test_deps,
    build_by_default: false,
))

tailscale_test = executable(
    'test-tailscale',
    'TailscaleTest.vala',
    src / 'Services' / 'TailscaleClient.vala',
    src / 'Widgets' / 'TailscaleSection.vala',
    dependencies: test_deps,
    build_by_default: false,
)

# It puts a fake service on the session bus, so it only runs on a bus of its own
dbus_run_session = find_program('dbus-run-session', required: false)
if dbus_run_session.found()
    test('tailscale', dbus_run_session, args: ['--', tailscale_test], depends: tailscale_test)
endif

test('display-widget', executable(
    'test-display-widget',
    'DisplayWidgetTest.vala',
    src / 'Utils.vala',
    src / 'Widgets' / 'DisplayWidget.vala',
    src / 'Widgets' / 'SettingsToggle.vala',
    dependencies: test_deps,
    build_by_default: false,
))

# The whole plugin against fake NetworkManager and ModemManager services on a private bus
if dbus_run_session.found()
    plugin_test = executable(
        'test-plugin',
        'PluginTest.vala',
        'FakeSystemBus.vala',
        config_file,
        plugin_sources,
        gresource,
        dependencies: plugin_deps,
        build_by_default: false,
    )
    test('plugin', dbus_run_session, args: ['--', plugin_test], depends: plugin_test, timeout: 120)
endif
