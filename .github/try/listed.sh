#!/bin/bash
# How soon /dev/disk/by-uuid knows a disk that was connected again.
set -euo pipefail
sudo apt-get install -yqq dosfstools exfatprogs ntfs-3g >/dev/null
sudo apt-get install -yqq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 || true
cd "$(mktemp -d)"
say() { # when, disk
  local device uuid
  device=$(findmnt -no SOURCE "$2")
  uuid=$(find -L /dev/disk/by-uuid -samefile "$device" -printf '%f ' 2>/dev/null || true)
  echo "$1: $device  by-uuid: ${uuid:-(nothing)}"
}
for kind in vfat exfat ntfs3; do
  echo "--- $kind"
  truncate -s 200M $kind.img; mkdir $kind
  case $kind in vfat) mkfs.vfat -F 32 $kind.img ;; exfat) mkfs.exfat $kind.img ;; ntfs3) mkfs.ntfs -Q -F $kind.img ;; esac >/dev/null 2>&1
  sudo mount -t $kind -o loop $kind.img $kind
  say "mounted" $kind
  sleep 2
  say "later" $kind
  for _ in 1 2 3 4 5; do
    sudo umount $kind; sudo mount -t $kind -o loop $kind.img $kind
    say "again" $kind
    sudo udevadm settle
    say "settled" $kind
  done
done
