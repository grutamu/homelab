{ config, lib, ... }:
let
  # The only two hosts that start connections to this one, besides its visitors.
  dockerIp = "192.168.99.41";
  tailscaleRouterIp = "192.168.99.20";
in
{
  # Runs the apps that strangers can reach (docker/edge/), on a network of its
  # own. Treat it as the host most likely to be broken into: it holds no
  # credentials for anything else, and nothing internal should depend on it.
  imports = [
    ./alarm.nix
    ./disko.nix
    ./firewall.nix
    ./stack.nix
    ../../modules/docker
  ];

  networking = {
    hostName = "edge-01";
    domain = "calzone.zone";
    useDHCP = false;
    useNetworkd = true;
  };

  # Match the VirtIO NIC by name (not Type=ether, which also matches Docker veths).
  systemd.network = {
    enable = true;
    networks."10-dmz" = {
      matchConfig.Name = "en*";
      address = [ "192.168.30.10/24" ];
      routes = [ { Gateway = "192.168.30.1"; } ];
      # Public resolvers on purpose: this network cannot reach AdGuard, so
      # internal names do not resolve here. Use addresses for the few it needs.
      dns = [
        "1.1.1.1"
        "9.9.9.9"
      ];
      # IPv4 only. An IPv6 address would be a second way around the IPv4 rules.
      networkConfig = {
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
    };
  };

  # Explicit SSH host keys (sops-nix derives &edge_01 in .sops.yaml from the ed25519 key).
  services.openssh = {
    openFirewall = false; # see extraInputRules below
    hostKeys = [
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
  };

  # base.nix turns Tailscale on everywhere. Here it would be a tunnel straight
  # past the network rules. Admin access goes through tailscale-home instead.
  services.tailscale.enable = false;

  networking.firewall = {
    # Drops tailscale0 from the shared list. `lo` has to stay: containers get
    # their DNS through it.
    trustedInterfaces = lib.mkForce [ "lo" ];
    allowedTCPPorts = lib.mkForce [ ];
    # The Proxmox firewall narrows this to the admin devices themselves.
    extraInputRules = ''
      ip saddr { 192.168.1.0/24, 192.168.10.0/24, ${tailscaleRouterIp} } tcp dport 22 accept
    '';
  };

  # Encrypted host secrets (managed via `sops secrets/edge-01.yaml`). Keep this
  # list short: whoever breaks into this host can read all of it.
  sops = {
    defaultSopsFile = ../../../secrets/edge-01.yaml;
    secrets = {
      # A webhook of its own, so it can be revoked without silencing other hosts.
      discord_webhook_url = { };

      # Mounted into the cloudflared container, which runs as uid 65532.
      tunnel_token.uid = 65532;
    };
  };

  homelab.alerts = {
    enable = true;
    discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
  };

  # Native node_exporter on :9100 (docker-01 only) + syslog forwarding to Alloy/Loki.
  homelab.monitoring = {
    enable = true;
    allowedSubnet = "${dockerIp}/32";
    enableSyslogForwarding = true;
    syslogTarget = "${dockerIp}:1514";
  };

  # No homelab.docker.deploy (1Password Connect) and no homelab.ups (NUT): both
  # would need a password and a way into the server network.
  homelab.docker = {
    enable = true;
    dataDir = "/docker-data";
  };

  # engine.nix's 8 GiB is sized for docker-01; this OS disk is 40 GiB.
  swapDevices = lib.mkForce [
    {
      device = "/var/lib/swapfile";
      size = 4 * 1024;
    }
  ];

  # After docker-01 (05:00) and inside the shared 04:00–05:30 reboot window.
  homelab.autoUpgrade = {
    enable = true;
    dates = "Wed *-*-* 05:10:00";
    allowReboot = true;
  };
}
