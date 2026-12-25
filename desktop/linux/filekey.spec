# FileKey's .rpm. make-packages.sh has put together already what goes into it, and says where that is.
Name: filekey
Version: %{given_version}
Release: %{given_build}
Summary: Encrypt and decrypt files with your passkey
License: GPL-3.0-or-later
URL: https://filekey.app

# FileKey opens these by name once it runs. rpmbuild sees the other libraries itself.
Requires: libwayland-client.so.0()(64bit)
Requires: libX11-xcb.so.1()(64bit)
Requires: libX11.so.6()(64bit)
Requires: libXcursor.so.1()(64bit)
Requires: libXi.so.6()(64bit)
Requires: libxkbcommon-x11.so.0()(64bit)
Requires: libxkbcommon.so.0()(64bit)
Requires: hicolor-icon-theme
# Any font will do, but it can't open a window without one.
Requires: font(:lang=en)
Recommends: xdg-desktop-portal
Recommends: xdg-utils
# These bring FileKey into the right-click menus of GNOME Files and of Caja.
Recommends: (nautilus-python if nautilus)
Recommends: (python3-nautilus if nautilus)
Recommends: (python3-caja if caja)

# It's as it should be already.
%global debug_package %{nil}
%global __os_install_post %{nil}
%global _build_id_links none
%global _binary_payload w6.xzdio

%description
Right-click any file or folder and choose "Encrypt with FileKey". Only your
passkey opens it again: one on your phone or on a security key. The same files
open with FileKey for Mac and Windows, and on filekey.app.

%install
mkdir -p %{buildroot}
cp -r %{tree} %{buildroot}/usr

%files
/usr/bin/filekey
/usr/share/applications/app.filekey.FileKey.desktop
/usr/share/doc/filekey
/usr/share/icons/hicolor/*/apps/app.filekey.FileKey.png
/usr/share/icons/hicolor/*/mimetypes/application-x-filekey.png
/usr/share/metainfo/app.filekey.FileKey.metainfo.xml
/usr/share/mime/packages/app.filekey.FileKey.xml
# Whole folders, since the file managers that they're for may not be there.
/usr/share/Thunar
/usr/share/caja-python
/usr/share/file-manager
/usr/share/kio
/usr/share/nautilus-python
/usr/share/nemo
