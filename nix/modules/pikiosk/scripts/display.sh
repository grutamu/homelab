# shellcheck shell=bash
# pikiosk-display on|off|schedule|state
#
# Under KMS the player holds the display, so nothing else can blank it while it
# runs. Off = stop the player, then force the connector off, which drops the
# signal and puts the panel in standby. On is the reverse.
#
# OFF_FLAG keeps a deploy or a crash restart from lighting the panel at night.

connector() { echo "/sys/class/drm/card"*"-$CONNECTOR/status"; }

state() {
  if [ -e "$OFF_FLAG" ]; then echo OFF; else echo ON; fi
}

on() {
  rm -f "$OFF_FLAG"
  echo on >"$(connector)"
  systemctl start pikiosk-player.service
}

off() {
  touch "$OFF_FLAG"
  systemctl stop pikiosk-player.service
  echo off >"$(connector)"
}

case "${1:-}" in
  on) on ;;
  off) off ;;
  schedule)
    hour=$(date +%-H)
    if [ "$hour" -ge "$OFF_HOUR" ] || [ "$hour" -lt "$ON_HOUR" ]; then off; else on; fi
    ;;
  state)
    state
    exit
    ;;
  *)
    echo "usage: pikiosk-display on|off|schedule|state" >&2
    exit 2
    ;;
esac

mosquitto_pub -t pikiosk/display/state -m "$(state)" -r -q 1 ||
  echo "could not publish the display state" >&2
