{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab.ups;
in
{
  # Shared by every host on rack-ups (nas-home, docker-01). The UPS itself is
  # attached to homeassistant (192.168.99.204), which runs the NUT server.
  options.homelab.ups = {
    enable = lib.mkEnableOption "NUT UPS netclient that shuts this host down when rack-ups reaches low battery";

    monitorSystem = lib.mkOption {
      type = lib.types.str;
      default = "rack-ups@192.168.99.204:3493";
      description = "Remote NUT UPS identifier (<name>@<host>:<port>).";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "observer";
      description = "NUT monitor username.";
    };

    passwordFile = lib.mkOption {
      type = lib.types.path;
      description = "Path to file containing the NUT monitor password.";
    };

    dryRunShutdown = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Log instead of powering off on LOWBATT (used on test and staging hosts).";
    };
  };

  config = lib.mkIf cfg.enable {
    power.ups = {
      enable = true;
      mode = "netclient";
      upsmon = {
        enable = true;
        monitor.rack-ups = {
          system = cfg.monitorSystem;
          user = cfg.user;
          passwordFile = toString cfg.passwordFile;
          type = "secondary";
          powerValue = 1;
        };
        settings = lib.mkIf cfg.dryRunShutdown {
          SHUTDOWNCMD = "/run/current-system/sw/bin/logger -t upsmon 'DRY-RUN: would shut down on LOWBATT'";
        };
      };
    };
  };
}
