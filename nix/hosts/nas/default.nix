{ config, ... }:
{
  imports = [
    ./disko.nix
    ../../modules/storage
  ];

  networking = {
    hostName = "nas";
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

  # Encrypted host secrets (managed via `sops secrets/nas.yaml`).
  sops = {
    defaultSopsFile = ../../../secrets/nas.yaml;
    secrets = {
      discord_webhook_url = { };
      smb_passdb_hashes = { };
      nut_observer_password = { };
      chame_s3_access_key = { };
      chame_s3_secret_key = { };
      b2_account = { };
      b2_key = { };
      b2_bucket = { };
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

        [b2-backup]
        type = alias
        remote = b2:${config.sops.placeholder.b2_bucket}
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
    enableSystemdCollector = true;
    enableSyslogForwarding = true;
    syslogTarget = "192.168.99.41:1514";
  };

  homelab.ups = {
    enable = true;
    monitorSystem = "rack-ups@192.168.99.204:3493";
    user = "observer";
    passwordFile = config.sops.secrets.nut_observer_password.path;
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
      # 16 GiB VM sharing RAM with XFS/mergerfs media pool, SnapRAID, rclone, and nfsd:
      # pin ARC between 4 GiB and 10 GiB so media-pool page cache stops starving ARC
      # while keeping 6 GiB headroom for Linux page cache and services.
      arcMinBytes = 4 * 1024 * 1024 * 1024;
      arcMaxBytes = 10 * 1024 * 1024 * 1024;
    };

    mediaPool.enable = true;

    shares = {
      enable = true;
      netbiosName = "TRUENAS";
      # Preserves Samba domain SID + NT hashes for veeam & zbardwell.
      serverSid = "S-1-5-21-2728744178-3158947216-3020444329";
      smbPassdbFile = config.sops.secrets.smb_passdb_hashes.path;
      # Plex on edge-01: media libraries, read-only.
      edgeIp = "192.168.30.10";
    };

    snapshots.enable = true;

    # Textfile metrics behind the nas · Media pool dashboard and the
    # pool/role columns on nas · Disks & SMART.
    metrics.enable = true;

    backups = {
      enable = true;
      rcloneConfigFile = config.sops.templates."rclone.conf".path;
    };
  };

  # Runs Wednesday 04:45 — clear of daily 00:00/02:00 ChaMe syncs and Sunday
  # Backblaze B2 backups. Never auto-reboot the storage/NFS host unattended:
  # userspace updates switch live, and kernel updates apply on manual reboot.
  homelab.autoUpgrade = {
    enable = true;
    dates = "Wed *-*-* 04:45:00";
    allowReboot = false;
  };
}
