{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.alerts;

  notifyScript = pkgs.writeShellApplication {
    name = "homelab-notify";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      util-linux
    ];
    text = ''
      set -euo pipefail

      severity="''${1:-warning}"
      title="''${2:-Homelab Alert}"
      body="''${3:-No details provided.}"
      host="$(uname -n)"

      logger -t homelab-notify -p "user.warning" "[$severity] $title: $body"

      webhook_file="${toString cfg.discordWebhookFile}"
      if [[ ! -r "$webhook_file" ]]; then
        logger -t homelab-notify -p "user.err" "Webhook secret file not readable: $webhook_file"
        exit 0
      fi

      webhook_url="$(tr -d '[:space:]' < "$webhook_file")"
      if [[ -z "$webhook_url" || "$webhook_url" == *"REPLACE_ME"* ]]; then
        logger -t homelab-notify -p "user.info" "Discord webhook not configured; logged locally only."
        exit 0
      fi

      case "$severity" in
        critical|error) color=15158332 ;; # red
        warning)        color=15105570 ;; # orange
        ok|info)        color=3066993  ;; # green
        *)              color=9807270  ;; # grey
      esac

      # Truncate body to stay well under Discord's 4096-char embed description limit.
      truncated_body="$(printf '%s' "$body" | head -c 3500)"

      payload="$(jq -n \
        --arg title "[$host] $title" \
        --arg desc "$truncated_body" \
        --argjson color "$color" \
        '{embeds: [{title: $title, description: $desc, color: $color}]}')"

      curl --fail --silent --show-error --max-time 15 \
        -H "Content-Type: application/json" \
        -d "$payload" \
        "$webhook_url" >/dev/null
    '';
  };
in
{
  options.homelab.alerts = {
    enable = lib.mkEnableOption "Discord webhook failure alerts for systemd, ZFS ZED, and smartd";

    discordWebhookFile = lib.mkOption {
      type = lib.types.path;
      description = "Path to file containing the Discord webhook URL (typically a sops secret).";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ notifyScript ];

    # Reusable OnFailure target for systemd services:
    #   unitConfig.OnFailure = "homelab-notify-failure@%n.service";
    systemd.services."homelab-notify-failure@" = {
      description = "Send Discord alert when %i fails";
      serviceConfig = {
        Type = "oneshot";
      };
      scriptArgs = "%i";
      script = ''
        set -euo pipefail
        unit="$1"
        logs="$(${pkgs.systemd}/bin/journalctl -u "$unit" -n 20 --no-pager 2>&1 || true)"
        ${notifyScript}/bin/homelab-notify "error" "Systemd unit failed: $unit" "\`\`\`\n$logs\n\`\`\`"
      '';
    };
  };
}
