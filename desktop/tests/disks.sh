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
image() { # name, command that makes the disk, options
  local name=$1 make=$2 options=$3
  truncate -s 800M "$work/$name.img"
  $make "$work/$name.img" >/dev/null
  mkdir "$work/$name"
  sudo mount -t "$name" -o "loop,$options" "$work/$name.img" "$work/$name"
}
image vfat "mkfs.vfat -F 32" "$owned"
image exfat "mkfs.exfat" "$owned"
image ntfs3 "mkfs.ntfs -Q -F" "$owned"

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
for name in vfat exfat ntfs3 cifs nfs; do
  echo "::group::$name"
  mount | grep " $work/$name "
  mkdir -p "$work/$name/tests"
  FILEKEY_TEST_DIR="$work/$name/tests" cargo test -p filekey-core --lib --locked || failed+=("$name")
  echo "left behind: $(ls -A "$work/$name/tests")"
  echo "::endgroup::"
done
[ ${#failed[@]} = 0 ] || { echo "::error::failed on ${failed[*]}"; exit 1; }
