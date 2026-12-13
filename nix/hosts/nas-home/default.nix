{ config, ... }:
{
  imports = [
    ./disko.nix
    ../../modules/storage
  ];

  networking = {
    hostName = "nas-home";
    domain = "calzone.zone";
    # Required by OpenZFS on NixOS to prevent accidental dual-import of pools.
    hostId = "c4120a01";
    useDHCP = false;
    useNetworkd = true;
  };

  # Match single VirtIO NIC by type so q35 vs i440fx PCIe naming (enp6s18 vs ens18) never breaks boot.
  systemd.network = {
    enable = true;
    networks."10-vlan99" = {
      matchConfig.Type = "ether";
      address = [ "192.168.99.10/24" ];
      routes = [ { Gateway = "192.168.99.1"; } ];
      dns = [ "192.168.99.5" ];
      domains = [ "calzone.zone" ];
    };
  };

  # Encrypted host secrets (managed via `sops secrets/nas-home.yaml`).
  sops = {
    defaultSopsFile = ../../../secrets/nas-home.yaml;
    secrets = {
      discord_webhook_url = { };
      smb_veeam_password = { };
      smb_zbardwell_password = { };
      nut_observer_password = { };
      chame_s3_access_key = { };
      chame_s3_secret_key = { };
      b2_account = { };
      b2_key = { };
    };

    templates."rclone.conf" = {
      mode = "0400";
      content = ''
        # Offsite ChaMe NAS (Tailscale peer `nas-01` at 100.126.242.19)
        [chame]
        type = s3
        provider = Other
        access_key_id = ${config.sops.placeholder.chame_s3_access_key}
        secret_access_key = ${config.sops.placeholder.chame_s3_secret_key}
        endpoint = http://100.126.242.19:9000/

        [b2]
        type = b2
        account = ${config.sops.placeholder.b2_account}
        key = ${config.sops.placeholder.b2_key}
      '';
    };
  };

  homelab.alerts = {
    enable = true;
    discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
  };

  homelab.monitoring = {
    enable = true;
    enableZfsExporter = true;
    enableSmartctlExporter = true;
  };

  homelab.storage = {
    zfs = {
      enable = true;
      pools = [
        "hdd-pool"
        "ssd-pool"
      ];
      devNodes = "/dev/disk/by-partuuid";
      enableSmartd = true;
    };

    shares = {
      enable = true;
      netbiosName = "TRUENAS";
      smbVeeamPasswordFile = config.sops.secrets.smb_veeam_password.path;
      smbZbardwellPasswordFile = config.sops.secrets.smb_zbardwell_password.path;
    };

    snapshots.enable = true;

    backups = {
      enable = true;
      rcloneConfigFile = config.sops.templates."rclone.conf".path;
    };

    ups = {
      enable = true;
      monitorSystem = "rack-ups@192.168.99.204:3493";
      user = "observer";
      passwordFile = config.sops.secrets.nut_observer_password.path;
    };

    scrutiny = {
      enable = true;
      # Update once scrutiny-web is deployed on docker-01.
      apiEndpoint = "http://192.168.99.41:8080";
    };
  };
}
