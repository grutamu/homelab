# shellcheck shell=bash
# Writes kiosk metrics for node_exporter once a minute, and restarts a player
# that is leaking memory. Metric names match the Grafana dashboard.

out=$TEXTFILE_DIR/pikiosk.prom
restarts=$(cat "$COUNTER_DIR/pikiosk_watchdog_restarts" 2>/dev/null || echo 0)

# Sets ${1}_running and ${1}_rss (KB), and kills the player above the limit.
watch() { # name, process pattern, limit in KB
  local pid rss=0 running=0
  pid=$(pgrep -o -x "$2" || true)
  if [ -n "$pid" ]; then
    running=1
    rss=$(awk '/^VmRSS:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
    rss=${rss:-0}
    if [ "$rss" -gt "$3" ]; then
      echo "$1 is using $((rss / 1024)) MB: restarting it"
      kill "$pid"
      restarts=$((restarts + 1))
      echo "$restarts" >"$COUNTER_DIR/pikiosk_watchdog_restarts"
    fi
  fi
  printf -v "$1_running" %s "$running"
  printf -v "$1_rss" %s "$rss"
}
frame_running=0 frame_rss=0 mpv_running=0 mpv_rss=0
watch frame 'pikiosk-frame' 81920 # normal is about 25 MB
watch mpv '\.?mpv.*' 204800

# vcgencmd answers "name=value" with a unit, or an error text without a "=".
vc() {
  local v
  v=$(vcgencmd "$@" 2>/dev/null | sed -nE 's/.*=(0x[0-9a-f]+|[0-9.]+).*/\1/p')
  echo "${v:-0}"
}
clock() { vc measure_clock "$1"; }
mem_bytes() { echo $(($(vc get_mem "$1") * 1024 * 1024)); }
signal=$(iw dev wlan0 link 2>/dev/null | grep -oE 'signal: -?[0-9]+' | cut -d' ' -f2)

# The kernel's written-sectors counter restarts at every boot, so keep a total.
# A reading below the last one means there was a reboot in between.
sd=/sys/block/$SD_DEV
total=$(cat "$COUNTER_DIR/pikiosk_sd_written_sectors_total" 2>/dev/null || echo 0)
last=$(cat "$COUNTER_DIR/pikiosk_sd_written_sectors_last" 2>/dev/null || echo 0)
now=$(awk '{ print $7 }' "$sd/stat" 2>/dev/null)
now=${now:-0}
if [ "$now" -ge "$last" ]; then total=$((total + now - last)); else total=$((total + now)); fi
echo "$total" >"$COUNTER_DIR/pikiosk_sd_written_sectors_total"
echo "$now" >"$COUNTER_DIR/pikiosk_sd_written_sectors_last"
card() { cat "$sd/device/$1" 2>/dev/null | tr -d '[:space:]'; }

display=1
[ ! -e "$OFF_FLAG" ] || display=0

# What the display hardware is showing, not what we hope it is: a player can run
# happily while every frame it sends is rejected. Photos are a buffer made by
# pikiosk-frame, YouTube is a layer in a video format.
picture=0
want='allocated by = pikiosk-frame'
[ "$mpv_running" -eq 0 ] || want='format=(YU12|NV12)'
if awk -v want="$want" '
  /^plane/ { shown = 0 }
  /^crtc/ { shown = 0 }
  /^\tcrtc=/ { shown = !/null/ }
  shown && $0 ~ want { found = 1 }
  END { exit !found }' /sys/kernel/debug/dri/*/state 2>/dev/null; then
  picture=1
fi

player_cpu=$(awk '/^usage_usec/ { print $2 / 1000000 }' /sys/fs/cgroup/system.slice/pikiosk-player.service/cpu.stat 2>/dev/null)
resets=$(grep -c 'get_rsts=1000' /var/lib/pikiosk-rsts.log 2>/dev/null)
deployed=$(stat -c %Y /nix/var/nix/profiles/system 2>/dev/null)
version=$(cut -d. -f1-3 /run/current-system/nixos-version 2>/dev/null)
restart_pending=0
[ "$(readlink -f /run/booted-system/kernel)" = "$(readlink -f /run/current-system/kernel)" ] || restart_pending=1

metric() { # name, type, help, value
  printf '# HELP %s %s\n# TYPE %s %s\n%s %s\n' "$1" "$3" "$1" "$2" "$1${5:-}" "$4"
}
{
  mode=$(cat "$STATE_DIR/mode" 2>/dev/null || echo frame)
  metric pikiosk_mode gauge 'Selected player, in the mode label' 1 "{mode=\"$mode\"}"
  metric pikiosk_display_on gauge 'Whether the display is meant to be on' "$display"
  metric pikiosk_picture_on_screen gauge 'Whether the display hardware is showing the player' "$picture"
  metric pikiosk_player_cpu_seconds_total counter 'CPU time used by the player' "${player_cpu:-0}"
  metric pikiosk_power_on_resets_total counter 'Boots after losing power or an unexplained reset, since July 2026' "${resets:-0}"
  metric pikiosk_system_info gauge 'Installed NixOS and running kernel' 1 "{version=\"$version\",kernel=\"$(uname -r)\"}"
  metric pikiosk_deployed_timestamp_seconds gauge 'When the installed system was deployed' "${deployed:-0}"
  metric pikiosk_restart_pending gauge 'Whether a new kernel is waiting for a restart' "$restart_pending"
  metric pikiosk_frame_running gauge 'Whether pikiosk-frame (photos) is running' "$frame_running"
  metric pikiosk_frame_rss_bytes gauge 'pikiosk-frame memory; restarted above 80 MB' $((frame_rss * 1024))
  metric pikiosk_mpv_running gauge 'Whether mpv (YouTube) is running' "$mpv_running"
  metric pikiosk_mpv_rss_bytes gauge 'mpv memory; restarted above 200 MB' $((mpv_rss * 1024))
  metric pikiosk_watchdog_restarts_total counter 'Players restarted for using too much memory' "$restarts"
  metric pikiosk_cpu_temperature_celsius gauge 'SoC temperature' "$(vc measure_temp)"
  metric pikiosk_throttled_status gauge 'Throttle bitmask from vcgencmd (this board cannot detect undervoltage)' $(($(vc get_throttled)))
  metric pikiosk_arm_frequency_hz gauge 'ARM clock' "$(clock arm)"
  metric pikiosk_v3d_frequency_hz gauge '3D engine clock (fixed under KMS)' "$(clock v3d)"
  metric pikiosk_core_frequency_hz gauge 'Core clock' "$(clock core)"
  metric pikiosk_hdmi_frequency_hz gauge 'HDMI clock' "$(clock hdmi)"
  metric pikiosk_h264_frequency_hz gauge 'H.264 decoder clock: 0 unless hardware decoding' "$(clock h264)"
  metric pikiosk_core_voltage_volts gauge 'Core voltage' "$(vc measure_volts core)"
  metric pikiosk_gpu_mem_reloc_bytes gauge 'GPU relocatable memory' "$(mem_bytes reloc)"
  metric pikiosk_gpu_mem_malloc_bytes gauge 'GPU malloc memory' "$(mem_bytes malloc)"
  metric pikiosk_gpu_mem_total_bytes gauge 'GPU memory split' "$(mem_bytes gpu)"
  metric pikiosk_wifi_signal_dbm gauge 'Wifi signal' "${signal:-0}"
  metric pikiosk_sd_written_bytes_total counter 'Bytes written to the SD card, kept across reboots' $((total * 512))
  metric pikiosk_sd_capacity_bytes gauge 'SD card capacity' $(($(cat "$sd/size" 2>/dev/null || echo 0) * 512))
  metric pikiosk_sd_card_info gauge 'SD card identity; the serial changes with the card' 1 \
    "{name=\"$(card name)\",manfid=\"$(card manfid)\",serial=\"$(card serial)\",manufactured=\"$(card date)\"}"
} >"$out.tmp"
mv "$out.tmp" "$out"
