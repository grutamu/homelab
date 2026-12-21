{
  config,
  lib,
  pkgs,
  utils,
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
  allDiskMountUnits = map (mp: "${utils.escapeSystemdPath mp}.mount") allMountPoints;

  # Verify every disk is mounted AND its filesystem actually serves reads
  # (catches shut-down XFS returning EIO, which `mountpoint -q` alone misses).
  mountCheckScript = ''
    for mp in ${lib.concatMapStringsSep " " lib.escapeShellArg allMountPoints}; do
      if ! ${pkgs.util-linux}/bin/mountpoint -q "$mp"; then
        echo "ERROR: required SnapRAID disk is not mounted: $mp" >&2
        exit 1
      fi
      if ! ${pkgs.coreutils}/bin/cat "$mp/${cfg.branchSentinelFile}" >/dev/null; then
        echo "ERROR: unable to read sentinel $mp/${cfg.branchSentinelFile} (filesystem I/O error or missing sentinel)" >&2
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

  snapraidConf = lib.concatStringsSep "\n" (
    [
      "# Managed declaratively by homelab.storage.mediaPool."
    ]
    ++ lib.imap1 (
      idx: d:
      let
        key = if idx == 1 then "parity" else "${toString idx}-parity";
      in
      "${key} ${cfg.disksRoot}/${d.name}/snapraid.parity"
    ) cfg.parityDisks
    ++ [
      ""
      "content /var/snapraid.content"
    ]
    ++ map (mp: "content ${mp}/.snapraid.content") dataMountPoints
    ++ [ "" ]
    ++ lib.imap1 (idx: d: "data d${toString idx} ${cfg.disksRoot}/${d.name}") cfg.dataDisks
    ++ [
      ""
      "exclude *.unrecoverable"
      "exclude /tmp/"
      "exclude /lost+found/"
      "exclude *.tmp"
      "exclude *.part"
      "exclude /${cfg.branchSentinelFile}"
      "# Active download/seeding trees: avoids mid-sync churn and SnapRAID double-counting"
      "# hardlinked seeding torrents (imported copies live under /media/)."
      "exclude /usenet/"
      "exclude /torrents/"
      ""
    ]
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

    branchSentinelFile = lib.mkOption {
      type = lib.types.str;
      default = ".mergerfs.branch";
      description = "Per-disk sentinel file created on each formatted disk and read to verify live filesystem health.";
    };

    lockFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/homelab-snapraid.lock";
      description = "flock(1) file serialising the sync/scrub jobs with the metrics collector (each runs snapraid, which refuses to start while another instance holds its own lock).";
    };

    dataMountPoints = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = dataMountPoints;
      description = "Resolved underlying data disk mountpoints (consumed by backups.nix guards).";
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
      description = "Abort automated snapraid sync and alert Discord if removed files exceed this count.";
    };

    updateThreshold = lib.mkOption {
      type = lib.types.int;
      default = 250;
      description = "Abort automated snapraid sync and alert Discord if updated/overwritten files exceed this count.";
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

    # Write /etc/snapraid.conf directly rather than enabling services.snapraid,
    # whose stock timers emit broken empty OnCalendar= units when interval = "".
    environment.etc."snapraid.conf".text = snapraidConf;

    # Mount each underlying parity/data disk by filesystem label, then pool data
    # disks via mergerfs 2.42+ at /mnt/hdd-pool/media.
    #
    # Key mergerfs 2.42 options:
    # - never-forget-nodes=true: prevents NFS ESTALE handles (replaces legacy noforget).
    # - inodecalc=hybrid-hash: path-hashed directories (NFS-stable) + devino-hashed files
    #   so constant /usenet -> /media renames keep stable fileids over NFSv4.2.
    # - moveonenospc=false: minfreespace=250G prevents ENOSPC; avoids mid-write branch
    #   moves that would change st_ino under hybrid-hash or duplicate hardlinked files.
    # - branches-mount-timeout=60,branches-mount-timeout-fail=true: refuses to start if
    #   any underlying branch is not actually mounted.
    # - category.create=mfs: clones target dirs onto the source file's disk during
    #   link()/rename() so torrent hardlinks and SABnzbd moves stay instant and zero-copy.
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
          "moveonenospc=false"
          "branches-mount-timeout=60"
          "branches-mount-timeout-fail=true"
          "fsname=media-pool"
          "nofail"
          "x-systemd.after=zfs-mount.service"
        ]
        ++ map (mp: "x-systemd.requires-mounts-for=${mp}") dataMountPoints;
      };
    };

    systemd.services.homelab-snapraid-sync = {
      description = "Guarded daily SnapRAID parity sync";
      after = allDiskMountUnits;
      unitConfig.OnFailure = "homelab-notify-failure@%n.service";
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 6;
      };
      script = ''
        set -euo pipefail
        # Wait for the metrics collector's status/diff to finish instead of
        # failing on SnapRAID's own "lock file already in use" error.
        exec 9>${lib.escapeShellArg cfg.lockFile}
        ${pkgs.util-linux}/bin/flock 9
        ${mountCheckScript}

        # Refuse to run an unattended initial sync before the operator builds
        # initial parity manually (prevents colliding with initial data copy-back).
        if [[ ! -s /var/snapraid.content ]]; then
          echo "NOTICE: /var/snapraid.content does not exist yet — run initial 'snapraid sync' manually once data restore completes. Skipping."
          exit 0
        fi

        log_file=$(mktemp)
        trap 'rm -f "$log_file"' EXIT

        set +e
        ${pkgs.snapraid}/bin/snapraid -l "$log_file" diff >/dev/null
        rc=$?
        set -e

        # snapraid diff exits 0 (no changes) or 2 (sync needed); any other code is an error.
        if [[ "$rc" -ne 0 && "$rc" -ne 2 ]]; then
          echo "ERROR: snapraid diff failed with exit code $rc" >&2
          tail -n 50 "$log_file" >&2 || true
          exit "$rc"
        fi

        ${pkgs.gnugrep}/bin/grep -E '^summary:' "$log_file" || true

        if [[ "$rc" -eq 0 ]]; then
          echo "No array changes detected; skipping snapraid sync."
          exit 0
        fi

        # Parse machine-readable summary lines and fail closed if either is missing.
        removed=$(${pkgs.gawk}/bin/awk -F: '$1 == "summary" && $2 == "removed" { print $3; exit }' "$log_file")
        updated=$(${pkgs.gawk}/bin/awk -F: '$1 == "summary" && $2 == "updated" { print $3; exit }' "$log_file")
        if [[ ! "$removed" =~ ^[0-9]+$ || ! "$updated" =~ ^[0-9]+$ ]]; then
          echo "ERROR: failed to parse summary:removed/updated from snapraid diff log; aborting sync." >&2
          tail -n 30 "$log_file" >&2 || true
          exit 1
        fi

        echo "SnapRAID diff guard: removed=$removed (max ${toString cfg.deleteThreshold}), updated=$updated (max ${toString cfg.updateThreshold})."

        if (( removed > ${toString cfg.deleteThreshold} )); then
          echo "ERROR: $removed removed files exceeds threshold (${toString cfg.deleteThreshold}). Verify deletions and run 'snapraid sync' manually if intentional." >&2
          exit 1
        fi

        if (( updated > ${toString cfg.updateThreshold} )); then
          echo "ERROR: $updated updated files exceeds threshold (${toString cfg.updateThreshold}). Verify changes and run 'snapraid sync' manually if intentional." >&2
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
      after = allDiskMountUnits ++ [ "homelab-snapraid-sync.service" ];
      unitConfig.OnFailure = "homelab-notify-failure@%n.service";
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 6;
      };
      script = ''
        set -euo pipefail
        # Wait for the metrics collector's status/diff to finish instead of
        # failing on SnapRAID's own "lock file already in use" error.
        exec 9>${lib.escapeShellArg cfg.lockFile}
        ${pkgs.util-linux}/bin/flock 9
        ${mountCheckScript}

        if [[ ! -s /var/snapraid.content ]]; then
          echo "NOTICE: /var/snapraid.content does not exist yet — skipping scrub until initial 'snapraid sync' completes."
          exit 0
        fi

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
