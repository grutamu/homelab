#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Read-only verification suite for the production NixOS storage host (nas).
# Verifies OS/network identity, ZFS pools & features, sops-nix secrets, SMB/NFS
# configuration, Sanoid snapshot policy, rclone timers, NUT UPS,
# Tailscale, and Prometheus exporters without mutating production data.
#
# Usage: make test-nas

NAS_HOST="${NAS_HOST:-192.168.99.10}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"

SSH_NAS=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${NAS_HOST}")
SSH_DOCKER=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${DOCKER_HOST_IP}")

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

run_test() {
  local name="$1"
  shift
  if "$@"; then
    pass "$name"
  else
    fail "$name"
  fi
}

on_nas() {
  "${SSH_NAS[@]}" "set -euo pipefail"$'\n'"$1"
}

on_docker() {
  "${SSH_DOCKER[@]}" "set -euo pipefail"$'\n'"$1"
}

echo "=== nas verification (host ${NAS_HOST}) ==="

echo "=== 1. OS, Network & Systemd ==="
run_test "Hostname nas.calzone.zone, static IP ${NAS_HOST}, default route" on_nas "
  [[ \$(hostname) == nas ]]
  [[ \$(hostname -f) == nas.calzone.zone ]]
  addrs=\$(ip -4 -o addr show)
  grep -q ' ${NAS_HOST}/24 ' <<< \"\$addrs\"
  routes=\$(ip -4 route show default)
  grep -q 'via 192.168.99.1 ' <<< \"\$routes\"
"

run_test "Zero failed or bad-setting systemd units" on_nas '
  failed=$(systemctl list-units --state=failed --no-legend --no-pager)
  [[ -z "$failed" ]] || { echo "$failed" >&2; exit 1; }
  bad=$(systemctl list-units --all --no-legend --no-pager | grep -E "^[^[:space:]]+[[:space:]]+bad-setting[[:space:]]" || true)
  [[ -z "$bad" ]] || { echo "$bad" >&2; exit 1; }
  for legacy in snapraid-sync.timer snapraid-scrub.timer; do
    state=$(systemctl show -p LoadState --value "$legacy" 2>/dev/null || echo not-found)
    [[ "$state" == "not-found" ]] || { echo "unexpected legacy timer $legacy (LoadState=$state)" >&2; exit 1; }
  done
'

echo "=== 2. ZFS Version, Pool Health & Mountpoints ==="
run_test "OpenZFS version >= 2.3 and feature@fast_dedup enabled/active on both pools" on_nas '
  ver_line=$(zfs --version | head -n1)
  ver=$(grep -oE "[0-9]+\.[0-9]+" <<< "$ver_line" | head -n1)
  major=${ver%%.*}; minor=${ver#*.}
  (( major > 2 || (major == 2 && minor >= 3) ))
  for p in hdd-pool ssd-pool; do
    state=$(zpool get -H -o value feature@fast_dedup "$p")
    [[ "$state" == "enabled" || "$state" == "active" ]] || { echo "$p feature@fast_dedup=$state" >&2; exit 1; }
  done
'

run_test "hdd-pool and ssd-pool are ONLINE with /mnt/* mountpoints" on_nas '
  for p in hdd-pool ssd-pool; do
    health=$(zpool list -H -o health "$p")
    [[ "$health" == "ONLINE" ]] || { echo "$p health=$health" >&2; exit 1; }
    mp=$(zfs get -H -o value mountpoint "$p")
    [[ "$mp" == "/mnt/$p" ]] || { echo "$p mountpoint=$mp" >&2; exit 1; }
  done
'

run_test "SnapRAID + mergerfs media pool mounted cleanly with sentinels and /etc/snapraid.conf" on_nas '
  for d in parity1 data1 data2 data3; do
    mountpoint -q "/mnt/media-disks/$d" || { echo "unmounted: /mnt/media-disks/$d" >&2; exit 1; }
    cat "/mnt/media-disks/$d/.mergerfs.branch" >/dev/null || { echo "unreadable sentinel on /mnt/media-disks/$d" >&2; exit 1; }
  done
  fstype=$(findmnt -n -o FSTYPE /mnt/hdd-pool/media)
  [[ "$fstype" == "fuse.mergerfs" ]] || { echo "unexpected fstype for /mnt/hdd-pool/media: $fstype" >&2; exit 1; }
  [[ -s /etc/snapraid.conf ]] || { echo "missing /etc/snapraid.conf" >&2; exit 1; }
'

echo "=== 3. sops-nix Secrets & Rendered Templates ==="
run_test "sops-nix decrypted all secrets and rendered 0400 rclone.conf" on_nas '
  for s in discord_webhook_url smb_passdb_hashes nut_observer_password chame_s3_access_key chame_s3_secret_key b2_account b2_key b2_bucket; do
    [[ -s "/run/secrets/$s" ]] || { echo "missing secret: $s" >&2; exit 1; }
  done
  rconf="/run/secrets/rendered/rclone.conf"
  [[ -s "$rconf" ]]
  [[ "$(stat -c %a "$rconf")" == "400" ]]
'

echo "=== 4. Core Services, Timers & Snapshot Policy ==="
run_test "Core services active (smbd, wsdd, avahi, nfs, zed, smartd, tailscale, syslog, upsmon, guest-agent, exporters)" on_nas '
  for svc in \
    samba-smbd.service \
    samba-sync-passwords.service \
    samba-wsdd.service \
    avahi-daemon.service \
    nfs-server.service \
    zfs-zed.service \
    smartd.service \
    tailscaled.service \
    syslog.service \
    upsmon.service \
    qemu-guest-agent.service \
    prometheus-node-exporter.service \
    prometheus-zfs-exporter.service \
    prometheus-smartctl-exporter.service
  do
    systemctl is-active --quiet "$svc" || { echo "inactive: $svc" >&2; exit 1; }
  done
'

run_test "Timers active (sanoid, zfs-scrub, zfs-trim, snapraid, storage-metrics, 4x rclone)" on_nas '
  for t in \
    sanoid.timer \
    zfs-scrub.timer \
    zpool-trim.timer \
    homelab-snapraid-sync.timer \
    homelab-snapraid-scrub.timer \
    homelab-storage-metrics.timer \
    rclone-sync-ssd-chame.timer \
    rclone-sync-hdd-chame.timer \
    rclone-sync-ssd-b2.timer \
    rclone-sync-hdd-b2.timer
  do
    systemctl is-active --quiet "$t" || { echo "inactive timer: $t" >&2; exit 1; }
  done
'

run_test "Sanoid snapshots present on protected datasets, capped on proxmox/veeam, absent on frigate, and hdd-pool/media ZFS dataset removed" on_nas '
  snaps=$(zfs list -H -t snapshot -o name)
  for inc in ssd-pool/nas-data ssd-pool/photos ssd-pool/apps/paperless hdd-pool/backups/docker01 hdd-pool/backups/homeassistant hdd-pool/backups/proxmox hdd-pool/backups/veeam; do
    grep -q "^${inc}@autosnap_" <<< "$snaps" || { echo "missing snapshot on $inc" >&2; exit 1; }
  done
  for short in hdd-pool/backups/proxmox hdd-pool/backups/veeam; do
    count=$(grep -c "^${short}@autosnap_.*_daily$" <<< "$snaps" || true)
    (( count <= 4 )) || { echo "too many daily snapshots on $short ($count > 4; expected <= 3 steady-state)" >&2; exit 1; }
  done
  if grep -q "^ssd-pool/frigate@autosnap_" <<< "$snaps"; then
    echo "unexpected snapshot on excluded dataset ssd-pool/frigate" >&2
    exit 1
  fi
  if zfs list -H hdd-pool/media >/dev/null 2>&1; then
    echo "stale ZFS dataset hdd-pool/media still exists (could overlay mergerfs)" >&2
    exit 1
  fi
'

echo "=== 5. SMB & NFS Exports ==="
run_test "testparm validates smb.conf cleanly and anonymous access is rejected" on_nas '
  testparm -s >/dev/null 2>&1
  for share in nas-data consume veeam; do
    if smbclient "//127.0.0.1/$share" -N -c "ls" >/dev/null 2>&1; then
      echo "anonymous unexpectedly accessed $share" >&2
      exit 1
    fi
  done
'

run_test "All 10 NFS exports present with zero wildcard (*) entries" on_nas '
  # -s prints one line per export; -v wraps long paths onto a second line.
  out=$(exportfs -s)
  for p in \
    /mnt/hdd-pool/media \
    /mnt/hdd-pool/backups/proxmox \
    /mnt/hdd-pool/backups/docker01 \
    /mnt/hdd-pool/apps/minio \
    /mnt/hdd-pool/backups/homeassistant \
    /mnt/ssd-pool/frigate \
    /mnt/ssd-pool/apps/paperless \
    /mnt/ssd-pool/apps/paperless/consume \
    /mnt/ssd-pool/apps/syncthing \
    /mnt/ssd-pool/photos
  do
    grep -qE "^${p}([[:space:]]|$)" <<< "$out" || { echo "missing export: $p" >&2; exit 1; }
  done
  if grep -qE "[[:space:]]\*\(" <<< "$out"; then
    echo "found wildcard NFS export" >&2
    exit 1
  fi
  media_line=$(grep -E "^/mnt/hdd-pool/media[[:space:]]" <<< "$out")
  grep -q "fsid=100" <<< "$media_line" || { echo "missing fsid=100 on /mnt/hdd-pool/media export: $media_line" >&2; exit 1; }
  grep -qE "(,|\()(mp|mountpoint)(,|\))" <<< "$media_line" || { echo "missing mp option on /mnt/hdd-pool/media export: $media_line" >&2; exit 1; }
'

echo "=== 6. Tailscale, NUT UPS, Alerts & Prometheus Exporters ==="
run_test "Tailscale connected" on_nas '
  [[ "$(tailscale status --json | jq -r .BackendState)" == "Running" ]]
'

run_test "NUT client reads live status from rack-ups and homelab-notify is present" on_nas '
  ups_status=$(upsc rack-ups@192.168.99.204:3493 ups.status)
  grep -qE "OL|OB" <<< "$ups_status"
  command -v homelab-notify >/dev/null
'

run_test "Storage metrics collector publishes pool membership, media disk and mergerfs metrics" on_nas '
  systemctl start homelab-storage-metrics.service
  m=$(curl -sf -m 10 http://127.0.0.1:9100/metrics)
  for pool in hdd-pool ssd-pool media; do
    grep -q "^homelab_disk_pool_info{.*pool=\"$pool\"" <<< "$m" || { echo "no homelab_disk_pool_info for $pool" >&2; exit 1; }
  done
  grep -q "^mergerfs_mounted{.*} 1$" <<< "$m" || { echo "mergerfs_mounted is not 1" >&2; exit 1; }
  if grep -q "^homelab_media_disk_readable{.*} 0$" <<< "$m"; then echo "a media disk is unreadable" >&2; exit 1; fi
  if grep -q "^node_textfile_scrape_error 1$" <<< "$m"; then echo "node_exporter failed to parse a textfile" >&2; exit 1; fi
'

# From docker-01, where Prometheus runs: the exporters only accept VLAN 99.
run_test "docker-01 can scrape the node (9100), ZFS (9134), and smartctl (9633) exporters" on_docker "
  m9100=\$(curl -sf -m 10 http://${NAS_HOST}:9100/metrics)
  grep -q '^node_uname_info' <<< \"\$m9100\"
  m9134=\$(curl -sf -m 10 http://${NAS_HOST}:9134/metrics)
  grep -q 'zfs_pool_health' <<< \"\$m9134\"
  m9633=\$(curl -sf -m 20 http://${NAS_HOST}:9633/metrics)
  grep -q '^smartctl_device' <<< \"\$m9633\"
"

echo ""
echo "========================================"
echo "Verification complete: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
echo "========================================"
(( FAIL_COUNT == 0 ))
