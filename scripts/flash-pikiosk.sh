#!/usr/bin/env bash
# Write the pikiosk image to an SD card and add what the image must not
# contain: the SSH host key (sops-nix decrypts the wifi password with it) and
# state saved from an earlier install. See docs/runbooks/pikiosk-nixos.md.
#
# Usage: sudo scripts/flash-pikiosk.sh <image> <target> <restore dir>
#   <target>       an SD card such as /dev/sdb, or an image file to test with
#   <restore dir>  tree copied over /, containing etc/ssh/ssh_host_ed25519_key
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
}

[[ $# -eq 3 ]] || die "usage: $0 <image> <target> <restore dir>"
image=$1 target=$2 restore=$3
[[ $EUID -eq 0 ]] || die "run as root"
[[ -s $image ]] || die "no image at $image"
[[ -s $restore/etc/ssh/ssh_host_ed25519_key ]] || die "$restore has no etc/ssh/ssh_host_ed25519_key"

loop=
mnt=$(mktemp -d)
cleanup() {
  if mountpoint -q "$mnt"; then umount "$mnt"; fi
  rmdir "$mnt"
  if [[ -n $loop ]]; then losetup -d "$loop"; fi
}
trap cleanup EXIT

if [[ -b $target ]]; then
  # Refuse anything that could be a system disk.
  [[ $(lsblk -dno TYPE "$target") == disk ]] || die "$target is not a whole disk"
  [[ $(lsblk -dno RM "$target" | tr -d ' ') == 1 ]] || die "$target is not removable"
  size=$(blockdev --getsize64 "$target")
  ((size > 4 * 1000 ** 3 && size < 140 * 1000 ** 3)) || die "$target is not SD card sized"
  [[ -z $(lsblk -no MOUNTPOINTS "$target" | tr -d '[:space:]') ]] || die "$target is mounted"
  lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL "$target"
  dev=$target
else
  cp --sparse=always "$image" "$target"
  chmod u+w "$target"
  truncate -s 16G "$target"
  loop=$(losetup -fP --show "$target")
  dev=$loop
fi

if [[ -b $target ]]; then
  echo "writing $image"
  dd if="$image" of="$dev" bs=4M conv=fsync oflag=direct status=none
  echo "reading it back"
  blockdev --flushbufs "$dev"
  cmp -n "$(stat -Lc %s "$image")" "$image" "$dev" || die "the card does not match the image"
  partprobe "$dev" 2>/dev/null || blockdev --rereadpt "$dev"
fi
udevadm settle

root=$(lsblk -lnpo NAME,TYPE "$dev" | awk '$2 == "part" { print $1 }' | sed -n 2p)
[[ $(blkid -p -s LABEL -o value "$root") == NIXOS_SD ]] || die "$root is not the NixOS partition"
mount "$root" "$mnt"
cp -a --no-target-directory "$restore" "$mnt"
chown -R 0:0 "$mnt/etc/ssh"
chmod 600 "$mnt/etc/ssh/ssh_host_ed25519_key"
# The Pi has no clock; systemd starts from this file's age until NTP answers.
install -d "$mnt/var/lib/systemd/timesync"
touch "$mnt/var/lib/systemd/timesync/clock"
umount "$mnt"
e2fsck -fp "$root" || [[ $? -eq 1 ]]
sync
echo "done: $target is ready"
