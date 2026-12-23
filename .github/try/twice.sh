#!/bin/bash
# A file with two names on a Windows share.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
sudo apt-get update -qq
sudo apt-get install -yqq samba cifs-utils >/dev/null
sudo apt-get install -yqq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 || true
work=$(mktemp -d); mkdir "$work/shared" "$work/cifs"
printf '[global]\n  server role = standalone server\n  map to guest = never\n[share]\n  path = %s/shared\n  read only = no\n' "$work" | sudo tee /etc/samba/smb.conf >/dev/null
printf 'filekey\nfilekey\n' | sudo smbpasswd -s -a "$(id -un)" >/dev/null
sudo systemctl restart smbd
sudo mount -t cifs //127.0.0.1/share "$work/cifs" -o "username=$(id -un),password=filekey,uid=$(id -u),gid=$(id -g),vers=3.1.1"
uname -r; smbd --version
python3 "$here/share.py" "$work/cifs"
sudo dmesg | tail -5
