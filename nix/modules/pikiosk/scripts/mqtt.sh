# shellcheck shell=bash
# Home Assistant control over MQTT: display on/off, photos or YouTube, and the
# YouTube link. mosquitto_pub and mosquitto_sub read the broker and credentials
# from files in $XDG_CONFIG_HOME, so no password appears on a command line.

pub() { mosquitto_pub -r -q 1 -t "$1" -m "$2"; }

mode_name() {
  if [ "$(cat "$STATE_DIR/mode" 2>/dev/null)" = youtube ]; then echo YouTube; else echo Photos; fi
}

discover() { # component, id, name, extra JSON
  jq -cn --arg id "pikiosk_$2" --arg base "pikiosk/$2" --arg name "$3" --argjson extra "$4" '{
    name: $name, unique_id: $id,
    command_topic: "\($base)/set", state_topic: "\($base)/state",
    availability_topic: "pikiosk/display/availability",
    device: {identifiers: ["pikiosk"], name: "Pi Kiosk", model: "Pi Zero 2 W", manufacturer: "Raspberry Pi"}
  } + $extra' | mosquitto_pub -r -q 1 -t "homeassistant/$1/pikiosk_$2/config" -s
}

announce() {
  discover switch display Display '{"payload_on":"ON","payload_off":"OFF"}' || return 1 # no broker
  discover select mode Mode '{"options":["Photos","YouTube"]}'
  discover text youtube_url "YouTube link" '{"max":255}'
  pub pikiosk/display/state "$(pikiosk-display state)"
  pub pikiosk/mode/state "$(mode_name)"
  pub pikiosk/youtube_url/state "$(cat "$STATE_DIR/youtube-url" 2>/dev/null)"
  pub pikiosk/display/availability online
}

save() { # file, value
  printf '%s\n' "$2" >"$STATE_DIR/$1.new" && mv "$STATE_DIR/$1.new" "$STATE_DIR/$1"
}

handle() { # topic, payload
  case "$1 $2" in
    "pikiosk/display/set ON") pikiosk-display on ;;
    "pikiosk/display/set OFF") pikiosk-display off ;;
    "pikiosk/mode/set Photos" | "pikiosk/mode/set YouTube")
      if [ "$2" = YouTube ]; then save mode youtube; else save mode frame; fi
      systemctl try-restart pikiosk-player.service
      pub pikiosk/mode/state "$(mode_name)"
      ;;
    "pikiosk/youtube_url/set "*)
      if [[ $2 =~ ^https://((www|m)\.)?(youtube\.com|youtu\.be)/[A-Za-z0-9_/?=\&.%@-]+$ ]]; then
        save youtube-url "$2"
        [ "$(mode_name)" = Photos ] || systemctl try-restart pikiosk-player.service
      else
        echo "ignoring a link that is not a YouTube URL"
      fi
      pub pikiosk/youtube_url/state "$(cat "$STATE_DIR/youtube-url" 2>/dev/null)"
      ;;
    # The broker announces our last will when it loses us. Seeing it means we
    # are back, so say so. Home Assistant asks everyone to reannounce on start.
    "pikiosk/display/availability offline" | "homeassistant/status online") announce ;;
    "pikiosk/display/availability "* | "homeassistant/status "*) ;;
    *) echo "ignoring an unknown payload on $1" ;;
  esac
}

until announce; do sleep 10; done

mosquitto_sub -q 1 -F '%t %p' \
  --will-topic pikiosk/display/availability --will-payload offline --will-retain --will-qos 1 \
  -t pikiosk/display/set -t pikiosk/mode/set -t pikiosk/youtube_url/set \
  -t pikiosk/display/availability -t homeassistant/status |
  while read -r topic payload; do
    # </dev/null: a command here must not swallow the messages behind this one.
    handle "$topic" "$payload" </dev/null
  done
