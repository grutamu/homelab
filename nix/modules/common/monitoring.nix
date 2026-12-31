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

    enableSystemdCollector = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable node_exporter's systemd collector (only needed on hosts queried for unit state in Grafana/alerts).";
    };

    systemdUnitInclude = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = ".+[.](service|socket|timer|mount)";
      description = "Regex passed to --collector.systemd.unit-include when enableSystemdCollector is true (null collects all unit types).";
    };

    systemdUnitExclude = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = ".+[.](automount|device|scope|slice)";
      description = "Regex passed to --collector.systemd.unit-exclude when enableSystemdCollector is true (overrides upstream default which excludes .mount).";
    };

    enableNetclassCollector = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable node_exporter's netclass collector (for node_network_carrier* metrics such as pikiosk wlan0 link state).";
    };

    enableSyslogForwarding = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Forward syslog/journal messages via UDP to Grafana Alloy/Loki on docker-01.";
    };

    syslogTarget = lib.mkOption {
      type = lib.types.str;
      default = "192.168.99.41:1514";
      description = "Remote syslog UDP endpoint (host:port) for Grafana Alloy/Loki.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Upstream smartctl_exporter v0.15.0 defines 5 SCSI/SAS descriptors in
    # metrics.go (endurance indicator + verify error counters) without sending
    # them in Describe(), causing Prometheus's pedantic registry to return
    # HTTP 500 whenever SAS SSDs are attached.
    nixpkgs.overlays = lib.mkIf cfg.enableSmartctlExporter [
      (_final: prev: {
        prometheus-smartctl-exporter = prev.prometheus-smartctl-exporter.overrideAttrs (old: {
          postPatch = (old.postPatch or "") + ''
            substituteInPlace main.go \
              --replace-fail \
                'ch <- metricSCSIGrownDefectList' \
                $'ch <- metricSCSIGrownDefectList\n\tch <- metricSCSIUsedEnduranceIndicator' \
              --replace-fail \
                'ch <- metricWriteTotalUncorrectedErrors' \
                $'ch <- metricWriteTotalUncorrectedErrors\n\tch <- metricVerifyErrorsCorrectedByRereadsRewrites\n\tch <- metricVerifyErrorsCorrectedByEccFast\n\tch <- metricVerifyErrorsCorrectedByEccDelayed\n\tch <- metricVerifyTotalUncorrectedErrors'
          '';
        });
      })
    ];

    services.rsyslogd = lib.mkIf cfg.enableSyslogForwarding {
      enable = true;
      extraConfig = ''
        *.* @${cfg.syslogTarget}
      '';
    };

    services.prometheus.exporters = {
      node = {
        enable = true;
        port = 9100;
        enabledCollectors = lib.optional cfg.enableSystemdCollector "systemd";
        # Drop unused/noisy collectors (ethtool, netclass unless needed, btrfs,
        # Docker veth/bridge netdev series) and scope systemd units when enabled.
        extraFlags =
          lib.optional (!cfg.enableNetclassCollector) "--no-collector.netclass"
          ++ [
            "--no-collector.btrfs"
            "--collector.netdev.device-exclude=^(veth|br-|docker).*"
          ]
          ++ lib.optional (cfg.enableSystemdCollector && cfg.systemdUnitInclude != null)
            "--collector.systemd.unit-include=${cfg.systemdUnitInclude}"
          ++ lib.optional (cfg.enableSystemdCollector && cfg.systemdUnitExclude != null)
            "--collector.systemd.unit-exclude=${cfg.systemdUnitExclude}";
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
