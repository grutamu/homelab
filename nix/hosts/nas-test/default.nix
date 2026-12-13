{ config, pkgs, ... }:
{
  imports = [
    ./disko.nix
    ../../modules/storage
  ];

  networking = {
    hostName = "nas-test";
    domain = "calzone.zone";
    hostId = "c4120a99";
    useDHCP = false;
    useNetworkd = true;
  };

  systemd.network = {
    enable = true;
    networks."10-vlan99" = {
      matchConfig.Type = "ether";
      address = [ "192.168.99.19/24" ];
      routes = [ { Gateway = "192.168.99.1"; } ];
      dns = [ "192.168.99.5" ];
      domains = [ "calzone.zone" ];
    };
  };

  # Test VM exercises the full sops-nix decryption & template pipeline using
  # disposable credentials so production secrets/buckets are never touched.
  sops = {
    defaultSopsFile = ../../../secrets/nas-test.yaml;
    secrets = {
      discord_webhook_url = { };
      smb_veeam_password = { };
      smb_zbardwell_password = { };
      nut_observer_password = { };
      test_rclone_token = { };
    };

    templates."rclone.conf" = {
      mode = "0400";
      content = ''
        # Rendered via sops-nix (${config.sops.placeholder.test_rclone_token})
        [localtest]
        type = local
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
    # Virtual QEMU disks have no SMART sensors; verified on config eval.
    enableSmartctlExporter = false;
  };

  homelab.storage = {
    zfs = {
      enable = true;
      pools = [
        "hdd-pool"
        "ssd-pool"
      ];
      devNodes = "/dev/disk/by-partuuid";
      enableSmartd = false;
    };

    shares = {
      enable = true;
      netbiosName = "NASTEST";
      smbVeeamPasswordFile = config.sops.secrets.smb_veeam_password.path;
      smbZbardwellPasswordFile = config.sops.secrets.smb_zbardwell_password.path;
    };

    snapshots.enable = true;

    # Exercise all 4 rclone systemd units against local destinations instead of live B2/ChaMe.
    backups = {
      enable = true;
      rcloneConfigFile = config.sops.templates."rclone.conf".path;
      targets = {
        ssdChame = "localtest:/var/tmp/rclone-test/chame-ssd";
        hddChame = "localtest:/var/tmp/rclone-test/chame-hdd";
        ssdB2 = "localtest:/var/tmp/rclone-test/b2-ssd";
        hddB2 = "localtest:/var/tmp/rclone-test/b2-hdd";
      };
    };

    # Safe dry-run NUT client verifying connectivity to rack-ups without risking shutdown.
    ups = {
      enable = true;
      monitorSystem = "rack-ups@192.168.99.204:3493";
      user = "observer";
      passwordFile = config.sops.secrets.nut_observer_password.path;
      dryRunShutdown = true;
    };

    # Scrutiny collector enabled to verify timer/unit wiring (virtual disks have no SMART).
    scrutiny = {
      enable = true;
      apiEndpoint = "http://127.0.0.1:8080";
    };
  };

  # Only needed on nas-test to host the local mock Discord webhook receiver during tests.
  environment.systemPackages = [ pkgs.python3 ];
}
