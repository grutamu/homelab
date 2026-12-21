{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab.autoUpgrade;
in
{
  options.homelab.autoUpgrade = {
    enable = lib.mkEnableOption "Automatic NixOS upgrades pulling the pinned flake from main";

    flake = lib.mkOption {
      type = lib.types.str;
      default = "github:grutamu/homelab/main#${config.networking.hostName}";
      description = ''
        Flake URI to rebuild from. Defaults to the repo's main branch, fetched
        fresh (--refresh) using main's committed flake.lock — never passes
        --update-input, so hosts only apply updates that passed CI and merged
        to main.
      '';
    };

    dates = lib.mkOption {
      type = lib.types.str;
      default = "Wed *-*-* 04:00:00";
      description = "systemd OnCalendar schedule for nixos-upgrade.timer.";
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "Small jitter kept inside each host's stagger slot.";
    };

    allowReboot = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Reboot automatically within rebootWindow when a kernel, initrd, or
        kernel-module update requires it. Leave false on interactive or
        dual-boot hosts (e.g. gpu-host).
      '';
    };

    rebootWindow = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            lower = lib.mkOption {
              type = lib.types.str;
              description = "Earliest time of day (HH:MM) allowed for an automatic reboot.";
            };
            upper = lib.mkOption {
              type = lib.types.str;
              description = "Latest time of day (HH:MM) allowed for an automatic reboot.";
            };
          };
        }
      );
      default = {
        lower = "04:00";
        upper = "05:30";
      };
      description = "Time window during which allowReboot may trigger a reboot.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.autoUpgrade = {
      enable = true;
      inherit (cfg)
        flake
        dates
        randomizedDelaySec
        allowReboot
        ;
      rebootWindow = lib.mkIf cfg.allowReboot cfg.rebootWindow;
      persistent = true;
      flags = [
        "--refresh"
      ];
    };

    systemd.services.nixos-upgrade = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = lib.mkIf config.homelab.alerts.enable {
        OnFailure = "homelab-notify-failure@%n.service";
      };
    };
  };
}
