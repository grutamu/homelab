# Photo kiosk: shows Immich photos (or a YouTube stream) straight on the
# display, with Home Assistant control over MQTT, Grafana metrics and wifi
# recovery. Hardware specifics live in nix/hosts/pikiosk.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.pikiosk;

  stateDir = "/var/lib/pikiosk";
  counterDir = "/var/lib/node_exporter";
  textfileDir = "${counterDir}/textfile_collector";
  netwatchDir = "/var/lib/pikiosk-netwatch";
  offFlag = "/run/pikiosk-display-off";

  frame = pkgs.buildGoModule {
    pname = "pikiosk-frame";
    version = "1.0.0";
    src = ./frame;
    vendorHash = null; # vendor/ is committed, so that Renovate can update it
    env.CGO_ENABLED = 0;
    ldflags = [
      "-s"
      "-w"
    ];
    meta.mainProgram = "pikiosk-frame";
  };

  # The scripts handle failing commands themselves, so no errexit.
  script =
    name: runtimeInputs: env:
    pkgs.writeShellApplication {
      name = "pikiosk-${name}";
      inherit runtimeInputs;
      runtimeEnv = env;
      bashOptions = [ "nounset" ];
      text = builtins.readFile (./scripts + "/${name}.sh");
    };

  mqttEnv.XDG_CONFIG_HOME = cfg.mqttConfigDir;

  player = script "player" [ pkgs.coreutils cfg.mpvPackage frame ] {
    STATE_DIR = stateDir;
    FRAME_CONFIG = cfg.frameConfigFile;
    FRAME_ENV = cfg.frameEnvFile;
    MPV_ARGS = toString cfg.mpvArgs;
  };
  display = script "display" [ pkgs.coreutils pkgs.mosquitto config.systemd.package ] (
    mqttEnv
    // {
      CONNECTOR = cfg.connector;
      OFF_FLAG = offFlag;
      ON_HOUR = toString cfg.onHour;
      OFF_HOUR = toString cfg.offHour;
    }
  );
  mqtt = script "mqtt" [
    pkgs.coreutils
    pkgs.jq
    pkgs.mosquitto
    config.systemd.package
    display
  ] (mqttEnv // { STATE_DIR = stateDir; });
  metrics =
    script "metrics"
      (
        with pkgs;
        [
          coreutils
          gawk
          gnugrep
          gnused
          iw
          procps
        ]
        ++ cfg.metricsPackages
      )
      {
        STATE_DIR = stateDir;
        COUNTER_DIR = counterDir;
        TEXTFILE_DIR = textfileDir;
        SD_DEV = "mmcblk0";
        OFF_FLAG = offFlag;
      };
  netwatch =
    script "netwatch"
      (with pkgs; [
        coreutils
        curl
        gawk
        gnugrep
        gnused
        iproute2
        iputils
        iw
        kmod
        wpa_supplicant
        config.systemd.package
      ])
      {
        FRAME_ENV = cfg.frameEnvFile;
        NETWATCH_DIR = netwatchDir;
        TEXTFILE_DIR = textfileDir;
      };

  # Runs every minute, so keep systemd's "Starting"/"Finished" lines out of the
  # journal. The script's own output is logged at notice and still gets through.
  quiet = {
    Type = "oneshot";
    SyslogLevel = "notice";
    LogLevelMax = "notice";
  };
in
{
  options.homelab.pikiosk = {
    enable = lib.mkEnableOption "the photo kiosk";

    frameConfigFile = lib.mkOption {
      type = lib.types.str;
      description = "pikiosk-frame settings (immich-kiosk's config.yaml format).";
    };
    frameEnvFile = lib.mkOption {
      type = lib.types.str;
      description = "File with KIOSK_IMMICH_URL and KIOSK_IMMICH_API_KEY.";
    };
    mqttConfigDir = lib.mkOption {
      type = lib.types.str;
      description = "Directory with mosquitto_pub and mosquitto_sub option files (broker and login).";
    };
    framePackage = lib.mkOption {
      type = lib.types.package;
      default = frame;
      readOnly = true;
      description = "pikiosk-frame, exposed so CI can build and test it.";
    };
    mpvPackage = lib.mkPackageOption pkgs "mpv" { };
    mpvArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "mpv options for YouTube mode.";
      default = [
        "--no-config"
        # Scale on the GPU. With --vo=drm the CPU does it, which takes 265 % of a
        # core at 720p and overheats the Pi.
        "--vo=gpu"
        "--gpu-context=drm"
        "--profile=fast"
        # Video on the primary plane, mpv's own drawing above it. The other way
        # round is mpv's default, and the Pi rejects every frame: a black screen
        # that looks fine from the outside, with mpv decoding away.
        "--drm-drmprime-video-plane=primary"
        "--drm-draw-plane=overlay"
        "--no-terminal"
        # Software decoding pegs the CPU at 720p and used to take the Pi down.
        # v4l2m2m needs an ffmpeg with the Raspberry Pi patches.
        "--hwdec=v4l2m2m,v4l2m2m-copy"
        "--cache=yes"
        "--demuxer-max-bytes=30MiB"
        "--demuxer-max-back-bytes=5MiB"
      ];
    };
    connector = lib.mkOption {
      type = lib.types.str;
      default = "HDMI-A-1";
      description = "DRM connector the panel is on.";
    };
    onHour = lib.mkOption {
      type = lib.types.ints.between 0 23;
      default = 7;
      description = "Hour the display turns on.";
    };
    offHour = lib.mkOption {
      type = lib.types.ints.between 0 23;
      default = 22;
      description = "Hour the display turns off. Must be later than onHour.";
    };
    netwatch.enable = lib.mkEnableOption "wifi recovery (reboots the box as a last resort)" // {
      default = true;
    };
    metricsPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Extra packages for the metrics script (vcgencmd).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.onHour < cfg.offHour;
        message = "homelab.pikiosk.onHour must be before offHour.";
      }
    ];

    environment.systemPackages = [ display ];
    hardware.graphics.enable = true; # Mesa, for mpv

    users.groups.pikiosk = { };
    users.users.pikiosk = {
      isSystemUser = true;
      group = "pikiosk";
      extraGroups = [
        "audio"
        "render"
        "video"
      ];
    };

    systemd.tmpfiles.rules = [
      "d ${stateDir} 0755 root root -"
      "d ${netwatchDir} 0755 root root -"
      "d ${textfileDir} 0755 root root -"
    ];

    services.prometheus.exporters.node.extraFlags = [
      "--collector.textfile.directory=${textfileDir}"
    ];

    systemd.services = {
      # The player owns the display, so no login prompt behind it.
      "getty@tty1".enable = false;
      "autovt@tty1".enable = false;

      pikiosk-player = {
        description = "Photos or YouTube on the kiosk display";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        unitConfig.ConditionPathExists = "!${offFlag}";
        serviceConfig = {
          ExecStart = lib.getExe player;
          User = "pikiosk";
          Group = "pikiosk";
          CacheDirectory = "pikiosk";
          Environment = "HOME=/var/cache/pikiosk";
          Restart = "always";
          RestartSec = 5;
          TimeoutStopSec = 10;
          # A leak must cost us the player, not the whole box.
          MemoryMax = "320M";
          OOMScoreAdjust = 500;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
        };
      };

      pikiosk-schedule = {
        description = "Turn the kiosk display on or off for the time of day";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe display} schedule";
        };
      };

      pikiosk-mqtt = {
        description = "Home Assistant control of the kiosk";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          ExecStart = lib.getExe mqtt;
          # A clean disconnect does not send the last will.
          ExecStopPost = "-${lib.getExe' pkgs.mosquitto "mosquitto_pub"} -r -t pikiosk/display/availability -m offline";
          Environment = "XDG_CONFIG_HOME=${cfg.mqttConfigDir}";
          Restart = "always";
          RestartSec = 5;
          TimeoutStopSec = 5;
        };
      };

      pikiosk-metrics = {
        description = "Write kiosk metrics";
        serviceConfig = quiet // {
          ExecStart = lib.getExe metrics;
          TimeoutStartSec = 50;
        };
      };

      pikiosk-netwatch = lib.mkIf cfg.netwatch.enable {
        description = "Recover the kiosk's wifi";
        unitConfig.FailureAction = "reboot-force";
        serviceConfig = quiet // {
          # Only a hang on a dead wifi bus may fail this unit, since then nothing
          # short of a reboot helps. A script error must not reboot the box.
          ExecStart = lib.getExe netwatch;
          SuccessExitStatus = "1 2 126 127";
          TimeoutStartSec = 180;
          TimeoutStopSec = 30;
        };
      };
    };

    systemd.timers = {
      # Only at the switching hours and at boot, so that turning the display on
      # or off from Home Assistant holds until the next one.
      pikiosk-schedule = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnCalendar = [
            "*-*-* ${toString cfg.onHour}:00:00"
            "*-*-* ${toString cfg.offHour}:00:00"
          ];
          AccuracySec = "1s";
        };
      };
      pikiosk-metrics = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1min";
          AccuracySec = "1s";
        };
      };
      pikiosk-netwatch = lib.mkIf cfg.netwatch.enable {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "1min";
          AccuracySec = "1s";
        };
      };
    };
  };
}
