{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab.monitoring;
in
{
  options.homelab.monitoring = {
    enable = lib.mkEnableOption "Prometheus exporters for the homelab monitoring stack";

    allowedSubnet = lib.mkOption {
      type = lib.types.str;
      default = "192.168.99.0/24";
      description = "CIDR allowed to scrape Prometheus exporter ports.";
    };

    enableZfsExporter = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable prometheus-zfs-exporter on port 9134.";
    };

    enableSmartctlExporter = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable prometheus-smartctl-exporter on port 9633.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.prometheus.exporters = {
      node = {
        enable = true;
        port = 9100;
        enabledCollectors = [
          "systemd"
          "ethtool"
        ];
      };

      zfs = lib.mkIf cfg.enableZfsExporter {
        enable = true;
        port = 9134;
      };

      smartctl = lib.mkIf cfg.enableSmartctlExporter {
        enable = true;
        port = 9633;
      };
    };

    # Restrict exporter scraping to VLAN 99 rather than exposing globally.
    networking.firewall.extraInputRules = lib.concatStringsSep "\n" (
      [
        "ip saddr ${cfg.allowedSubnet} tcp dport 9100 accept"
      ]
      ++ lib.optional cfg.enableZfsExporter "ip saddr ${cfg.allowedSubnet} tcp dport 9134 accept"
      ++ lib.optional cfg.enableSmartctlExporter "ip saddr ${cfg.allowedSubnet} tcp dport 9633 accept"
    );
  };
}
