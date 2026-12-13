{ config, ... }:
let
  # Phase 1 zero-downtime staging toggle (same pattern as nas-home):
  #   true  -> temporary IP 192.168.99.49 and UPS shutdown in dry-run mode.
  #            Ubuntu docker01 (VM 102) keeps 192.168.99.41, the Arc A310 and
  #            every stack. Never start production stacks here: Syncthing,
  #            cloudflared, the GitHub runner, Frigate and Backrest cannot run
  #            on two hosts at once (docs/docker-01-cutover-plan.md, section 1).
  #   false -> production: takes over 192.168.99.41 and arms UPS shutdown. The
  #            GPU, 16 GiB RAM and on_boot come from OpenTofu
  #            (docker_01_attach_gpu), not from here.
  isStaging = true;

  repoDir = "/root/homelab-docker";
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

  # Match the VirtIO NIC by name, NOT `Type = "ether"` like nas-home: every
  # Docker veth is also Type=ether and would be handed this static address.
  # en* covers both q35 (enp6s18) and i440fx (ens18) naming.
  systemd.network = {
    enable = true;
    networks."10-vlan99" = {
      matchConfig.Name = "en*";
      address = [ (if isStaging then "192.168.99.49/24" else "192.168.99.41/24") ];
      routes = [ { Gateway = "192.168.99.1"; } ];
      dns = [ "192.168.99.5" ];
      domains = [ "calzone.zone" ];
    };
  };

  # Reuse Ubuntu docker01's SSH host keys, copied into /mnt/etc/ssh before
  # nixos-install. Existing known_hosts entries (and Tailscale SSH, which
  # serves these same keys) keep working, and sops-nix derives this host's age
  # identity (&docker_01 in .sops.yaml) from the ed25519 key.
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
      github_deploy_key = { };

      # Bind-mounted by the 1password stack as ./1password-credentials.json.
      # Connect runs as a non-root user inside its containers, so the file must
      # be world-readable (Ubuntu had it 0644 under a 0700 /root). sops-nix
      # creates the parent directory, so the checkout is restored *into* it.
      onepassword_credentials_json = {
        path = "${repoDir}/1password/1password-credentials.json";
        mode = "0444";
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

  homelab.alerts = {
    enable = true;
    discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
  };

  # Native node_exporter on :9100, replacing homelab-docker's node-exporter
  # container. Logs need no syslog forwarding: Alloy runs on this host and
  # reads the journal directly.
  homelab.monitoring.enable = true;

  # Ubuntu docker01 never had a NUT client.
  homelab.ups = {
    enable = true;
    monitorSystem = "rack-ups@192.168.99.204:3493";
    user = "observer";
    passwordFile = config.sops.secrets.nut_observer_password.path;
    dryRunShutdown = isStaging;
  };

  homelab.docker = {
    enable = true;
    dataDir = "/docker-data";

    # Prometheus (on the `proxy` network) scrapes node-exporter:host-gateway:9100.
    containerHostPorts = [ 9100 ];

    intelGpu.enable = true;

    deploy = {
      enable = true;
      inherit repoDir;
      opConnectEnvFile = config.sops.templates."op-connect.env".path;
      githubDeployKeyFile = config.sops.secrets.github_deploy_key.path;
    };
  };
}
