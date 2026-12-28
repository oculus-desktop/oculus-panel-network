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

test('tailscale', executable(
    'test-tailscale',
    'TailscaleTest.vala',
    src / 'Services' / 'TailscaleClient.vala',
    src / 'Widgets' / 'TailscaleSection.vala',
    dependencies: test_deps,
    build_by_default: false,
))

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
test('plugin', executable(
    'test-plugin',
    'PluginTest.vala',
    'FakeSystemBus.vala',
    'Stall.vala',
    config_file,
    plugin_sources,
    gresource,
    dependencies: plugin_deps,
    build_by_default: false,
), timeout: 120)
