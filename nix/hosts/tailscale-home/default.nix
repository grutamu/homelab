{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Staging vs production is chosen per flake output, so the cutover never
  # edits this file:
  #   nixosConfigurations.tailscale-home-staging (homelab.tailscaleHome.staging = true)
  #     temporary IP 192.168.99.29, UPS shutdown in dry-run mode, and no
  #     tailscaled-set routing flags while Debian VM 103 serves 192.168.99.20
  #     and the tailscale-home Tailnet identity (100.83.201.23).
  #   nixosConfigurations.tailscale-home         (default, production)
  #     takes over 192.168.99.20, enforces subnet router + exit node + Tailscale
  #     SSH preferences via tailscaled-set, and arms UPS shutdown.
  isStaging = config.homelab.tailscaleHome.staging;
in
{
  imports = [
    ./disko.nix
  ];

  options.homelab.tailscaleHome.staging = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Build the staging variant (192.168.99.29, UPS dry-run, no Tailscale routing flags) instead of production.";
  };

  config = {
    # 2 GiB disk swapfile keeps local `nixos-rebuild` safe on a 1 GiB VM
    # (steady state uses ~316 MiB and 0 swap).
    swapDevices = [
      {
        device = "/var/lib/swapfile";
        size = 2048;
      }
    ];

    networking = {
      hostName = "tailscale-home";
      domain = "calzone.zone";
      useDHCP = false;
      useNetworkd = true;
    };

    # Match the VirtIO NIC by name (en* covers both q35 enp6s18 and i440fx ens18).
    systemd.network = {
      enable = true;
      networks."10-vlan99" = {
        matchConfig.Name = "en*";
        address = [ (if isStaging then "192.168.99.29/24" else "192.168.99.20/24") ];
        routes = [ { Gateway = "192.168.99.1"; } ];
        dns = [
          "192.168.99.5"
          "192.168.99.204"
        ];
        domains = [ "calzone.zone" ];
      };
    };

    # Reuse Debian VM 103's SSH host keys, copied into /mnt/etc/ssh before
    # nixos-install. Existing known_hosts entries and Tailscale SSH keep working,
    # and sops-nix derives this host's age identity (&tailscale_home in .sops.yaml)
    # from the ed25519 key.
    services.openssh.hostKeys = [
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
      {
        type = "rsa";
        bits = 4096;
        path = "/etc/ssh/ssh_host_rsa_key";
      }
      {
        type = "ecdsa";
        path = "/etc/ssh/ssh_host_ecdsa_key";
      }
    ];

    # Subnet router (192.168.10.0/24, 192.168.99.0/24) + exit node + Tailscale SSH.
    # useRoutingFeatures = "both" enables IPv4/IPv6 forwarding and sets loose
    # reverse-path filtering so routed traffic across VLAN 10 and VLAN 99 is not
    # dropped by strict rp_filter. openFirewall opens UDP 41641 for direct peers.
    services.tailscale = {
      enable = true;
      useRoutingFeatures = "both";
      openFirewall = true;
      extraSetFlags = lib.optionals (!isStaging) [
        "--ssh"
        "--advertise-routes=192.168.10.0/24,192.168.99.0/24"
        "--advertise-exit-node"
        "--auto-update=false"
        "--update-check=false"
      ];
    };

    # Alert via Discord if the Tailscale daemon fails.
    systemd.services.tailscaled.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

    environment.systemPackages = [ pkgs.ethtool ];

    # Tailscale-recommended UDP GRO forwarding optimization for Linux subnet
    # routers and exit nodes (https://tailscale.com/kb/1320/performance-best-practices).
    systemd.services.tailscale-gro-forwarding = {
      description = "Enable UDP GRO forwarding on default network interface for Tailscale";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        dev="$(${pkgs.iproute2}/bin/ip -o route show default | ${pkgs.gawk}/bin/awk 'NR==1 {print $5}')"
        if [[ -z "$dev" ]]; then
          echo "No default route interface found" >&2
          exit 1
        fi
        ${pkgs.ethtool}/bin/ethtool -K "$dev" rx-udp-gro-forwarding on rx-gro-list off
      '';
    };

    # Encrypted host secrets (managed via `sops secrets/tailscale-home.yaml`).
    sops = {
      defaultSopsFile = ../../../secrets/tailscale-home.yaml;
      secrets = {
        discord_webhook_url = { };
        nut_observer_password = { };
      };
    };

    homelab.alerts = {
      enable = true;
      discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
    };

    # Native node_exporter on :9100 (VLAN 99 only) + syslog forwarding to Alloy/Loki on docker-01.
    homelab.monitoring = {
      enable = true;
      enableSyslogForwarding = true;
      syslogTarget = "192.168.99.41:1514";
    };

    homelab.ups = {
      enable = true;
      monitorSystem = "rack-ups@192.168.99.204:3493";
      user = "observer";
      passwordFile = config.sops.secrets.nut_observer_password.path;
      dryRunShutdown = isStaging;
    };
  };
}
