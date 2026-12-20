{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.storage.mediaPool;

  diskType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Short disk directory name under disksRoot (e.g. data1, parity1).";
      };
      label = lib.mkOption {
        type = lib.types.str;
        description = "Filesystem label resolved via /dev/disk/by-label/<label>.";
      };
      fsType = lib.mkOption {
        type = lib.types.str;
        default = "xfs";
        description = "Underlying filesystem type (xfs for data disks, ext4 for parity).";
      };
    };
  };

  allDisks = cfg.parityDisks ++ cfg.dataDisks;
  dataMountPoints = map (d: "${cfg.disksRoot}/${d.name}") cfg.dataDisks;
  allMountPoints = map (d: "${cfg.disksRoot}/${d.name}") allDisks;

  mountCheckScript = ''
    for mp in ${lib.concatMapStringsSep " " lib.escapeShellArg allMountPoints}; do
      if ! ${pkgs.util-linux}/bin/mountpoint -q "$mp"; then
        echo "ERROR: required SnapRAID disk is not mounted: $mp" >&2
        exit 1
      fi
    done
  '';

  diskFileSystems = builtins.listToAttrs (
    map (d: {
      name = "${cfg.disksRoot}/${d.name}";
      value = {
        device = "/dev/disk/by-label/${d.label}";
        fsType = d.fsType;
        options = [
          "noatime"
          "nofail"
        ];
      };
    }) allDisks
  );
in
{
  options.homelab.storage.mediaPool = {
    enable = lib.mkEnableOption "SnapRAID + mergerfs media pool mounted at /mnt/hdd-pool/media";

    mountPoint = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/hdd-pool/media";
      description = "Unified mergerfs mountpoint exported over NFS.";
    };

    disksRoot = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/media-disks";
      description = "Parent directory where individual parity and data disks are mounted.";
    };

    parityDisks = lib.mkOption {
      type = lib.types.listOf diskType;
      default = [
        {
          name = "parity1";
          label = "media-parity1";
          fsType = "ext4";
        }
      ];
      description = "SnapRAID parity disks (formatted ext4 -m 0 -T largefile4 for maximum parity headroom).";
    };

    dataDisks = lib.mkOption {
      type = lib.types.listOf diskType;
      default = [
        {
          name = "data1";
          label = "media-data1";
          fsType = "xfs";
        }
        {
          name = "data2";
          label = "media-data2";
          fsType = "xfs";
        }
        {
          name = "data3";
          label = "media-data3";
          fsType = "xfs";
        }
      ];
      description = "SnapRAID data disks pooled via mergerfs.";
    };

    minFreeSpace = lib.mkOption {
      type = lib.types.str;
      default = "250G";
      description = "Minimum free space kept on each data disk so SnapRAID parity never overflows equal-size parity disks.";
    };

    deleteThreshold = lib.mkOption {
      type = lib.types.int;
      default = 250;
      description = "Abort automated snapraid sync and alert Discord if deleted files exceed this count.";
    };

    syncSchedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 04:00:00";
      description = "Systemd OnCalendar schedule for guarded SnapRAID parity sync (runs after 02:00 rclone sync).";
    };

    scrubSchedule = lib.mkOption {
      type = lib.types.str;
      default = "Sun *-*-* 05:00:00";
      description = "Systemd OnCalendar schedule for weekly SnapRAID bitrot scrub.";
    };

    scrubPlanPercent = lib.mkOption {
      type = lib.types.int;
      default = 8;
      description = "Percentage of array blocks verified per weekly scrub.";
    };

    scrubOlderThanDays = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = "Only scrub blocks not checked within this many days.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = with pkgs; [
      mergerfs
      snapraid
      xfsprogs
      e2fsprogs
    ];

    # Mount each underlying parity/data disk by filesystem label, then pool data
    # disks via mergerfs 2.42+ at /mnt/hdd-pool/media.
    #
    # Key mergerfs 2.42 options:
    # - never-forget-nodes=true: prevents NFS ESTALE handles (replaces legacy noforget).
    # - inodecalc=hybrid-hash: path-hashed directories (NFS-stable) + devino-hashed files
    #   (preserves matching st_ino for Sonarr/Radarr <-> qBittorrent hardlinks).
    # - category.create=mfs: clones target dirs onto the source file's disk during link()/rename()
    #   so torrent hardlinks and SABnzbd moves remain instant and zero-copy.
    fileSystems = diskFileSystems // {
      "${cfg.mountPoint}" = {
        device = lib.concatStringsSep ":" dataMountPoints;
        fsType = "fuse.mergerfs";
        options = [
          "defaults"
          "allow_other"
          "never-forget-nodes=true"
          "inodecalc=hybrid-hash"
          "cache.files=partial"
          "dropcacheonclose=true"
          "category.create=mfs"
          "minfreespace=${cfg.minFreeSpace}"
          "moveonenospc=true"
          "fsname=media-pool"
          "nofail"
          "x-systemd.after=zfs-mount.service"
          "x-systemd.requires-mounts-for=/mnt/hdd-pool"
        ]
        ++ map (mp: "x-systemd.requires-mounts-for=${mp}") dataMountPoints;
      };
    };

    # Declarative /etc/snapraid.conf; built-in unguarded timers are disabled in
    # favor of the delete-threshold-guarded units below.
    services.snapraid = {
      enable = true;
      dataDisks = builtins.listToAttrs (
        lib.imap1 (idx: d: {
          name = "d${toString idx}";
          value = "${cfg.disksRoot}/${d.name}";
        }) cfg.dataDisks
      );
      parityFiles = map (d: "${cfg.disksRoot}/${d.name}/snapraid.parity") cfg.parityDisks;
      contentFiles = [
        "/var/snapraid.content"
      ]
      ++ map (mp: "${mp}/.snapraid.content") dataMountPoints;
      exclude = [
        "*.unrecoverable"
        "/tmp/"
        "/lost+found/"
        "/.snapraid.content*"
        "*.tmp"
        "*.part"
        # Active download/seeding trees: excludes transient SABnzbd writes and avoids
        # double-counting hardlinked seeding torrents (imported copies live under /media/).
        "/usenet/"
        "/torrents/"
      ];
      sync.interval = "";
      scrub.interval = "";
    };

    systemd.services.homelab-snapraid-sync = {
      description = "Guarded daily SnapRAID parity sync";
      after = [ "local-fs.target" ];
      unitConfig.OnFailure = "homelab-notify-failure@%n.service";
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 6;
      };
      script = ''
        set -euo pipefail
        ${mountCheckScript}

        diff_out=$(mktemp)
        trap 'rm -f "$diff_out"' EXIT

        set +e
        ${pkgs.snapraid}/bin/snapraid diff >"$diff_out" 2>&1
        rc=$?
        set -e
        cat "$diff_out"

        # snapraid diff exits 0 (no changes) or 2 (sync needed); any other code is an error.
        if [[ "$rc" -ne 0 && "$rc" -ne 2 ]]; then
          echo "ERROR: snapraid diff failed with exit code $rc" >&2
          exit "$rc"
        fi

        if [[ "$rc" -eq 0 ]]; then
          echo "No array changes detected; skipping snapraid sync."
          exit 0
        fi

        deleted=$(${pkgs.gawk}/bin/awk '/^[[:space:]]*[0-9]+[[:space:]]+removed$/ { print $1; exit }' "$diff_out")
        deleted=''${deleted:-0}
        echo "SnapRAID diff summary: $deleted removed file(s) (threshold: ${toString cfg.deleteThreshold})."

        if (( deleted > ${toString cfg.deleteThreshold} )); then
          echo "ERROR: $deleted deleted files exceeds threshold (${toString cfg.deleteThreshold}). Verify deletions and run 'snapraid sync' manually if intentional." >&2
          exit 1
        fi

        ${pkgs.snapraid}/bin/snapraid touch
        ${pkgs.snapraid}/bin/snapraid sync
      '';
    };

    systemd.timers.homelab-snapraid-sync = {
      description = "Schedule for guarded daily SnapRAID parity sync";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.syncSchedule;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };

    systemd.services.homelab-snapraid-scrub = {
      description = "Weekly SnapRAID bitrot scrub";
      after = [
        "local-fs.target"
        "homelab-snapraid-sync.service"
      ];
      unitConfig.OnFailure = "homelab-notify-failure@%n.service";
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 6;
      };
      script = ''
        set -euo pipefail
        ${mountCheckScript}
        ${pkgs.snapraid}/bin/snapraid scrub -p ${toString cfg.scrubPlanPercent} -o ${toString cfg.scrubOlderThanDays}
      '';
    };

    systemd.timers.homelab-snapraid-scrub = {
      description = "Schedule for weekly SnapRAID bitrot scrub";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.scrubSchedule;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };
  };
}
