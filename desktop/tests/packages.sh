#!/bin/bash
# Installs FileKey's packages on a fresh Linux system, sees FileKey open, and removes it again. It changes the system that it runs on,
# so give it one of its own:
#   docker run --rm -v "$PWD:/desktop:ro" fedora /desktop/tests/packages.sh /desktop/built/packages
set -euo pipefail
packages="$1" processor="$(uname -m)" home=/home/someone
fail() { echo "FAILED: $*" >&2 && exit 1; }

# How this system installs things, and what the test itself needs. Nothing comes along that a package only recommends.
if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    install() { apt-get install -yqq --no-install-recommends "$@" >/dev/null; }
    remove() { apt-get purge -yqq "$@" >/dev/null; }
    apt-get update -qq
    package=("$packages"/*_"$(dpkg --print-architecture)".deb) tools=(dbus xdotool xvfb)
elif command -v dnf >/dev/null; then
    install() { dnf install -yq --setopt=install_weak_deps=False "$@"; }
    # What it needs stays, for the .tar.gz below.
    remove() { dnf remove -yq --setopt=clean_requirements_on_remove=False "$@"; }
    package=("$packages"/*."$processor".rpm) tools=(dbus-daemon util-linux xdotool xorg-x11-server-Xvfb)
elif command -v zypper >/dev/null; then
    install() { zypper --quiet --non-interactive --no-gpg-checks install --no-recommends "$@"; }
    remove() { zypper --quiet --non-interactive remove "$@"; }
    package=("$packages"/*."$processor".rpm) tools=(dbus-1-daemon findutils gzip tar util-linux xdotool xorg-x11-server-Xvfb)
elif command -v pacman >/dev/null; then
    install() { pacman -Syu --noconfirm --noprogressbar "$@" >/dev/null; }
    # There's no package for this one, only the .tar.gz. That one's libraries are for the person to install.
    package=() tools=(dbus fontconfig libx11 libxcursor libxi libxkbcommon-x11 ttf-dejavu wayland xdotool xorg-server-xvfb)
else
    fail "This system has none of the package managers that this knows."
fi

# The libraries that FileKey opens by name once it runs. Nothing else would notice if one of them weren't there.
has_libraries() {
    ldd "$1" | grep "not found" && fail "$1 misses libraries."
    local library
    for library in libwayland-client.so.0 libX11.so.6 libX11-xcb.so.1 libXcursor.so.1 libXi.so.6 libxkbcommon.so.0 libxkbcommon-x11.so.0; do
        [ -z "$(LD_PRELOAD=$library /bin/true 2>&1)" ] || fail "$library isn't there."
    done
}

# Run something as a person at a desktop.
as_someone() {
    runuser -u someone -- env -i HOME=$home PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 DISPLAY=:9 "$@"
}

# FileKey opens its window, and quits when it's told to.
opens() {
    as_someone dbus-run-session -- bash -euc '
        "$1" &
        for _ in {1..100}; do
            if window="$(xdotool search --onlyvisible --name FileKey)"; then break; fi
            sleep 0.1
        done
        [ "$window" ] && xdotool getwindowname $window
        "$1" --quit
        wait $!
    ' - "$1" || fail "$1 didn't open its window, or didn't quit."
}

# What a crash leaves behind: a folder that was being decrypted, and FileKey's record of it, as core/src/files/ledger.rs writes that.
crash() {
    as_someone bash -euc '
        hex() { printf %s "$1" | od -An -v -tx1 | tr -d " \n"; }
        left="$HOME/.filekey-scratch-00000000-0000-4000-8000-000000000000" record="$HOME/.local/state/filekey/scratch"
        mkdir -p "$left/folder" "$record"
        echo "a secret" >"$left/folder/secret.txt"
        read -r kind source < <(df --output=fstype,source "$left" | tail -n 1)
        echo "1 folder $(stat -c %i "$left") $(hex "$kind $source") $(hex "$left")" >"$record/$(printf %032d 1)"
    '
}

# What FileKey keeps for a person stays with them when an administrator removes it.
forget() { rm -r $home/.config/filekey $home/.config/autostart/*FileKey* $home/.local/state/filekey; }

# What there is of these folders, or of the whole system: enough to see that nothing stays behind.
look() {
    local not=(-path /proc -o -path /sys -o -path /tmp -o -path "$packages" -o -name .cache -o -name mime -o -name '*.cache')
    find "$@" -xdev \( "${not[@]}" \) -prune -o -print | sort
}

if [ ${#package[@]} != 0 ]; then
    install "${package[@]}"
    has_libraries /usr/bin/filekey
fi
install "${tools[@]}"
useradd --create-home someone
as_someone mkdir -p $home/.config/autostart $home/.local/bin $home/.local/share $home/.local/state
Xvfb :9 -screen 0 1280x800x24 &>/dev/null &
if [ ${#package[@]} != 0 ]; then
    opens /usr/bin/filekey
    remove filekey
    forget
    stays="$(look / | grep -i filekey || true)"
    [ -z "$stays" ] || fail "This stays behind: $stays"
fi

# The .tar.gz: for one person who isn't an administrator, then for everyone. The second time is an update.
as_someone tar -xzf "$packages"/*-linux-"$processor".tar.gz -C $home
unpacked="$(echo $home/filekey-*)"
has_libraries "$unpacked/bin/filekey"
before="$(look $home /usr/local)"
as_someone "$unpacked/install.sh"
as_someone "$unpacked/install.sh"
opens $home/.local/bin/filekey
crash
# What Python keeps of FileKey's part of a file manager once that has loaded it.
as_someone mkdir $home/.local/share/nautilus-python/extensions/__pycache__
as_someone touch $home/.local/share/nautilus-python/extensions/__pycache__/filekey.cpython-312.pyc
as_someone $home/.local/share/filekey/install.sh --remove
"$unpacked/install.sh" /usr/local
opens /usr/local/bin/filekey
/usr/local/share/filekey/install.sh --remove
forget
stays="$(comm -3 <(echo "$before") <(look $home /usr/local))"
[ -z "$stays" ] || fail "This stays behind, or is gone: $stays"
echo "All of it works on $(. /etc/os-release && echo "$PRETTY_NAME")."
