{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab.storage.snapshots;
in
{
  options.homelab.storage.snapshots = {
    enable = lib.mkEnableOption "Sanoid automated ZFS snapshots (replaces TrueNAS snapshot tasks)";
  };

  config = lib.mkIf cfg.enable {
    services.sanoid = {
      enable = true;
      interval = "hourly";

      templates = {
        # Mirrors TrueNAS ssd-pool task (frequent intraday + 1 week retention).
        ssd_important = {
          hourly = 24;
          daily = 7;
          weekly = 0;
          monthly = 0;
          autosnap = true;
          autoprune = true;
        };

        # Mirrors TrueNAS hdd-pool task (daily midnight + 2 week retention).
        hdd_backups = {
          hourly = 0;
          daily = 14;
          weekly = 0;
          monthly = 0;
          autosnap = true;
          autoprune = true;
        };
      };

      # Explicitly list protected datasets (excludes frigate, media, apps/minio, and legacy ix-*).
      datasets = {
        "ssd-pool/nas-data".use_template = [ "ssd_important" ];
        "ssd-pool/photos".use_template = [ "ssd_important" ];
        "ssd-pool/apps/paperless".use_template = [ "ssd_important" ];
        "ssd-pool/apps/paperless/consume".use_template = [ "ssd_important" ];
        "ssd-pool/apps/syncthing".use_template = [ "ssd_important" ];

        "hdd-pool/backups" = {
          use_template = [ "hdd_backups" ];
          recursive = true;
        };
      };
    };

    systemd.services.sanoid.unitConfig.OnFailure = "homelab-notify-failure@%n.service";
  };
}
