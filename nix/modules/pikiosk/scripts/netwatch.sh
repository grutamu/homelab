# shellcheck shell=bash
# Runs every minute and recovers the box when the BCM43436S wifi wedges while
# everything else stays healthy, a state the hardware watchdog cannot see. It
# tries harder with each failed check, and reboots only when the rest failed.
#
# Health is the default gateway, on purpose not Immich: a NAS that restarts for
# updates must not power-cycle the kiosk.
#
# If this script itself hangs on a dead SDIO bus, its unit times out and
# systemd reboots the box (FailureAction in default.nix).

read_state() { cat "$NETWATCH_DIR/$1" 2>/dev/null || echo "${2:-0}"; }
write_state() { echo "$2" >"$NETWATCH_DIR/$1"; }
act() { # tier
  action=$1
  write_state "actions_$1" $(($(read_state "actions_$1") + 1))
  write_state last_action "$1"
  write_state last_action_ts "$now"
}

now=$(date +%s)
action=none
suppressed=0

gateway=$(ip -4 route show default | awk '{ print $3; exit }')
if [ -n "$gateway" ]; then
  write_state gateway "$gateway"
else
  gateway=$(read_state gateway "") # the route goes away with the link
fi

associated=0
if timeout 10 iw dev wlan0 link 2>/dev/null | grep -q '^Connected to'; then associated=1; fi
wired=$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo 0)

up=0
if [ -n "$gateway" ] && ping -c 2 -W 3 "$gateway" >/dev/null 2>&1; then up=1; fi

immich=0
if curl -sf --max-time 5 -o /dev/null "$(sed -n 's/^KIOSK_IMMICH_URL=//p' "$FRAME_ENV")/api/server/ping"; then immich=1; fi

failures=$(read_state consecutive_failures)
if [ "$up" -eq 1 ]; then
  [ "$failures" -eq 0 ] || echo "network is back after $failures failed checks"
  failures=0
else
  failures=$((failures + 1))
  echo "network check failed ($failures in a row, gateway ${gateway:-unknown}, associated $associated)"
fi
write_state consecutive_failures "$failures"

case "$failures" in
  2)
    act reassociate
    timeout 15 wpa_cli -p /run/wpa_supplicant/control -i wlan0 reassociate >/dev/null 2>&1
    ;;
  4)
    act link_reset
    timeout 30 systemctl restart wpa_supplicant-wlan0.service
    timeout 15 networkctl reconfigure wlan0
    ;;
  6)
    act driver_reload
    # brcmfmac_cyw holds brcmfmac, so it has to go first. In its own unit: this
    # can hang for good on a dead bus, and must not take this script with it.
    systemd-run --quiet --collect --no-block --setenv=PATH="$PATH" \
      "$BASH" -c 'modprobe -r brcmfmac_cyw brcmfmac; sleep 3; modprobe brcmfmac'
    ;;
esac

reboot=0
if [ "$failures" -ge 8 ]; then
  # A dead access point must not become a boot loop: at most one reboot an
  # hour, and three in six hours.
  recent=0
  while read -r at; do
    if [ $((now - at)) -lt 21600 ]; then recent=$((recent + 1)); fi
  done < <(tail -n 50 "$NETWATCH_DIR/reboot_history" 2>/dev/null)
  if [ $((now - $(read_state last_reboot))) -lt 3600 ] || [ "$recent" -ge 3 ]; then
    suppressed=1
    echo "not rebooting: $recent reboots in the last six hours"
  else
    act reboot
    write_state last_reboot "$now"
    write_state consecutive_failures 0
    echo "$now" >>"$NETWATCH_DIR/reboot_history"
    reboot=1
  fi
fi

metric() { # name, type, help, value
  printf '# HELP %s %s\n# TYPE %s %s\n%s %s\n' "$1" "$3" "$1" "$2" "$1" "$4"
}
out=$TEXTFILE_DIR/pikiosk_netwatch.prom
{
  metric pikiosk_net_up gauge 'Whether the default gateway answers' "$up"
  metric pikiosk_net_wifi_associated gauge 'Whether wlan0 is associated' "$associated"
  metric pikiosk_net_eth_carrier gauge 'Whether the USB Ethernet adapter has link' "$wired"
  metric pikiosk_net_consecutive_failures gauge 'Failed checks in a row, one a minute; acts at 2, 4, 6 and 8' "$failures"
  metric pikiosk_net_immich_reachable gauge 'Whether Immich answers; never triggers recovery' "$immich"
  metric pikiosk_net_watchdog_reboot_suppressed gauge 'Whether a reboot was wanted but rate-limited' "$suppressed"
  metric pikiosk_net_watchdog_last_action_timestamp_seconds gauge 'Time of the last recovery action' "$(read_state last_action_ts)"
  echo '# HELP pikiosk_net_watchdog_actions_total Recovery actions taken, by tier'
  echo '# TYPE pikiosk_net_watchdog_actions_total counter'
  for tier in reassociate link_reset driver_reload reboot; do
    echo "pikiosk_net_watchdog_actions_total{tier=\"$tier\"} $(read_state "actions_$tier")"
  done
} >"$out.tmp"
mv "$out.tmp" "$out"
[ "$action" = none ] || echo "recovery: $action"

if [ "$reboot" -eq 1 ]; then
  sync
  # --force: a clean stop can hang on the dead bus. Filesystems are still
  # unmounted, and the hardware watchdog covers a hang after that.
  systemctl reboot --force
fi
