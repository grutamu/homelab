{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.amp;
  ampinstmgr = pkgs.callPackage ./ampinstmgr.nix { };
  nodeExporterEnabled = config.services.prometheus.exporters.node.enable;

  ampRuntimePath = with pkgs; [
    ampinstmgr
    bash
    bzip2
    coreutils
    curl
    docker
    findutils
    gawk
    git
    gnugrep
    gnused
    gnutar
    gzip
    iproute2
    numactl
    procps
    socat
    tmux
    unzip
    util-linux
    wget
    which
    xz
  ];
in
{
  options.homelab.amp = {
    enable = lib.mkEnableOption "CubeCoders AMP game server manager (Docker-backed instances)";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/home/amp";
      description = "Home/state directory for the amp user and .ampdata instances.";
    };

    domain = lib.mkOption {
      type = lib.types.str;
      default = "games.calzone.zone";
      description = "Public/Tailscale domain served by nginx in front of ADS01 (:8080).";
    };

    acmeEmail = lib.mkOption {
      type = lib.types.str;
      default = "acme@calzone.zone";
      description = "ACME registration email for Let's Encrypt certificates.";
    };

    cloudflareEnvFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to env file containing CLOUDFLARE_DNS_API_TOKEN for ACME DNS-01.";
    };

    gameTCPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [
        2223
        2224
        25565
      ];
      description = "TCP game/SFTP ports opened on the LAN firewall (tailscale0 is already trusted).";
    };

    gameUDPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [
        25565
      ];
      description = "UDP game ports opened on the LAN firewall (tailscale0 is already trusted).";
    };
  };

  config = lib.mkIf cfg.enable {
    nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "ampinstmgr" ];

    # Both ampinstmgr and AMP's self-updated AMP_Linux_x86_64 binaries are
    # dynamically linked .NET single-file executables. nix-ld provides the
    # standard ELF interpreter (/lib64/ld-linux-x86-64.so.2) and runtime libs.
    programs.nix-ld = {
      enable = true;
      libraries = with pkgs; [
        curl
        icu
        krb5
        libcap
        openssl
        stdenv.cc.cc.lib
        zlib
        zstd
      ];
    };

    # AMP runs game server instances (e.g. Minecraft01) inside CubeCoders'
    # cubecoders/ampbase:* Docker images (--network=host), keeping game
    # runtimes isolated from the NixOS host.
    virtualisation.docker = {
      enable = true;
      logDriver = "json-file";
      storageDriver = "overlay2";

      daemon.settings = {
        features.containerd-snapshotter = false;
        live-restore = true;
        log-opts = {
          max-size = "10m";
          max-file = "3";
        };
      };

      # Prune dangling images, stopped containers, and build cache weekly
      # without --all so cached cubecoders/ampbase images stay warm for idle games.
      autoPrune = {
        enable = true;
        dates = "weekly";
        flags = [
          "--filter"
          "until=168h"
        ];
      };
    };

    systemd.services.docker = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = {
        RequiresMountsFor = cfg.dataDir;
        OnFailure = "homelab-notify-failure@%n.service";
      };
    };

    systemd.services.docker-prune.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

    # AMP runs as UID/GID 1000 (matching the original Debian VM and Docker container
    # permissions inside cubecoders/ampbase, and distinct from admin UID 1050).
    users.groups.amp.gid = 1000;
    users.users.amp = {
      isNormalUser = true;
      uid = 1000;
      group = "amp";
      home = cfg.dataDir;
      createHome = true;
      shell = pkgs.bash;
      linger = true;
      extraGroups = [
        "docker"
        "tty"
      ];
    };

    users.users.admin.extraGroups = [ "docker" ];

    # Satisfy hardcoded FHS paths referenced by AMP plugins (/opt/cubecoders/amp,
    # /bin/rm, /bin/false) and ensure /home/amp is owned by amp:amp.
    systemd.tmpfiles.rules = [
      "d /opt/cubecoders 0755 root root -"
      "L+ /opt/cubecoders/amp - - - - ${ampinstmgr}/opt/cubecoders/amp"
      "L+ /bin/rm - - - - ${pkgs.coreutils}/bin/rm"
      "L+ /bin/false - - - - ${pkgs.coreutils}/bin/false"
      "d ${cfg.dataDir} 0700 amp amp -"
    ];

    # Declarative ampinstmgr config. Firewall rules are managed declaratively
    # by NixOS nftables rather than ampinstmgr's iptables sync.
    environment.etc."ampinstmgr.conf".text = ''
      ampinstmgr.startonboot=amp
      ampinstmgr.updatefirewall=
      ampinstmgr.upnpsyncenabled=false
    '';

    systemd.services.ampinstmgr = {
      description = "AMP Instance Manager";
      after = [
        "network-online.target"
        "docker.service"
        "user@1000.service"
      ];
      wants = [
        "network-online.target"
        "docker.service"
        "user@1000.service"
      ];
      partOf = [ "docker.service" ];
      wantedBy = [ "multi-user.target" ];
      path = ampRuntimePath;
      environment = {
        HOME = cfg.dataDir;
        XDG_RUNTIME_DIR = "/run/user/1000";
      };
      unitConfig = {
        RequiresMountsFor = cfg.dataDir;
        OnFailure = "homelab-notify-failure@%n.service";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "amp";
        Group = "amp";
        ExecStart = "/opt/cubecoders/amp/ampinstmgr startboot true";
        ExecStop = "/opt/cubecoders/amp/ampinstmgr stopall";
        TimeoutStartSec = 180;
        TimeoutStopSec = 720;
      };
    };

    systemd.services.amptasks = {
      description = "AMP Instance Manager Pending Tasks";
      after = [
        "network-online.target"
        "ampinstmgr.service"
      ];
      wants = [ "network-online.target" ];
      path = ampRuntimePath;
      environment = {
        HOME = cfg.dataDir;
        XDG_RUNTIME_DIR = "/run/user/1000";
      };
      unitConfig = {
        RequiresMountsFor = cfg.dataDir;
        OnFailure = "homelab-notify-failure@%n.service";
      };
      serviceConfig = {
        Type = "oneshot";
        # Must stay 'none' so background instances started by a pending task
        # are not killed when this oneshot service exits.
        KillMode = "none";
        RemainAfterExit = false;
        User = "amp";
        Group = "amp";
        ExecStart = "/opt/cubecoders/amp/ampinstmgr ProcessPendingTasks";
        TimeoutSec = 60;
      };
    };

    systemd.timers.amptasks = {
      description = "AMP Instance Manager Pending Tasks Timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1m";
        OnUnitActiveSec = "1m";
      };
    };

    # ACME Cloudflare DNS-01 certificate for games.calzone.zone.
    security.acme = lib.mkIf (cfg.cloudflareEnvFile != null) {
      acceptTerms = true;
      defaults.email = cfg.acmeEmail;
      certs.${cfg.domain} = {
        dnsProvider = "cloudflare";
        environmentFile = cfg.cloudflareEnvFile;
        group = config.services.nginx.group;
      };
    };

    # Reverse proxy https://<domain> -> ADS01 (127.0.0.1:8080) with WebSockets
    # and AMP's offline fallback page.
    services.nginx = lib.mkIf (cfg.cloudflareEnvFile != null) {
      enable = true;
      recommendedTlsSettings = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      recommendedProxySettings = false;

      virtualHosts.${cfg.domain} = {
        useACMEHost = cfg.domain;
        forceSSL = true;
        extraConfig = ''
          client_max_body_size 10240M;
          proxy_request_buffering off;
          proxy_buffering off;
          proxy_pass_request_body on;
        '';

        locations."/" = {
          proxyPass = "http://127.0.0.1:8080";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $http_connection;
            proxy_set_header X-AMP-Scheme $scheme;
            proxy_read_timeout 86400s;
            proxy_send_timeout 86400s;
            proxy_http_version 1.1;
            proxy_redirect off;
            proxy_buffering off;
            client_max_body_size 10240M;
            error_page 502 503 504 /NotRunning.html;
          '';
        };

        locations."= /NotRunning.html" = {
          root = "${ampinstmgr}/opt/cubecoders/amp/shared/WebRoot";
          extraConfig = ''
            if ($http_accept ~ json) {
              return 502 "{'Status': false, 'Reason':'This AMP instance is offline or in maintainence mode.','ErrorCode': 502, 'success': false, 'resultReason':'The authentication server is offline or in maintainence mode.'}";
            }
            internal;
          '';
        };

        locations."/shared/" = {
          alias = "${ampinstmgr}/opt/cubecoders/amp/shared/WebRoot/";
        };
      };
    };

    systemd.services.nginx.unitConfig.OnFailure = lib.mkIf (cfg.cloudflareEnvFile != null) "homelab-notify-failure@%n.service";

    # Exclude Docker overlay internals from node_exporter filesystem metrics.
    services.prometheus.exporters.node.extraFlags = lib.mkIf nodeExporterEnabled [
      "--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/credentials/.+|nix/store|var/lib/docker/(containers|overlay2)/.+)($|/)"
    ];

    networking.firewall = {
      checkReversePath = "loose";
      allowedTCPPorts = [
        80
        443
      ] ++ cfg.gameTCPPorts;
      allowedUDPPorts = cfg.gameUDPPorts;
    };

    environment.systemPackages = ampRuntimePath ++ [ pkgs.rsync ];
  };
}
