#!/bin/bash
# Runs the core's tests on the disks Linux reaches through its own drivers: FAT, exFAT, NTFS, a Windows share and an NFS
# server. It makes each of them on this machine, so it's for a throwaway one (it runs on GitHub's), with sudo.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
me=$(id -u):$(id -g)
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -yqq dosfstools exfatprogs ntfs-3g samba cifs-utils nfs-kernel-server >/dev/null
# Some versions of Ubuntu keep a few of the drivers apart.
sudo apt-get install -yqq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 || true

owned="uid=${me%:*},gid=${me#*:}"
declare -A connect
image() { # name, command that makes the disk
  truncate -s 800M "$work/$1.img"
  $2 "$work/$1.img" >/dev/null
  mkdir "$work/$1"
  connect[$1]="sudo mount -t $1 -o loop,$owned $work/$1.img $work/$1"
  ${connect[$1]}
}
image vfat "mkfs.vfat -F 32"
image exfat "mkfs.exfat"
image ntfs3 "mkfs.ntfs -Q -F"

mkdir "$work/shared" "$work/cifs" "$work/cifs-unix" "$work/nfs"
sudo tee /etc/samba/smb.conf >/dev/null <<CONF
[global]
  server role = standalone server
  map to guest = never
[share]
  path = $work/shared
  read only = no
CONF
printf 'filekey\nfilekey\n' | sudo smbpasswd -s -a "$(id -un)" >/dev/null
sudo systemctl restart smbd
login="username=$(id -un),password=filekey,$owned"
sudo mount -t cifs //127.0.0.1/share "$work/cifs" -o "$login,vers=3.1.1"
echo "$work/shared 127.0.0.1(rw,no_subtree_check)" | sudo tee /etc/exports >/dev/null
sudo systemctl restart nfs-server
sudo mount -t nfs 127.0.0.1:"$work/shared" "$work/nfs"

failed=()
try() { # what it's about, the test if it isn't all of them
  cargo test -p filekey-core --lib --locked "${@:2}" || failed+=("$1")
}
for name in vfat exfat ntfs3 cifs nfs; do
  echo "::group::$name"
  mount | grep " $work/$name "
  mkdir -p "$work/$name/tests"
  export FILEKEY_TEST_DIR="$work/$name/tests"
  try "$name"
  if [ "${connect[$name]:-}" ]; then
    # Pulled out after a crash, and connected again. Linux takes a moment to list a disk by its own number, which FileKey goes by.
    export FILEKEY_TEST_RECONNECT="sudo umount $work/$name && ${connect[$name]} && sudo udevadm settle"
    try "$name once it's connected again" a_leftover_goes_once_its_disk_is_connected_again -- --ignored
  fi
  echo "left behind: $(ls -A "$work/$name/tests")"
  echo "::endgroup::"
done
unset FILEKEY_TEST_DIR
FILEKEY_TEST_MOUNTS="$work" try "all of them in one folder" a_disk_in_a_folder_is_asked_itself
[ ${#failed[@]} = 0 ] || { printf '::error::failed on %s\n' "${failed[@]}"; exit 1; }
