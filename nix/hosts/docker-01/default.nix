{ config, ... }:
let
  repoDir = "/root/homelab";
in
{
  imports = [
    ./disko.nix
    ../../modules/docker
  ];

  networking = {
    hostName = "docker-01";
    domain = "calzone.zone";
    useDHCP = false;
    useNetworkd = true;
  };

  # Match the VirtIO NIC by name, NOT `Type = "ether"` like nas: every
  # Docker veth is also Type=ether and would be handed this static address.
  # en* covers both q35 (enp6s18) and i440fx (ens18) naming.
  systemd.network = {
    enable = true;
    networks."10-vlan99" = {
      matchConfig.Name = "en*";
      address = [ "192.168.99.41/24" ];
      routes = [ { Gateway = "192.168.99.1"; } ];
      dns = [ "192.168.99.5" ];
      domains = [ "calzone.zone" ];
    };
  };

  # Explicit SSH host keys (sops-nix derives &docker_01 in .sops.yaml from the ed25519 key).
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

  # Encrypted host secrets (managed via `sops secrets/docker-01.yaml`).
  sops = {
    defaultSopsFile = ../../../secrets/docker-01.yaml;
    secrets = {
      discord_webhook_url = { };
      nut_observer_password = { };
      op_connect_token = { };

      # Bind-mounted by the 1password stack as /run/secrets/onepassword_credentials_json.
      # Connect runs as a non-root user inside its containers, so the file must
      # be world-readable.
      onepassword_credentials_json = {
        mode = "0444";
      };

      # Private half of the read-only key in nix/modules/common/ro-ssh.nix. In its
      # own file so it can be replaced with only the public keys in .sops.yaml
      # (docs/runbooks/local-llm-ops.md).
      aiops_ro_ssh_key = {
        sopsFile = ../../../secrets/docker-01-aiops.yaml;
        restartUnits = [ "homelab-aiops-ro-key.service" ];
      };
    };

    templates."op-connect.env" = {
      mode = "0400";
      content = ''
        OP_CONNECT_HOST=http://localhost:7070
        OP_CONNECT_TOKEN=${config.sops.placeholder.op_connect_token}
      '';
    };
  };

  # Lets the ai-ops container run the fixed list of read-only checks on the LAN hosts.
  homelab.readOnlySsh.aiopsPrivateKeyFile = config.sops.secrets.aiops_ro_ssh_key.path;

  homelab.alerts = {
    enable = true;
    discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
  };

  # Native node_exporter on :9100. Logs need no syslog forwarding: Alloy runs
  # on this host and reads the journal directly.
  homelab.monitoring.enable = true;

  homelab.ups = {
    enable = true;
    monitorSystem = "rack-ups@192.168.99.204:3493";
    user = "observer";
    passwordFile = config.sops.secrets.nut_observer_password.path;
  };

  homelab.docker = {
    enable = true;
    dataDir = "/docker-data";

    # Host TCP ports reachable from Docker bridge networks (br-*, docker0):
    #   - 9100: Prometheus (on `proxy`) scrapes native node_exporter via host-gateway
    #   - 80, 443: same-bridge hairpin (Traefik OIDC plugin -> auth.calzone.zone,
    #     blackbox_exporter -> https://*.calzone.zone) skips Docker's PREROUTING
    #     DNAT (`iifname != br-*`) and hits docker-proxy on INPUT.
    containerHostPorts = [
      80
      443
      9100
    ];

    intelGpu.enable = true;

    deploy = {
      enable = true;
      inherit repoDir;
      opConnectEnvFile = config.sops.templates."op-connect.env".path;
    };

    authflairKeyMetrics.enable = true;
  };

  # dockerd live-restore keeps containers running across userspace-only bumps;
  # kernel/initrd updates reboot only inside the 04:00–05:30 maintenance window.
  homelab.autoUpgrade = {
    enable = true;
    dates = "Wed *-*-* 05:00:00";
    allowReboot = true;
  };
}
