{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.storage.backups;

  # Helper to render one rclone sync invocation.
  mkRcloneCmd =
    {
      sourcePath,
      destination,
      extraArgs ? [ ],
    }:
    ''
      ${pkgs.rclone}/bin/rclone sync \
        --config "${cfg.rcloneConfigFile}" \
        --transfers 16 \
        --stats 60s \
        --stats-one-line \
        --log-level INFO \
        ${lib.escapeShellArgs extraArgs} \
        "${sourcePath}" \
        "${destination}"
    '';

  # Helper to build an rclone sync systemd service + timer with failure alerting.
  mkSyncJob =
    {
      name,
      description,
      schedule,
      sourcePath,
      destination,
      extraArgs ? [ ],
      extraSyncs ? [ ],
    }:
    let
      syncs = [
        {
          inherit sourcePath destination extraArgs;
        }
      ] ++ extraSyncs;
    in
    {
      service = {
        inherit description;
        after = [
          "network-online.target"
          "zfs.target"
        ];
        wants = [ "network-online.target" ];
        unitConfig.OnFailure = "homelab-notify-failure@%n.service";
        serviceConfig = {
          Type = "oneshot";
          Nice = 10;
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 6;
        };
        script = ''
          set -euo pipefail
          ${lib.concatMapStringsSep "\n" mkRcloneCmd syncs}
        '';
      };

      timer = {
        description = "Schedule for ${description}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = schedule;
          Persistent = true;
          RandomizedDelaySec = "5m";
        };
      };
    };

  ssdIncludeArgs = [
    "--include"
    "/apps/**"
    "--include"
    "/nas-data/**"
    "--include"
    "/photos/**"
  ];

  hddB2IncludeArgs = [
    "--include"
    "/backups/**"
    "--include"
    "/apps/**"
    "--include"
    "/media/media/mvd-family-videos/**"
    "--include"
    "/media/media/wedding/**"
  ];

  hddPersonalVideoIncludeArgs = [
    "--include"
    "/mvd-family-videos/**"
    "--include"
    "/wedding/**"
  ];

  b2Args = [
    "--fast-list"
    "--b2-chunk-size"
    "96M"
  ];

  jobs = {
    "rclone-sync-ssd-chame" = mkSyncJob {
      name = "rclone-sync-ssd-chame";
      description = "Daily rclone sync of ssd-pool to offsite nas-01 (ChaMe NAS S3)";
      schedule = "*-*-* 00:00:00";
      sourcePath = "/mnt/ssd-pool";
      destination = cfg.targets.ssdChame;
      extraArgs = ssdIncludeArgs;
    };

    "rclone-sync-hdd-chame" = mkSyncJob {
      name = "rclone-sync-hdd-chame";
      description = "Daily rclone sync of hdd-pool backups & personal videos to offsite nas-01 (ChaMe NAS S3)";
      schedule = "*-*-* 02:00:00";
      sourcePath = "/mnt/hdd-pool/backups";
      destination = cfg.targets.hddChame;
      extraSyncs = [
        {
          sourcePath = "/mnt/hdd-pool/media/media";
          destination = cfg.targets.hddMediaChame;
          extraArgs = hddPersonalVideoIncludeArgs;
        }
      ];
    };

    "rclone-sync-ssd-b2" = mkSyncJob {
      name = "rclone-sync-ssd-b2";
      description = "Weekly rclone sync of ssd-pool to Backblaze B2";
      schedule = "Sun *-*-* 01:00:00";
      sourcePath = "/mnt/ssd-pool";
      destination = cfg.targets.ssdB2;
      extraArgs = ssdIncludeArgs ++ b2Args;
    };

    "rclone-sync-hdd-b2" = mkSyncJob {
      name = "rclone-sync-hdd-b2";
      description = "Weekly rclone sync of hdd-pool backups, apps & personal videos to Backblaze B2";
      schedule = "Sun *-*-* 03:00:00";
      sourcePath = "/mnt/hdd-pool";
      destination = cfg.targets.hddB2;
      extraArgs = hddB2IncludeArgs ++ b2Args;
    };
  };
in
{
  options.homelab.storage.backups = {
    enable = lib.mkEnableOption "Scheduled rclone offsite backups (replaces TrueNAS Cloud Sync)";

    rcloneConfigFile = lib.mkOption {
      type = lib.types.str;
      description = "Path to rendered rclone.conf (typically from sops.templates).";
    };

    targets = {
      ssdChame = lib.mkOption {
        type = lib.types.str;
        default = "chame:truenas/ssd-pool";
      };
      hddChame = lib.mkOption {
        type = lib.types.str;
        default = "chame:truenas/hdd-pool";
      };
      hddMediaChame = lib.mkOption {
        type = lib.types.str;
        default = "chame:truenas/hdd-pool-media";
      };
      ssdB2 = lib.mkOption {
        type = lib.types.str;
        default = "b2:<b2-bucket>/ssd-pool";
      };
      hddB2 = lib.mkOption {
        type = lib.types.str;
        default = "b2:<b2-bucket>/hdd-pool";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services = lib.mapAttrs (_: j: j.service) jobs;
    systemd.timers = lib.mapAttrs (_: j: j.timer) jobs;
  };
}
