{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Which services in docker/edge/docker-compose.yaml run here. Anything not
  # listed is stopped and removed. Add an app only once its data has been moved
  # and the copy on docker-01 is stopped: two Plex servers with one identity
  # break sharing. Steps: docs/runbooks/edge-01.md.
  services = [
    "plex"
    "seerr"
    "wizarr"
    "cloudflared"
  ];

  stateDir = "/var/lib/edge-stack";

  # This host pulls its own updates. docker/deploy.sh and the CI runner live on
  # docker-01 and have no access here.
  edgeStackApply = pkgs.writeShellApplication {
    name = "edge-stack-apply";
    runtimeInputs = [
      config.virtualisation.docker.package
      pkgs.coreutils
      pkgs.curl
      pkgs.git
      pkgs.gnused
    ];
    text = ''
      # Usage: edge-stack-apply [--force]   --force updates Plex even mid-stream
      force=0
      if [[ "''${1:-}" == --force ]]; then force=1; fi

      wanted=(${lib.escapeShellArgs services})
      repo=${stateDir}/homelab
      compose=(docker compose -f "$repo/docker/edge/docker-compose.yaml")

      if [[ -d "$repo/.git" ]]; then
        git -C "$repo" fetch --quiet --depth 1 origin main
        git -C "$repo" reset --quiet --hard FETCH_HEAD
      else
        mkdir -p ${stateDir}
        git clone --quiet --depth 1 --branch main https://github.com/grutamu/homelab.git "$repo"
      fi
      echo "Applying $(git -C "$repo" rev-parse --short HEAD): ''${wanted[*]:-no services enabled}"

      is_wanted() {
        local service
        for service in "''${wanted[@]}"; do
          if [[ "$service" == "$1" ]]; then return 0; fi
        done
        return 1
      }

      # Prints the number of active streams. Fails if Plex does not answer.
      plex_streams() {
        local prefs token count
        prefs="/docker-data/plex/Library/Application Support/Plex Media Server/Preferences.xml"
        token="$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$prefs")" || return 1
        # The token goes in on stdin so it never shows up in the process list.
        count="$(printf 'X-Plex-Token: %s\n' "$token" \
          | curl --fail --silent --show-error --max-time 10 -H @- http://127.0.0.1:32400/status/sessions \
          | sed -n 's/.*<MediaContainer size="\([0-9]*\)".*/\1/p' | head -n 1)" || return 1
        [[ -n "$count" ]] || return 1
        echo "$count"
      }

      all="$("''${compose[@]}" config --services)"
      rc=0
      for service in $all; do
        if ! is_wanted "$service"; then
          "''${compose[@]}" rm --stop --force "$service"
          continue
        fi

        if [[ "$service" == plex && "$force" -eq 0 \
          && "$(docker inspect --format '{{.State.Running}}' plex 2>/dev/null || true)" == true ]]; then
          if ! streams="$(plex_streams)"; then
            echo "Cannot tell whether anyone is watching Plex; leaving it alone. Override: edge-stack-apply --force" >&2
            rc=1
            continue
          fi
          if [[ "$streams" -gt 0 ]]; then
            echo "Plex has $streams active stream(s); trying again tomorrow."
            continue
          fi
        fi

        # One at a time, so an app that fails to start does not hold up the rest.
        "''${compose[@]}" up --detach --no-deps "$service" || rc=1
      done
      exit "$rc"
    '';
  };
in
{
  environment.systemPackages = [ edgeStackApply ];

  systemd.services.edge-stack = {
    description = "Update and start the public-facing containers (docker/edge)";
    after = [
      "docker.service"
      "network-online.target"
    ];
    requires = [ "docker.service" ];
    wants = [ "network-online.target" ];
    unitConfig.OnFailure = "homelab-notify-failure@%n.service";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe edgeStackApply;
      StateDirectory = "edge-stack";
      TimeoutStartSec = "30min";
    };
  };

  # The boot run also retries Plex if the NAS was not up yet when Docker started.
  systemd.timers.edge-stack = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:00:00";
      OnBootSec = "3min";
    };
  };
}
