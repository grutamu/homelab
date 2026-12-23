# shellcheck shell=bash
# Runs whichever player the mode file asks for. Mode and stream link are set
# from Home Assistant (see mqtt.sh) and survive reboots; no file means photos.
mode=$(cat "$STATE_DIR/mode" 2>/dev/null || echo frame)
url=$(cat "$STATE_DIR/youtube-url" 2>/dev/null || true)

if [ "$mode" = youtube ] && [ -z "$url" ]; then
  echo "YouTube is selected but no link is set: showing photos"
elif [ "$mode" = youtube ]; then
  failures=0
  while [ "$failures" -lt 3 ]; do
    started=$(cut -d. -f1 /proc/uptime) # not `date`: NTP moves it after boot
    status=0
    # shellcheck disable=SC2086 # MPV_ARGS is a list of options
    mpv $MPV_ARGS \
      --ytdl-format='bestvideo[height<=720][vcodec^=avc1]+bestaudio/best[height<=720]' \
      -- "$url" || status=$?
    ran=$(($(cut -d. -f1 /proc/uptime) - started))
    # A video that reached its end simply plays again.
    if [ "$ran" -ge 600 ] || { [ "$status" -eq 0 ] && [ "$ran" -ge 30 ]; }; then
      failures=0
    else
      failures=$((failures + 1))
      echo "mpv exited with status $status after ${ran}s (failure $failures of 3)"
    fi
    sleep 5
  done
  echo "the stream keeps failing: showing photos until the player next starts"
fi

exec pikiosk-frame -config "$FRAME_CONFIG" -env "$FRAME_ENV"
