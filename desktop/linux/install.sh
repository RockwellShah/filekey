#!/bin/sh
# Installs FileKey from the folder that this is in. It needs no administrator.
#   ./install.sh             installs FileKey for you alone, in ~/.local, or updates it there
#   ./install.sh --remove    removes it again, and its settings. Your files and your passkeys stay as they are.
# Another folder goes at the end. For everyone on this computer, that's: sudo ./install.sh /usr/local
set -eu
umask 022
fail() { echo "$*" >&2 && exit 1; }

here="$(cd "$(dirname "$0")" && pwd)"
remove=
if [ "${1:-}" = --remove ]; then remove=yes && shift; fi
case "$here" in
    # It leaves itself behind there, for removing FileKey later.
    */share/filekey) to="${1:-${here%/share/filekey}}" ;;
    *) to="${1:-$HOME/.local}" ;;
esac
case "$to" in /*) ;; *) to="$PWD/$to" ;; esac
to="${to%/}"
# Each kind of file below would need its own way of writing these.
case "$to" in *[[:space:]\"\'\\%\$\`=\;\|\&\<\>*?#\(\)~]*) fail "FileKey can't be in $to: that has letters in it that can't be used." ;; esac
list="$to/share/filekey/installed.txt"

if [ "$remove" ]; then
    [ -e "$list" ] || fail "FileKey isn't installed in $to."
elif [ ! -e "$here/bin/filekey" ]; then
    fail "This installs FileKey only from the folder that it came in."
elif ! "$here/bin/filekey" --version; then
    fail "FileKey can't run on this system."
fi

# The one that's there goes first, so that no file of it stays behind.
if [ -e "$list" ]; then
    "$to/bin/filekey" --quit >/dev/null 2>&1 || true
    while read -r file; do rm -f "$to/$file"; done <"$list"
    sed 's|/[^/]*$||' "$list" | sort -ru | while read -r folder; do
        (cd "$to" && rmdir -p "$folder" 2>/dev/null) || true
    done
fi

if [ -z "$remove" ]; then
    mkdir -p "$to/share/filekey"
    { (cd "$here" && find bin share -type f) && printf '%s\n' share/filekey/install.sh share/filekey/installed.txt; } >"$list"
    while read -r file; do
        mkdir -p "$to/$(dirname "$file")"
        case "$file" in
            # Desktops don't always look for programs in this folder, so whatever starts FileKey says where it is.
            *.desktop | *.nemo_action | *.py)
                sed "s|^Exec=filekey |Exec=$to/bin/filekey |; s|^Dependencies=filekey;|Dependencies=$to/bin/filekey;|; s|\[\"filekey\"|[\"$to/bin/filekey\"|" \
                    "$here/$file" >"$to/$file"
                ;;
            share/filekey/installed.txt) ;;
            share/filekey/install.sh) cp "$here/install.sh" "$to/$file" ;;
            *) cp "$here/$file" "$to/$file" ;;
        esac
    done <"$list"
    # Dolphin takes its items from a home folder only where they may be run.
    chmod 755 "$to/bin/filekey" "$to/share/filekey/install.sh" "$to"/share/kio/servicemenus/filekey-*.desktop
fi

# Have the desktop look again.
if [ -d "$to/share/applications" ] && command -v update-desktop-database >/dev/null; then update-desktop-database -q "$to/share/applications" || true; fi
if [ -d "$to/share/mime" ] && command -v update-mime-database >/dev/null; then update-mime-database "$to/share/mime" || true; fi
if [ -e "$to/share/icons/hicolor/icon-theme.cache" ] && command -v gtk-update-icon-cache >/dev/null; then
    gtk-update-icon-cache -q -t -f "$to/share/icons/hicolor" || true
fi

if [ "$remove" ]; then
    settings="${XDG_CONFIG_HOME:-$HOME/.config}"
    login="$settings/autostart/app.filekey.FileKey.desktop"
    if grep -qsF "\"$to/bin/filekey\"" "$login"; then rm "$login"; fi
    rm -rf "$settings/filekey" "${XDG_STATE_HOME:-$HOME/.local/state}/filekey"
    echo "FileKey is removed."
else
    echo "FileKey is installed. Open it from your apps, or with $to/bin/filekey"
    echo "Its items are in your file manager's right-click menu once you've logged out and in again."
    echo "To remove it: $to/share/filekey/install.sh --remove"
fi
