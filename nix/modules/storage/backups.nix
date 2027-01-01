{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.homelab.storage.backups;
  mediaCfg = config.homelab.storage.mediaPool;
  mediaPoolEnabled = mediaCfg.enable;
  mediaMountUnit = "${utils.escapeSystemdPath mediaCfg.mountPoint}.mount";

  # Guard for ZFS dataset syncs: empty /mnt/{ssd,hdd}-pool mountpoint directories
  # exist on the root filesystem, so an unimported pool (or mid-rebuild unmount)
  # would otherwise make `rclone sync` see an empty source and wipe offsite copies.
  mkZfsGuardScript =
    paths:
    ''
      for mp in ${lib.concatMapStringsSep " " lib.escapeShellArg paths}; do
        if ! ${pkgs.util-linux}/bin/mountpoint -q "$mp"; then
          echo "ERROR: ZFS dataset is not mounted at $mp — aborting sync to protect offsite data" >&2
          exit 1
        fi
        if [ -z "$(${pkgs.coreutils}/bin/ls -A "$mp")" ]; then
          echo "ERROR: ZFS dataset at $mp is empty — aborting sync to protect offsite data" >&2
          exit 1
        fi
      done
    '';

  ssdGuardScript = mkZfsGuardScript [
    "/mnt/ssd-pool"
    "/mnt/ssd-pool/apps"
    "/mnt/ssd-pool/apps/paperless"
    "/mnt/ssd-pool/nas-data"
    "/mnt/ssd-pool/photos"
  ];

  hddBackupsGuardScript = mkZfsGuardScript [
    "/mnt/hdd-pool"
    "/mnt/hdd-pool/backups"
    "/mnt/hdd-pool/backups/docker01"
    "/mnt/hdd-pool/backups/proxmox"
    "/mnt/hdd-pool/backups/veeam"
    "/mnt/hdd-pool/backups/homeassistant"
  ];

  hddB2CoreGuardScript = mkZfsGuardScript [
    "/mnt/hdd-pool"
    "/mnt/hdd-pool/backups"
    "/mnt/hdd-pool/backups/docker01"
    "/mnt/hdd-pool/backups/proxmox"
    "/mnt/hdd-pool/backups/veeam"
    "/mnt/hdd-pool/backups/homeassistant"
    "/mnt/hdd-pool/apps"
    "/mnt/hdd-pool/apps/minio"
  ];

  # Guard for any sync reading from the mergerfs media pool:
  # checks both the pool mountpoint AND every underlying data branch + sentinel
  # file read (catches a shut-down XFS returning EIO or an unmounted branch
  # behind mergerfs, which `mountpoint -q /mnt/hdd-pool/media` alone misses).
  mediaPoolGuardScript = lib.optionalString mediaPoolEnabled ''
    if ! ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg mediaCfg.mountPoint}; then
      echo "ERROR: media pool is not mounted at ${mediaCfg.mountPoint} — aborting sync to protect offsite data" >&2
      exit 1
    fi
    for branch in ${lib.concatMapStringsSep " " lib.escapeShellArg mediaCfg.dataMountPoints}; do
      if ! ${pkgs.util-linux}/bin/mountpoint -q "$branch"; then
        echo "ERROR: media branch is not mounted: $branch — aborting sync to protect offsite data" >&2
        exit 1
      fi
      if ! ${pkgs.coreutils}/bin/cat "$branch/${mediaCfg.branchSentinelFile}" >/dev/null; then
        echo "ERROR: unable to read sentinel $branch/${mediaCfg.branchSentinelFile} — aborting sync to protect offsite data" >&2
        exit 1
      fi
    done
  '';

  # Helper to render one rclone sync invocation with optional pre-flight guard.
  # --fast-list batches recursive remote listings (S3 ListObjectsV2 / B2) into
  # far fewer requests instead of one per directory, avoiding multi-hour scans.
  mkRcloneCmd =
    {
      sourcePath,
      destination,
      extraArgs ? [ ],
      guardScript ? "",
    }:
    ''
      ${guardScript}
      ${pkgs.rclone}/bin/rclone sync \
        --config "${cfg.rcloneConfigFile}" \
        --fast-list \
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
      guardScript ? "",
      extraSyncs ? [ ],
      extraAfter ? [ ],
    }:
    let
      syncs = [
        {
          inherit
            sourcePath
            destination
            extraArgs
            guardScript
            ;
        }
      ]
      ++ extraSyncs;
    in
    {
      service = {
        inherit description;
        after = [
          "network-online.target"
          "zfs.target"
        ]
        ++ extraAfter;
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

  hddB2CoreIncludeArgs = [
    "--include"
    "/backups/**"
    "--include"
    "/apps/**"
  ];

  hddPersonalVideoIncludeArgs = [
    "--include"
    "/mvd-family-videos/**"
    "--include"
    "/wedding/**"
    # Only ~36 files live in these folders; cap deletions per run as belt-and-suspenders
    # protection against any partial mount/listing anomaly.
    "--max-delete"
    "25"
  ];

  # Belt-and-suspenders deletion caps in addition to the mount guards above.
  # Sized generously for normal churn (photo/doc cleanups, Restic prune pack
  # rotation) while aborting runaway deletions on large trees. Small backup
  # datasets (proxmox, veeam, homeassistant — <200 files total) rely on the
  # ZFS mount/non-empty guards above rather than the 2000-file cap.
  ssdMaxDeleteArgs = [
    "--max-delete"
    "1000"
  ];

  hddMaxDeleteArgs = [
    "--max-delete"
    "2000"
  ];

  b2Args = [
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
      extraArgs = ssdIncludeArgs ++ ssdMaxDeleteArgs;
      guardScript = ssdGuardScript;
    };

    # Sync ZFS backups first (unconditional) so a media-pool outage never blocks
    # critical Proxmox/Veeam/docker01/HA backups, then guard the personal-video sync.
    "rclone-sync-hdd-chame" = mkSyncJob {
      name = "rclone-sync-hdd-chame";
      description = "Daily rclone sync of hdd-pool backups & personal videos to offsite nas-01 (ChaMe NAS S3)";
      schedule = "*-*-* 02:00:00";
      sourcePath = "/mnt/hdd-pool/backups";
      destination = cfg.targets.hddChame;
      extraArgs = hddMaxDeleteArgs;
      guardScript = hddBackupsGuardScript;
      extraAfter = lib.optional mediaPoolEnabled mediaMountUnit;
      extraSyncs = [
        {
          sourcePath = "/mnt/hdd-pool/media/media";
          destination = cfg.targets.hddMediaChame;
          extraArgs = hddPersonalVideoIncludeArgs;
          guardScript = mediaPoolGuardScript;
        }
      ];
    };

    "rclone-sync-ssd-b2" = mkSyncJob {
      name = "rclone-sync-ssd-b2";
      description = "Weekly rclone sync of ssd-pool to Backblaze B2";
      schedule = "Sun *-*-* 01:00:00";
      sourcePath = "/mnt/ssd-pool";
      destination = cfg.targets.ssdB2;
      extraArgs = ssdIncludeArgs ++ ssdMaxDeleteArgs ++ b2Args;
      guardScript = ssdGuardScript;
    };

    # Split core ZFS backups/apps (unconditional; without --delete-excluded, B2's
    # /media/media/** stays untouched) from the guarded personal-video sync.
    "rclone-sync-hdd-b2" = mkSyncJob {
      name = "rclone-sync-hdd-b2";
      description = "Weekly rclone sync of hdd-pool backups, apps & personal videos to Backblaze B2";
      schedule = "Sun *-*-* 03:00:00";
      sourcePath = "/mnt/hdd-pool";
      destination = cfg.targets.hddB2;
      extraArgs = hddB2CoreIncludeArgs ++ hddMaxDeleteArgs ++ b2Args;
      guardScript = hddB2CoreGuardScript;
      extraAfter = lib.optional mediaPoolEnabled mediaMountUnit;
      extraSyncs = [
        {
          sourcePath = "/mnt/hdd-pool/media/media";
          destination = "${cfg.targets.hddB2}/media/media";
          extraArgs = hddPersonalVideoIncludeArgs ++ b2Args;
          guardScript = mediaPoolGuardScript;
        }
      ];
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
        default = "b2-backup:ssd-pool";
      };
      hddB2 = lib.mkOption {
        type = lib.types.str;
        default = "b2-backup:hdd-pool";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services = lib.mapAttrs (_: j: j.service) jobs;
    systemd.timers = lib.mapAttrs (_: j: j.timer) jobs;
  };
}
