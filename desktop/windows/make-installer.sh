#!/bin/sh
# Makes FileKey's installer for Windows. It needs makensis (NSIS 3.08 or later), which there is for every system.
#   windows/make-installer.sh FileKey.exe LICENSES FOLDER [ARM_FOLDER]
# FOLDER has filekey.exe and filekey_explorer.dll for x64, as `cargo build --release` made them, and ARM_FOLDER those for ARM. If there's
# a FileKey.msix with them, that goes in too: what make-package.ps1 made, and then signed. LICENSES is what licenses/make.sh wrote.
set -eu
whole() { (cd "$1" && pwd -W 2>/dev/null || pwd); }
out="$(whole "$(dirname "$1")")/$(basename "$1")"
licenses="$(whole "$(dirname "$2")")/$(basename "$2")"
x64="$(whole "$3")"
arm="${4:+$(whole "$4")}"
cd "$(dirname "$0")"
numbers="$(sed -n 's/^version = "\(.*\)"$/\1/p' ../Cargo.toml | head -n 1)"
makensis -V2 -WX -DVERSION="${numbers%.0}" -DNUMBERS="$numbers.0" -DLICENSES="$licenses" -DX64="$x64" ${arm:+-DARM64="$arm"} -DOUT="$out" installer.nsi
echo "$out"
