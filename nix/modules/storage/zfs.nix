{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.storage.zfs;

  zedNotify = pkgs.writeShellApplication {
    name = "zed-discord-notify";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      subject="ZFS Event"
      while [[ $# -gt 0 ]]; do
        case "$1" in
          -s) subject="''${2:-ZFS Event}"; shift 2 ;;
          *) shift ;;
        esac
      done
      body="$(cat)"
      /run/current-system/sw/bin/homelab-notify "critical" "ZFS: $subject" "$body"
    '';
  };

  smartdNotify = pkgs.writeShellApplication {
    name = "smartd-discord-notify";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      subject="''${SMARTD_SUBJECT:-SMART Disk Alert}"
      device="''${SMARTD_DEVICE:-unknown}"
      failtype="''${SMARTD_FAILTYPE:-unknown}"
      body="$(cat || true)"
      msg="Device: $device
Fail type: $failtype
''${SMARTD_FULLMESSAGE:-$body}"
      /run/current-system/sw/bin/homelab-notify "critical" "SMART: $subject" "$msg"
    '';
  };
in
{
  options.homelab.storage.zfs = {
    enable = lib.mkEnableOption "OpenZFS storage pool management, auto-scrub, ZED and SMART alerts";

    pools = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "hdd-pool"
        "ssd-pool"
      ];
      description = "Non-root ZFS pools imported automatically at boot.";
    };

    devNodes = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-partuuid";
      description = "Device directory passed to `zpool import -d`. TrueNAS pools use GPT PARTUUIDs.";
    };

    enableSmartd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable smartd health monitoring (disable on virtual test disks without SMART).";
    };

    arcMinBytes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Minimum ZFS ARC size in bytes (zfs_arc_min). Prevents non-ZFS page cache from evicting ARC too aggressively.";
    };

    arcMaxBytes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Maximum ZFS ARC size in bytes (zfs_arc_max). Leaves explicit headroom for Linux page cache, mergerfs, rclone, and nfsd.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.arcMinBytes == null || cfg.arcMaxBytes == null || cfg.arcMinBytes <= cfg.arcMaxBytes;
        message = "homelab.storage.zfs.arcMinBytes must be <= arcMaxBytes";
      }
    ];

    boot.supportedFilesystems = [ "zfs" ];

    # OpenZFS >= 2.3 is required because both hdd-pool and ssd-pool have feature@fast_dedup=active.
    # Default NixOS LTS kernel tracks OpenZFS 2.4 with prebuilt modules (no DKMS).
    boot.zfs.package = pkgs.zfs_2_4;
    boot.zfs.extraPools = cfg.pools;
    boot.zfs.devNodes = cfg.devNodes;
    boot.zfs.forceImportRoot = false;

    # Set ARC bounds at boot via kernel cmdline AND apply live on switch via tmpfiles.
    # Write arc_max before arc_min so increasing arc_min from 0 never exceeds arc_max.
    boot.kernelParams =
      lib.optional (cfg.arcMinBytes != null) "zfs.zfs_arc_min=${toString cfg.arcMinBytes}"
      ++ lib.optional (cfg.arcMaxBytes != null) "zfs.zfs_arc_max=${toString cfg.arcMaxBytes}";

    systemd.tmpfiles.rules =
      lib.optional (cfg.arcMaxBytes != null) "w- /sys/module/zfs/parameters/zfs_arc_max - - - - ${toString cfg.arcMaxBytes}"
      ++ lib.optional (cfg.arcMinBytes != null) "w- /sys/module/zfs/parameters/zfs_arc_min - - - - ${toString cfg.arcMinBytes}";

    # Load mpt3sas in initrd/kernel for the passed-through Lenovo 430-16i / LSI SAS3416 HBA.
    boot.kernelModules = [ "mpt3sas" ];

    # Replaces TrueNAS 35-day pool scrub schedules + periodic SSD TRIM.
    services.zfs.autoScrub = {
      enable = true;
      interval = "monthly";
      pools = cfg.pools;
    };

    services.zfs.trim = {
      enable = true;
      interval = "weekly";
    };

    # ZFS Event Daemon -> Discord webhook alerts (no local MTA required).
    services.zfs.zed = {
      enableMail = false;
      settings = {
        ZED_EMAIL_ADDR = [ "root" ];
        ZED_EMAIL_PROG = "${zedNotify}/bin/zed-discord-notify";
        ZED_EMAIL_OPTS = "-s '@SUBJECT@' @ADDRESS@";
        ZED_NOTIFY_INTERVAL_SECS = 3600;
        ZED_NOTIFY_VERBOSE = false;
      };
    };

    # SMART health monitoring -> Discord webhook alerts (explicitly disabled on virtual test disks).
    services.smartd = {
      enable = lib.mkForce cfg.enableSmartd;
      autodetect = true;
      notifications.mail = lib.mkIf cfg.enableSmartd {
        enable = true;
        sender = "smartd@calzone.zone";
        recipient = "root";
        mailer = "${smartdNotify}/bin/smartd-discord-notify";
      };
    };
  };
}
