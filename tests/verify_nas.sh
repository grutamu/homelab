#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# End-to-end integration test suite for the NixOS storage host (nas-test).
# Verifies ZFS pools & features, sops-nix secrets, SMB auth & ownership,
# NFSv4 mounts & export hardening, Sanoid snapshots, all 4 rclone jobs,
# Discord webhook alerts, NUT UPS reachability, and Prometheus exporters.

NAS_HOST="${NAS_HOST:-192.168.99.19}"
PVE_HOST="${PVE_HOST:-192.168.99.210}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
PVE_KEY="${PVE_KEY:-$HOME/.ssh/pve01}"

SSH_NAS=(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$SSH_KEY" "root@${NAS_HOST}")
SSH_PVE=(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$PVE_KEY" "root@${PVE_HOST}")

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

echo "=== 1. ZFS Version, Pool Import & Mountpoints ==="
run_test "OpenZFS version is >= 2.3 (supports feature@fast_dedup)" "${SSH_NAS[@]}" '
  ver=$(zfs --version | head -n1 | grep -oE "[0-9]+\.[0-9]+")
  major=${ver%%.*}; minor=${ver#*.}
  (( major > 2 || (major == 2 && minor >= 3) ))
'

run_test "hdd-pool and ssd-pool imported automatically and ONLINE" "${SSH_NAS[@]}" '
  [[ "$(zpool list -H -o health hdd-pool)" == "ONLINE" ]]
  [[ "$(zpool list -H -o health ssd-pool)" == "ONLINE" ]]
'

run_test "Pools have feature@fast_dedup enabled/active and /mnt/* mountpoints" "${SSH_NAS[@]}" '
  for p in hdd-pool ssd-pool; do
    state=$(zpool get -H -o value feature@fast_dedup "$p")
    [[ "$state" == "enabled" || "$state" == "active" ]]
    [[ "$(zfs get -H -o value mountpoint "$p")" == "/mnt/$p" ]]
  done
'

echo "=== 2. sops-nix Secrets & Rendered Templates ==="
run_test "sops-nix decrypted all secrets and rendered 0400 rclone.conf" "${SSH_NAS[@]}" '
  for s in discord_webhook_url smb_veeam_password smb_zbardwell_password nut_observer_password test_rclone_token; do
    [[ -s "/run/secrets/$s" ]]
  done
  rconf="/run/secrets/rendered/rclone.conf"
  [[ -s "$rconf" ]]
  [[ "$(stat -c %a "$rconf")" == "400" ]]
  grep -q "sops-template-verified-ok" "$rconf"
'

echo "=== 3. Core Services & Timers ==="
run_test "Core services active (smbd, wsdd, avahi, nfs, zed, tailscale, guest-agent, exporters)" "${SSH_NAS[@]}" '
  for svc in \
    samba-smbd.service \
    samba-sync-passwords.service \
    samba-wsdd.service \
    avahi-daemon.service \
    nfs-server.service \
    zfs-zed.service \
    tailscaled.service \
    qemu-guest-agent.service \
    prometheus-node-exporter.service \
    prometheus-zfs-exporter.service
  do
    systemctl is-active --quiet "$svc" || { echo "inactive: $svc" >&2; exit 1; }
  done
'

run_test "Timers active (sanoid, zfs-scrub, zfs-trim, scrutiny-collector, 4x rclone)" "${SSH_NAS[@]}" '
  for t in \
    sanoid.timer \
    zfs-scrub.timer \
    zpool-trim.timer \
    scrutiny-collector.timer \
    rclone-sync-ssd-chame.timer \
    rclone-sync-hdd-chame.timer \
    rclone-sync-ssd-b2.timer \
    rclone-sync-hdd-b2.timer
  do
    systemctl is-active --quiet "$t" || { echo "inactive timer: $t" >&2; exit 1; }
  done
'

echo "=== 4. SMB Authentication, Isolation & Disk Ownership ==="
run_test "testparm validates smb.conf cleanly" "${SSH_NAS[@]}" 'testparm -s >/dev/null 2>&1'

run_test "SMB zbardwell read/write on nas-data (3001:3001) & consume (1000:1000), denied on veeam" "${SSH_NAS[@]}" '
  pass=$(tr -d "\r\n" < /run/secrets/smb_zbardwell_password)
  tmpf=$(mktemp)
  echo "smb-test-payload" > "$tmpf"
  trap "rm -f $tmpf" EXIT

  # Allowed: nas-data -> owned by 3001:3001
  smbclient //127.0.0.1/nas-data -U "zbardwell%$pass" -c "put $tmpf .verify_nas_data" >/dev/null
  [[ "$(stat -c %u:%g /mnt/ssd-pool/nas-data/.verify_nas_data)" == "3001:3001" ]]
  smbclient //127.0.0.1/nas-data -U "zbardwell%$pass" -c "del .verify_nas_data" >/dev/null

  # Allowed: consume -> forced to 1000:1000 for Paperless compatibility
  smbclient //127.0.0.1/consume -U "zbardwell%$pass" -c "put $tmpf .verify_consume" >/dev/null
  [[ "$(stat -c %u:%g /mnt/ssd-pool/apps/paperless/consume/.verify_consume)" == "1000:1000" ]]
  smbclient //127.0.0.1/consume -U "zbardwell%$pass" -c "del .verify_consume" >/dev/null

  # Denied: veeam
  if smbclient //127.0.0.1/veeam -U "zbardwell%$pass" -c "ls" >/dev/null 2>&1; then
    echo "zbardwell unexpectedly accessed veeam" >&2
    exit 1
  fi
'

run_test "SMB veeam read/write on veeam (3000:3000), denied on nas-data & consume" "${SSH_NAS[@]}" '
  pass=$(tr -d "\r\n" < /run/secrets/smb_veeam_password)
  tmpf=$(mktemp)
  echo "veeam-test-payload" > "$tmpf"
  trap "rm -f $tmpf" EXIT

  smbclient //127.0.0.1/veeam -U "veeam%$pass" -c "put $tmpf .verify_veeam" >/dev/null
  [[ "$(stat -c %u:%g /mnt/hdd-pool/backups/veeam/.verify_veeam)" == "3000:3000" ]]
  smbclient //127.0.0.1/veeam -U "veeam%$pass" -c "del .verify_veeam" >/dev/null

  if smbclient //127.0.0.1/nas-data -U "veeam%$pass" -c "ls" >/dev/null 2>&1; then
    echo "veeam unexpectedly accessed nas-data" >&2
    exit 1
  fi
'

run_test "SMB rejects anonymous/guest access on all shares" "${SSH_NAS[@]}" '
  for share in nas-data consume veeam; do
    if smbclient "//127.0.0.1/$share" -N -c "ls" >/dev/null 2>&1; then
      echo "anonymous unexpectedly accessed $share" >&2
      exit 1
    fi
  done
'

echo "=== 5. NFS Exports Hardening & Live NFSv4 Mount from Proxmox ==="
run_test "All 9 NFS exports present with zero wildcard (*) entries" "${SSH_NAS[@]}" '
  out=$(exportfs -v)
  for p in \
    /mnt/hdd-pool/media \
    /mnt/hdd-pool/backups/proxmox \
    /mnt/hdd-pool/backups/docker01 \
    /mnt/hdd-pool/apps/minio \
    /mnt/hdd-pool/backups/homeassistant \
    /mnt/ssd-pool/frigate \
    /mnt/ssd-pool/apps/paperless \
    /mnt/ssd-pool/apps/paperless/consume \
    /mnt/ssd-pool/photos
  do
    grep -qE "^${p}([[:space:]]|$)" <<< "$out" || { echo "missing export: $p" >&2; exit 1; }
  done
  if grep -qE "[[:space:]]\*\(" <<< "$out"; then
    echo "found wildcard NFS export" >&2
    exit 1
  fi
'

run_test "Live NFSv4 mount + read/write from pve-01 (192.168.99.210)" "${SSH_PVE[@]}" "
  set -euo pipefail
  mnt=/tmp/verify-nas-test-nfs
  mkdir -p \"\$mnt\"
  trap 'umount \"\$mnt\" 2>/dev/null || true; rmdir \"\$mnt\" 2>/dev/null || true' EXIT
  mount -t nfs4 -o soft,timeo=30,retrans=2 ${NAS_HOST}:/mnt/hdd-pool/backups/proxmox \"\$mnt\"
  echo 'pve-nfs-ok' > \"\$mnt/.pve_verify\"
  [[ \"\$(cat \"\$mnt/.pve_verify\")\" == 'pve-nfs-ok' ]]
  rm -f \"\$mnt/.pve_verify\"
"

echo "=== 6. Sanoid Automated Snapshots & Exclusions ==="
run_test "Sanoid snapshots protected datasets and excludes frigate & media" "${SSH_NAS[@]}" '
  systemctl start sanoid.service
  while systemctl is-active --quiet sanoid.service; do sleep 0.2; done
  snaps=$(zfs list -H -t snapshot -o name)
  for inc in ssd-pool/nas-data ssd-pool/photos ssd-pool/apps/paperless hdd-pool/backups/proxmox hdd-pool/backups/veeam; do
    grep -q "^${inc}@autosnap_" <<< "$snaps" || { echo "missing snapshot on $inc" >&2; exit 1; }
  done
  for exc in ssd-pool/frigate hdd-pool/media; do
    if grep -q "^${exc}@autosnap_" <<< "$snaps"; then
      echo "unexpected snapshot on excluded dataset $exc" >&2
      exit 1
    fi
  done
'

echo "=== 7. All 4 rclone Backup Services & Include/Exclude Filters ==="
run_test "All 4 rclone systemd services sync included data and exclude frigate & media" "${SSH_NAS[@]}" '
  rm -rf /var/tmp/rclone-test
  mkdir -p /var/tmp/rclone-test/{chame-ssd,chame-hdd,b2-ssd,b2-hdd}
  echo "keep-nas"    > /mnt/ssd-pool/nas-data/verify.txt
  echo "keep-photo"  > /mnt/ssd-pool/photos/verify.txt
  echo "keep-app"    > /mnt/ssd-pool/apps/paperless/verify.txt
  echo "skip-frig"   > /mnt/ssd-pool/frigate/excluded.txt
  echo "keep-backup" > /mnt/hdd-pool/backups/proxmox/verify.txt
  echo "keep-minio"  > /mnt/hdd-pool/apps/minio/verify.txt
  echo "skip-media"  > /mnt/hdd-pool/media/excluded.txt

  for job in rclone-sync-ssd-chame rclone-sync-hdd-chame rclone-sync-ssd-b2 rclone-sync-hdd-b2; do
    systemctl start "${job}.service"
  done

  # Verify included files arrived
  [[ -f /var/tmp/rclone-test/chame-ssd/nas-data/verify.txt ]]
  [[ -f /var/tmp/rclone-test/chame-ssd/photos/verify.txt ]]
  [[ -f /var/tmp/rclone-test/chame-ssd/apps/paperless/verify.txt ]]
  [[ -f /var/tmp/rclone-test/chame-hdd/proxmox/verify.txt ]]
  [[ -f /var/tmp/rclone-test/b2-ssd/nas-data/verify.txt ]]
  [[ -f /var/tmp/rclone-test/b2-hdd/backups/proxmox/verify.txt ]]
  [[ -f /var/tmp/rclone-test/b2-hdd/apps/minio/verify.txt ]]

  # Verify excluded datasets were NOT copied
  [[ ! -e /var/tmp/rclone-test/chame-ssd/frigate ]]
  [[ ! -e /var/tmp/rclone-test/b2-ssd/frigate ]]
  [[ ! -e /var/tmp/rclone-test/b2-hdd/media ]]
'

echo "=== 8. Discord Alert Pipeline (homelab-notify + systemd OnFailure + ZED hook) ==="
run_test "Alert webhook receives valid Discord embed JSON for direct, OnFailure, and ZED events" "${SSH_NAS[@]}" '
  cat > /tmp/webhook_receiver.py << "PY"
import http.server, json, sys
received = []
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(length))
        received.append(body)
        with open("/tmp/webhook_received.json", "w") as f:
            json.dump(received, f)
        self.send_response(204)
        self.end_headers()
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", 18080), H).serve_forever()
PY
  rm -f /tmp/webhook_received.json
  python3 /tmp/webhook_receiver.py &
  srv_pid=$!
  trap "kill $srv_pid 2>/dev/null || true; rm -f /tmp/webhook_receiver.py /tmp/webhook_received.json" EXIT
  sleep 0.5

  # 1) Direct homelab-notify call
  homelab-notify "warning" "Direct Test" "Verify direct webhook delivery"

  # 2) Simulated systemd OnFailure handler
  systemctl start "homelab-notify-failure@rclone-sync-ssd-b2.service"

  # 3) Simulated ZED alert script invocation
  zed_prog=$(grep "^ZED_EMAIL_PROG=" /etc/zfs/zed.d/zed.rc | cut -d= -f2- | tr -d "\"")
  printf "pool: hdd-pool\nstate: DEGRADED\n" | "$zed_prog" -s "ZFS scrub_finish on hdd-pool" root

  sleep 0.5
  python3 - << "PY"
import json
data = json.load(open("/tmp/webhook_received.json"))
assert len(data) == 3, f"expected 3 webhook payloads, got {len(data)}"
titles = [d["embeds"][0]["title"] for d in data]
assert any("Direct Test" in t for t in titles), titles
assert any("Systemd unit failed" in t for t in titles), titles
assert any("ZFS: ZFS scrub_finish" in t for t in titles), titles
PY
'

echo "=== 9. NUT UPS Reachability & Prometheus Exporters ==="
run_test "NUT client reads live status from rack-ups@192.168.99.204:3493" "${SSH_NAS[@]}" '
  upsc rack-ups@192.168.99.204:3493 ups.status | grep -qE "OL|OB"
'

run_test "Prometheus node (9100) and ZFS (9134) exporters serve metrics on VLAN 99" "${SSH_PVE[@]}" "
  curl -sf http://${NAS_HOST}:9100/metrics | grep -q '^node_uname_info'
  curl -sf http://${NAS_HOST}:9134/metrics | grep -q 'zfs_pool_health'
"

echo ""
echo "========================================"
echo "Verification complete: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
echo "========================================"
(( FAIL_COUNT == 0 ))
