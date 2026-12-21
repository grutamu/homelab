{
  config,
  ...
}:
{
  imports = [
    ./disko.nix
    ../../modules/amp
  ];

  networking = {
    hostName = "games";
    domain = "calzone.zone";
    useDHCP = false;
    useNetworkd = true;
  };

  # Match the VirtIO NIC by name (not Type=ether, which also matches Docker veths).
  systemd.network = {
    enable = true;
    networks."10-vlan99" = {
      matchConfig.Name = "en*";
      address = [ "192.168.99.30/24" ];
      routes = [ { Gateway = "192.168.99.1"; } ];
      dns = [
        "192.168.99.5"
        "192.168.99.204"
      ];
      domains = [ "calzone.zone" ];
    };
  };

  # Explicit SSH host keys (sops-nix derives &games in .sops.yaml from the ed25519 key).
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

  # Tailscale provides 100.109.158.28 (preserved from legacy Debian VM 104),
  # which games.calzone.zone resolves to directly.
  services.tailscale = {
    enable = true;
    openFirewall = true;
    extraSetFlags = [
      "--ssh"
      "--auto-update=false"
      "--update-check=false"
    ];
  };

  systemd.services.tailscaled.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

  homelab.amp = {
    enable = true;
    domain = "games.calzone.zone";
    cloudflareEnvFile = config.sops.templates."acme-cloudflare.env".path;
    gameTCPPorts = [
      2223
      2224
      25565
    ];
    gameUDPPorts = [
      25565
    ];
  };

  # Compressed RAM swap + 4 GiB disk swapfile overflow for game server spikes
  # and local nixos-rebuild safety.
  zramSwap = {
    enable = true;
    memoryPercent = 25;
  };
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 4096;
      priority = 1;
    }
  ];

  # Encrypted host secrets (managed via `sops secrets/games.yaml`).
  sops = {
    defaultSopsFile = ../../../secrets/games.yaml;
    secrets = {
      discord_webhook_url = { };
      nut_observer_password = { };
      cloudflare_dns_api_token = { };
    };

    templates."acme-cloudflare.env" = {
      mode = "0400";
      content = ''
        CLOUDFLARE_DNS_API_TOKEN=${config.sops.placeholder.cloudflare_dns_api_token}
      '';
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
  };

  homelab.autoUpgrade = {
    enable = true;
    dates = "Wed *-*-* 04:30:00";
    allowReboot = true;
  };
}
