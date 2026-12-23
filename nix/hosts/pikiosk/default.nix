# Raspberry Pi Zero 2 W photo kiosk (100.86.212.93 over Tailscale).
#
# 414 MB of RAM, so it never evaluates or builds anything: `make deploy-pikiosk`
# builds elsewhere and copies the result over. No homelab.autoUpgrade for the
# same reason.
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./hardware.nix
    ../../modules/pikiosk
  ];

  homelab.platform = "raspberry-pi";

  # ── Network ───────────────────────────────────────────────────────────────
  networking = {
    hostName = "pikiosk";
    domain = "calzone.zone";
    useDHCP = false;
    useNetworkd = true;
    # wlan0 and eth0: the dashboard and the recovery script use these names.
    usePredictableInterfaceNames = false;
    wireless = {
      enable = true;
      interfaces = [ "wlan0" ];
      extraConfig = "country=US";
      extraConfigFiles = [ config.sops.templates.wifi.path ];
      userControlled = true; # wpa_cli, for the recovery script
    };
  };

  systemd.network = {
    enable = true;
    wait-online.anyInterface = true;
    networks = {
      # Plug a cable into the USB adapter and it takes over from wifi.
      "10-wired" = {
        matchConfig.Name = "eth0";
        networkConfig.DHCP = "ipv4";
        dhcpV4Config = {
          ClientIdentifier = "mac";
          RouteMetric = 100;
        };
        linkConfig.RequiredForOnline = "no";
      };
      "20-wifi" = {
        matchConfig.Name = "wlan0";
        networkConfig.DHCP = "ipv4";
        dhcpV4Config = {
          ClientIdentifier = "mac";
          RouteMetric = 600;
        };
      };
    };
  };

  environment.systemPackages = [ pkgs.iw ];

  # /var/lib/tailscale comes from the DietPi install, which keeps
  # 100.86.212.93: the Prometheus target and dashboard hardcode it.
  services.tailscale = {
    enable = true;
    openFirewall = true;
    extraSetFlags = [
      "--ssh"
      # Reach Immich and Home Assistant through the home subnet router, so the
      # kiosk also works away from home.
      "--accept-routes"
      "--auto-update=false"
      "--update-check=false"
    ];
  };

  services.openssh.hostKeys = [
    {
      type = "ed25519";
      path = "/etc/ssh/ssh_host_ed25519_key";
    }
  ];

  # ── Kiosk ─────────────────────────────────────────────────────────────────
  homelab.pikiosk = {
    enable = true;
    frameConfigFile = config.sops.templates."pikiosk-frame.yaml".path;
    frameEnvFile = config.sops.templates.pikiosk-frame-env.path;
    mqttConfigDir = "/run/secrets/rendered";
  };

  sops = {
    defaultSopsFile = ../../../secrets/pikiosk.yaml;
    secrets = {
      wifi_network = { }; # a wpa_supplicant network={...} block
      immich_url = { };
      immich_api_key = { };
      immich_albums = { }; # YAML list items, one "  - <album ID>" per line
      mqtt_host = { };
      mqtt_port = { };
      mqtt_user = { };
      mqtt_pass = { };
    };
    templates =
      let
        inherit (config.sops) placeholder;
        mosquitto = {
          content = ''
            -h ${placeholder.mqtt_host}
            -p ${placeholder.mqtt_port}
            -u ${placeholder.mqtt_user}
            -P ${placeholder.mqtt_pass}
          '';
          restartUnits = [ "pikiosk-mqtt.service" ];
        };
      in
      {
        wifi = {
          content = placeholder.wifi_network;
          owner = "wpa_supplicant";
          restartUnits = [ "wpa_supplicant-wlan0.service" ];
        };
        # The mosquitto clients look for option files with exactly these names.
        mosquitto_pub = mosquitto;
        mosquitto_sub = mosquitto;
        pikiosk-frame-env = {
          content = ''
            KIOSK_IMMICH_URL=${placeholder.immich_url}
            KIOSK_IMMICH_API_KEY=${placeholder.immich_api_key}
          '';
          owner = "pikiosk";
          restartUnits = [ "pikiosk-player.service" ];
        };
        "pikiosk-frame.yaml" = {
          content = ''
            duration: 60
            layout: splitview
            show_time: true
            time_format: 12
            show_am_pm: true
            show_date: true
            date_format: YYYY/MM/DD
            show_album_name: true
            show_image_date: true
            image_date_format: YYYY-MM-DD
            show_image_location: true
            show_archived: false
            albums:
            ${placeholder.immich_albums}
          '';
          owner = "pikiosk";
          restartUnits = [ "pikiosk-player.service" ];
        };
      };
  };

  # ── Monitoring ────────────────────────────────────────────────────────────
  homelab.monitoring = {
    enable = true;
    enableSyslogForwarding = true;
  };
  # The systemd collector alone takes 0.7 s of CPU here, four times a minute.
  services.prometheus.exporters.node.enabledCollectors = lib.mkForce [ ];
  # The journal already keeps logs locally; don't write them to the card twice.
  services.rsyslogd.defaultConfig = "";
  services.journald.settings.Journal.SystemMaxUse = "100M";
}
