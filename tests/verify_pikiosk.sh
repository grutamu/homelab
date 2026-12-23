#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Read-only verification suite for the Raspberry Pi photo kiosk (pikiosk).
#
# Usage: make test-pikiosk

PIKIOSK_IP="${PIKIOSK_IP:-100.86.212.93}"
SSH_P=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "root@${PIKIOSK_IP}")

PASS_COUNT=0
FAIL_COUNT=0

check() { # name, remote script
  if "${SSH_P[@]}" bash -s <<<"set -euo pipefail
$2"; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '  [PASS] %s\n' "$1"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '  [FAIL] %s\n' "$1" >&2
  fi
}

echo "Verifying pikiosk (IP=$PIKIOSK_IP)"
echo "=== 1. System ==="
check "NixOS on the Pi, vendor kernel, memory limits enabled" '
  [[ $(hostname) == pikiosk ]]
  grep -q "^ID=nixos" /etc/os-release
  grep -q "Zero 2 W" /proc/device-tree/model
  grep -qw memory /sys/fs/cgroup/cgroup.controllers'
check "Zero failed systemd units" '
  # Login session scopes fail harmlessly when an SSH command ends too quickly.
  failed=$(systemctl list-units --state=failed --no-legend --no-pager | grep -v "session-.*\.scope" || true)
  [[ -z $failed ]] || { echo "$failed" >&2; exit 1; }'
check "Hardware watchdog armed, zram on, root partition fills the card" '
  [[ $(systemctl show -P RuntimeWatchdogUSec) == "1min 30s" ]]
  swapon --show=NAME --noheadings | grep -q zram
  (($(df --output=size -BG / | tail -1 | tr -dc 0-9) >= 12))'

echo "=== 2. Network ==="
check "wifi up with power saving off and the nolpo settings" '
  iw dev wlan0 link | grep -q "^Connected to"
  iw dev wlan0 get power_save | grep -q "off"
  systemctl is-active --quiet wpa_supplicant-wlan0.service'
check "Tailscale running as $PIKIOSK_IP, clock synchronised" "
  tailscale ip -4 | grep -qx '$PIKIOSK_IP'
  [[ \$(timedatectl show -P NTPSynchronized) == yes ]]"

echo "=== 3. Kiosk ==="
check "Player matches the display state" '
  if [[ $(pikiosk-display state) == ON ]]; then
    systemctl is-active --quiet pikiosk-player.service
    pgrep -x "pikiosk-frame|\.?mpv.*" >/dev/null
  else
    ! systemctl is-active --quiet pikiosk-player.service
  fi'
check "In YouTube mode, video frames reach the display" '
  [[ $(cat /var/lib/pikiosk/mode 2>/dev/null) == youtube && $(pikiosk-display state) == ON ]] || exit 0
  mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
  # A YUV layer attached to the screen. mpv running proves nothing by itself.
  awk "/^plane/ { on = 0 } /^\tcrtc=/ { on = !/null/ } on && /format=(YU12|NV12)/ { found = 1 } END { exit !found }" \
    /sys/kernel/debug/dri/*/state'
check "MQTT bridge running and connected" '
  systemctl is-active --quiet pikiosk-mqtt.service
  pgrep -x mosquitto_sub >/dev/null'
check "Hardware H.264 decoder present (YouTube mode)" '
  test -e /dev/video10
  grep -qx bcm2835-codec-decode /sys/class/video4linux/video10/name'
check "Kiosk and network metrics are fresh, vcgencmd answers" '
  metrics=$(curl -fsS --max-time 10 http://127.0.0.1:9100/metrics)
  grep -qx "node_textfile_scrape_error 0" <<<"$metrics"
  grep -qx "pikiosk_net_up 1" <<<"$metrics"
  grep -qx "pikiosk_net_immich_reachable 1" <<<"$metrics"
  ! grep -qx "pikiosk_cpu_temperature_celsius 0" <<<"$metrics"
  for f in pikiosk pikiosk_netwatch; do
    (($(date +%s) - $(stat -c %Y /var/lib/node_exporter/textfile_collector/$f.prom) < 180))
  done'

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
