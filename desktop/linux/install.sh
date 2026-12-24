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

# The one that's there goes first, so that nothing of it stays behind. As it quits, it also removes what a crash may have left.
if [ -e "$list" ]; then
    "$to/bin/filekey" --quit >/dev/null 2>&1 || true
    installed="$(LC_ALL=C sort -r "$list")" # so a folder comes after what's in it, and this list is among it all
    echo "$installed" | while read -r what; do
        case "$what" in
            */) rmdir "$to/$what" 2>/dev/null || true ;; # unless something else is in it by now
            *.py) # and the copy that Python keeps of it
                rm -f "$to/$what" "$to/${what%/*}/__pycache__/filekey."*.pyc
                rmdir "$to/${what%/*}/__pycache__" 2>/dev/null || true
                ;;
            *) rm -f "$to/$what" ;;
        esac
    done
fi

if [ -z "$remove" ]; then
    files="$(cd "$here" && find bin share -type f) share/filekey/install.sh"
    # Only the folders that aren't there yet go with FileKey.
    folders="$(cd "$here" && find bin share -type d | while read -r folder; do [ -d "$to/$folder" ] || echo "$folder/"; done) share/filekey/"
    mkdir -p "$to/share/filekey"
    printf '%s\n' $files $folders share/filekey/installed.txt >"$list"
    for file in $files; do
        mkdir -p "$to/$(dirname "$file")"
        case "$file" in
            # Desktops don't always look for programs in this folder, so whatever starts FileKey says where it is.
            *.desktop | *.nemo_action | *.py)
                sed "s|^Exec=filekey |Exec=$to/bin/filekey |; s|^Dependencies=filekey;|Dependencies=$to/bin/filekey;|; s|\[\"filekey\"|[\"$to/bin/filekey\"|" \
                    "$here/$file" >"$to/$file"
                ;;
            share/filekey/install.sh) cp "$here/install.sh" "$to/$file" ;;
            *) cp "$here/$file" "$to/$file" ;;
        esac
    done
    # Dolphin takes its items from a home folder only where they may be run.
    chmod 755 "$to/bin/filekey" "$to/share/filekey/install.sh" "$to"/share/kio/servicemenus/filekey-*.desktop
fi

# Have the desktop look again.
if [ -d "$to/share/applications" ] && command -v update-desktop-database >/dev/null; then update-desktop-database -q "$to/share/applications" || true; fi
if [ -d "$to/share/mime" ] && command -v update-mime-database >/dev/null; then
    mkdir -p "$to/share/mime/packages" # which it doesn't go without
    update-mime-database "$to/share/mime" || true
fi
if [ -e "$to/share/icons/hicolor/icon-theme.cache" ] && command -v gtk-update-icon-cache >/dev/null; then
    gtk-update-icon-cache -q -t -f "$to/share/icons/hicolor" || true
fi

if [ "$remove" ]; then
    settings="${XDG_CONFIG_HOME:-$HOME/.config}"
    login="$settings/autostart/app.filekey.FileKey.desktop"
    if grep -qsF "\"$to/bin/filekey\"" "$login"; then rm "$login"; fi
    rm -rf "$settings/filekey"
    # Its record of what it was writing has something in it only when that's on a disk that isn't connected now. FileKey removes it from
    # there once it's installed again.
    record="${XDG_STATE_HOME:-$HOME/.local/state}/filekey"
    rmdir "$record/scratch" "$record" 2>/dev/null || true
    echo "FileKey is removed."
else
    echo "FileKey is installed. Open it from your apps, or with $to/bin/filekey"
    echo "Its items are in your file manager's right-click menu once you've logged out and in again."
    echo "To remove it: $to/share/filekey/install.sh --remove"
fi
