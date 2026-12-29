
Name:           oculus-panel-network
Version:        27.0
Release:        %autorelease -b 13
Summary:        Network indicator for the panel
License:        GPL-2.0-or-later AND GPL-2.1-or-later AND GPL-3.0-or-later AND LGPL-2.1-or-later
URL:            https://github.com/oculus-desktop/oculus-panel-network
# This spec lives in the source repository; the archive is "git archive" of the released commit
Source0:        %{name}-%{version}.tar.gz

BuildRequires:  meson
BuildRequires:  gcc
BuildRequires:  vala
BuildRequires:  gettext
BuildRequires:  desktop-file-utils
BuildRequires:  libappstream-glib
BuildRequires:  sassc
BuildRequires:  git
BuildRequires:  pkgconfig(gio-2.0)
BuildRequires:  pkgconfig(glib-2.0)
BuildRequires:  pkgconfig(gobject-2.0)
BuildRequires:  pkgconfig(gobject-introspection-1.0)
BuildRequires:  pkgconfig(granite-9)
BuildRequires:  pkgconfig(gtk4)
BuildRequires:  pkgconfig(libnm)
BuildRequires:  pkgconfig(polkit-gobject-1)
BuildRequires:  pkgconfig(libnma-gtk4)
BuildRequires:  pkgconfig(orbylispanel)
BuildRequires:  pkgconfig(json-glib-1.0)
BuildRequires:  dbus-daemon
BuildRequires:  xorg-x11-server-Xvfb

%description
The panel indicator that shows the network connection and switches between
networks.

It originated at elementary OS (https://github.com/elementary/panel-network)
and is now maintained by Oculus Desktop.

%prep
%autosetup

%build
%meson 
%meson_build

%install
%meson_install
%find_lang com.oculusdesktop.panel.network

%check
# as the repositories' CI runs them: a virtual X display, no accessibility bus, software rendering
export LANG=C.UTF-8 NO_AT_BRIDGE=1 GTK_A11Y=none GSK_RENDERER=cairo GSETTINGS_BACKEND=memory GDK_BACKEND=x11
export XDG_RUNTIME_DIR="$(mktemp -d)"
xvfb-run -a -s '-screen 0 1280x800x24' dbus-run-session -- meson test -C %{_vpath_builddir} --print-errorlogs --timeout-multiplier 3

%files -f com.oculusdesktop.panel.network.lang
%license COPYING
%{_libdir}/orbylispanel/
%{_metainfodir}/com.oculusdesktop.panel.network.metainfo.xml
%{_datadir}/polkit-1/actions/com.oculusdesktop.panel.network.policy

%changelog
%autochangelog
