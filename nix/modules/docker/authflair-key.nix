{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.docker.authflairKeyMetrics;

  # Publishes when the Authflair API keys expire, so Prometheus can warn before
  # pocket-id-mcp stops working (docker/monitoring/prometheus/rules/api_key_alerts.yml).
  # It runs on the host because root here can already read the key through
  # Connect; a container would mean one more place that holds it.
  collector = pkgs.writeShellApplication {
    name = "homelab-authflair-key-metrics";
    runtimeInputs = [
      pkgs._1password-cli
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      dir=${lib.escapeShellArg cfg.textfileDirectory}
      key=$(op read ${lib.escapeShellArg cfg.keyReference})

      # The key goes through a file descriptor, not the command line.
      out=$(curl -sS -m 20 -w '\n%{http_code}' \
        -K <(printf 'header = "X-API-Key: %s"\n' "$key") \
        ${lib.escapeShellArg "${cfg.url}/api/api-keys"})
      code=''${out##*$'\n'}

      case $code in
        200) accepted=1 ;;
        401) accepted=0 ;;
        # Says nothing about the key. Keep the last file; systemd retries, and
        # AuthflairKeyCheckStale fires if this lasts.
        *) echo "Authflair answered $code" >&2; exit 1 ;;
      esac

      tmp="$dir/.authflair.tmp"
      {
        echo '# HELP authflair_api_key_accepted Whether Authflair accepts the key in 1Password.'
        echo '# TYPE authflair_api_key_accepted gauge'
        echo "authflair_api_key_accepted $accepted"
        if [ "$accepted" = 1 ]; then
          echo '# HELP authflair_api_key_expiry_timestamp_seconds When an Authflair API key expires.'
          echo '# TYPE authflair_api_key_expiry_timestamp_seconds gauge'
          # id as well as name: names need not be unique, and one duplicate
          # series makes node_exporter drop the file.
          jq -r '.data[]
            | "authflair_api_key_expiry_timestamp_seconds{id=\(.id | tojson),name=\(.name | gsub("[^ -~]"; "?") | tojson)} \(.expiresAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)"
          ' <<<"''${out%$'\n'*}"
        fi
      } >"$tmp"
      chmod 0644 "$tmp"
      # Atomic, so node_exporter never reads half a file.
      mv -f "$tmp" "$dir/authflair.prom"
    '';
  };
in
{
  options.homelab.docker.authflairKeyMetrics = {
    enable = lib.mkEnableOption "node_exporter textfile metrics for Authflair API key expiry";

    url = lib.mkOption {
      type = lib.types.str;
      default = "https://auth.calzone.zone";
      description = "Authflair's address.";
    };

    keyReference = lib.mkOption {
      type = lib.types.str;
      default = "op://docker/mcp-servers/POCKET_ID_API_KEY";
      description = "1Password reference of the key to check. It needs the account:api-keys permission.";
    };

    textfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/prometheus-node-exporter-text";
      description = "Directory node_exporter's textfile collector reads *.prom files from.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.prometheus.exporters.node.extraFlags = [
      "--collector.textfile.directory=${cfg.textfileDirectory}"
    ];

    systemd.tmpfiles.rules = [ "d ${cfg.textfileDirectory} 0755 root root -" ];

    systemd.services.homelab-authflair-key-metrics = {
      description = "Publish Authflair API key expiry for node_exporter";
      after = [
        "docker.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      # op insists on a config directory.
      environment.HOME = "/run/homelab-authflair-key-metrics";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe collector;
        EnvironmentFile = config.homelab.docker.deploy.opConnectEnvFile;
        RuntimeDirectory = "homelab-authflair-key-metrics";
        RuntimeDirectoryMode = "0700";
        # Connect may still be starting after a boot, or the internet may be out.
        Restart = "on-failure";
        RestartSec = "5m";
        TimeoutStartSec = "2m";

        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.textfileDirectory ];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
      };
    };

    systemd.timers.homelab-authflair-key-metrics = {
      description = "Schedule for the Authflair API key check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        OnBootSec = "5m";
        RandomizedDelaySec = "5m";
      };
    };
  };
}
