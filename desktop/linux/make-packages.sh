#!/bin/bash
# Makes FileKey's packages for Linux: a .deb, an .rpm, and a .tar.gz for everything else.
#   linux/make-packages.sh OUT_FOLDER PROGRAM LICENSES
# PROGRAM is what `cargo build --release` made, for the kind of processor that this runs on, and LICENSES is what licenses/make.sh
# wrote. It needs dpkg-dev and rpm, so Debian or Ubuntu. FileKey then runs on systems as old as the one that PROGRAM was made on.
set -euo pipefail
mkdir -p "$1"
out="$(realpath "$1")" program="$(realpath "$2")" licenses="$(realpath "$3")"
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# "FileKey for Linux 1.0 (build 20261222.1343)"
read -r version build < <("$program" --version | sed -n 's/^FileKey for Linux \(.*\) (build \(.*\))$/\1 \2/p')
processor="$(uname -m)"

# What goes into every one of them, as it goes into /usr.
put() { install -D -m "${3:-644}" "$1" "$work/usr/$2"; }
put "$program" bin/filekey 755
put app.filekey.FileKey.desktop share/applications/app.filekey.FileKey.desktop
put app.filekey.FileKey.metainfo.xml share/metainfo/app.filekey.FileKey.metainfo.xml
put app.filekey.FileKey.mime.xml share/mime/packages/app.filekey.FileKey.xml
for icon in ../icons/document/*.png; do # The app's icon has more sizes, for Windows.
    size="$(basename "$icon" .png)"
    put "../icons/app/$size.png" "share/icons/hicolor/${size}x$size/apps/app.filekey.FileKey.png"
    put "$icon" "share/icons/hicolor/${size}x$size/mimetypes/application-x-filekey.png"
done
put file-managers/filekey.py share/nautilus-python/extensions/filekey.py
put file-managers/filekey.py share/caja-python/extensions/filekey.py
for item in encrypt decrypt; do
    put "file-managers/nemo-$item.nemo_action" "share/nemo/actions/filekey-$item.nemo_action"
    put "file-managers/dolphin-$item.desktop" "share/kio/servicemenus/filekey-$item.desktop"
    put "file-managers/thunar-$item.desktop" "share/Thunar/sendto/filekey-$item.desktop"
    put "file-managers/pcmanfm-$item.desktop" "share/file-manager/actions/filekey-$item.desktop"
done
put ../../LICENSE share/doc/filekey/copyright
put "$licenses" share/doc/filekey/licenses.txt

# The .deb. FileKey opens some libraries by name once it runs, which dpkg-shlibdeps can't see.
mkdir -p "$work/deb/DEBIAN" "$work/debian"
cp -r "$work/usr" "$work/deb/usr"
echo "Source: filekey" >"$work/debian/control" # dpkg-shlibdeps goes nowhere without one.
linked="$(cd "$work" && dpkg-shlibdeps -O -e usr/bin/filekey | sed -n 's/^shlibs:Depends=//p')"
cat >"$work/deb/DEBIAN/control" <<END
Package: filekey
Version: $version-$build
Architecture: $(dpkg --print-architecture)
Maintainer: FileKey <contact@filekey.app>
Installed-Size: $(du -sk --apparent-size "$work/usr" | cut -f1)
Section: utils
Priority: optional
Homepage: https://filekey.app
Depends: $linked, libwayland-client0, libx11-6, libx11-xcb1, libxcursor1, libxi6, libxkbcommon-x11-0, libxkbcommon0
Recommends: python3-nautilus, xdg-desktop-portal-gtk | xdg-desktop-portal-backend, xdg-utils
Suggests: python3-caja
Description: Encrypt and decrypt files with your passkey
 Right-click any file or folder and choose "Encrypt with FileKey". Only your
 passkey opens it again: one on your phone or on a security key. The same files
 open with FileKey for Mac and Windows, and on filekey.app.
END
dpkg-deb --root-owner-group -Zxz --build "$work/deb" "$out/filekey_${version}_$(dpkg --print-architecture).deb"

# The .rpm
rpmbuild -bb --quiet --define "_topdir $work/rpm" --define "tree $work/usr" --define "given_version $version" --define "given_build $build" filekey.spec
cp "$work/rpm/RPMS/$processor/filekey-$version-$build.$processor.rpm" "$out/filekey-$version.$processor.rpm"

# The .tar.gz, with a script that installs what's in it.
name="filekey-$version-linux-$processor"
mkdir "$work/$name"
cp -r "$work/usr/." install.sh "$work/$name"
tar -C "$work" --owner=0 --group=0 --numeric-owner --sort=name -czf "$out/$name.tar.gz" "$name"
ls -l "$out"
