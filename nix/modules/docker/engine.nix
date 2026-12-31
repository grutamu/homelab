{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.docker;
  nodeExporterEnabled = config.services.prometheus.exporters.node.enable;
in
{
  options.homelab.docker = {
    enable = lib.mkEnableOption "Docker Engine host for the docker/ Compose stacks";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/docker-data";
      description = "Bind-mount root for stack state (`/docker-data/<stack>`). Docker refuses to start until it is mounted.";
    };

    containerHostPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      example = [ 9100 ];
      description = ''
        Host TCP ports that containers on Docker bridge networks may reach
        (e.g. Prometheus scraping the native node_exporter via `host-gateway`,
        or same-bridge hairpin to published ports like 80/443/32400, where
        Docker's PREROUTING DNAT skips traffic arriving on the container's own
        bridge and delivers it to `docker-proxy` via the host INPUT chain).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    virtualisation.docker = {
      enable = true;

      # NixOS defaults to journald. Alloy reads container logs through the
      # Docker API *and* tails the host journal, so journald would ship every
      # container line to Loki twice. json-file is what Ubuntu docker01 ran.
      logDriver = "json-file";
      storageDriver = "overlay2";

      daemon.settings = {
        # Docker >= 29 puts fresh installs on the containerd image store, which
        # keeps compressed layers next to the unpacked ones (~2x disk) and
        # changes the storage layout cadvisor reads. Stay on the overlay2 graph
        # driver docker01 has always used.
        features.containerd-snapshotter = false;

        # Keep containers running across dockerd restarts, e.g. a
        # nixos-rebuild switch that bumps the docker package.
        live-restore = true;

        # Ubuntu ran unbounded json-file logs; cap each container at 30 MiB.
        log-opts = {
          max-size = "10m";
          max-file = "3";
        };
      };

      # Ubuntu never pruned and reached 111 GiB of images, 79 GiB of it
      # reclaimable. Removes unused images (superseded Renovate tags included),
      # stopped containers, unused networks and build cache older than a week.
      # Never touches volumes.
      autoPrune = {
        enable = true;
        dates = "weekly";
        flags = [
          "--all"
          "--filter"
          "until=168h"
        ];
      };
    };

    systemd.services.docker = {
      # dockerd starts its own containerd only if nothing exists at the standard
      # path, and a dangling symlink counts as something: it then waits for a
      # containerd that never comes, and no container starts. Older versions of
      # this module left such a symlink. Tools that need the socket should be
      # pointed at /run/docker/containerd/containerd.sock instead.
      preStart = ''
        if [ -L /run/containerd/containerd.sock ]; then
          rm -f /run/containerd/containerd.sock
        fi
      '';

      # Containers with NFS volumes mount them as they start. Upstream's unit
      # waits for network-online; the NixOS one only orders after network.target,
      # which would let restart-policy containers race the static address.
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = {
        # Never start against an empty /docker-data on the root disk.
        RequiresMountsFor = cfg.dataDir;
        OnFailure = "homelab-notify-failure@%n.service";
      };
    };

    systemd.services.docker-prune.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

    # NFSv4.2 client for the Docker `local`-driver NFS volumes (nconnect=4).
    boot.supportedFilesystems = [ "nfs" ];

    boot.kernel.sysctl = {
      # Ubuntu 24.04 default; mmap-heavy databases expect it.
      "vm.max_map_count" = 1048576;
      # Keep anonymous app pages in RAM rather than swapping aggressively into
      # zram/swapfile while file cache sits reclaimable.
      "vm.swappiness" = 10;
      # Reclaim dentry/inode caches slightly ahead of page cache on container hosts.
      "vm.vfs_cache_pressure" = 150;
      # The default of 128 instances is easy to exhaust with ~60 containers.
      "fs.inotify.max_user_instances" = 1024;
      # Syncthing, Plex and the *arr library watchers.
      "fs.inotify.max_user_watches" = 524288;
      # quic-go (Syncthing, cloudflared) asks for ~7.5 MB UDP buffers.
      "net.core.rmem_max" = 7500000;
      "net.core.wmem_max" = 7500000;
    };

    # Ubuntu docker01 had 4 GiB of disk swap and sat ~3 GiB deep in it.
    # Compressed RAM swap is used first; disk swap is the overflow, so the OOM
    # killer stays a last resort.
    zramSwap = {
      enable = true;
      memoryPercent = 25;
    };
    swapDevices = [
      {
        device = "/var/lib/swapfile";
        size = 8 * 1024;
      }
    ];

    # Alloy's loki.source.journal reads /var/log/journal from the host.
    services.journald.settings.Journal = {
      Storage = "persistent";
      SystemMaxUse = "2G";
    };

    # Prometheus scrapes this node_exporter as `node-exporter:9100` through
    # host-gateway, so it replaces the node-exporter container one for one.
    # Two Docker-specific adjustments keep the NFSMountError alert meaningful:
    #  - node_exporter's default mount-points-exclude drops var/lib/docker/.+,
    #    which is where Docker mounts NFS volumes; exclude only the overlay
    #    and container internals (and the /nix/store bind mount of /).
    #  - /var/lib/docker is 0710 root, so the unprivileged exporter's statfs()
    #    on those mounts fails with "permission denied" (exactly what the old
    #    container, running as nobody, reported for all 10 mounts).
    #    CAP_DAC_READ_SEARCH lets it traverse without running as root.
    services.prometheus.exporters.node.extraFlags = lib.mkIf nodeExporterEnabled [
      "--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/credentials/.+|nix/store|var/lib/docker/(containers|overlay2)/.+)($|/)"
    ];
    systemd.services.prometheus-node-exporter.serviceConfig = lib.mkIf nodeExporterEnabled {
      AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
      CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
    };

    networking.firewall = {
      # Ubuntu ran rp_filter=2. Strict reverse-path filtering can drop
      # asymmetric Docker/Tailscale traffic.
      checkReversePath = "loose";

      # Traffic from a container to host-gateway arrives on docker0 or a
      # br-<id> bridge with the container's own source address, so the
      # VLAN 99 scrape rule in common/monitoring.nix does not cover it.
      extraInputRules = lib.mkIf (cfg.containerHostPorts != [ ]) (
        let
          ports = lib.concatMapStringsSep ", " toString cfg.containerHostPorts;
        in
        ''
          iifname "docker0" tcp dport { ${ports} } accept
          iifname "br-*" tcp dport { ${ports} } accept
        ''
      );
    };

    # Stack data is owned by UID/GID 1000 (PUID/PGID and `user: 1000:1000`
    # across the stacks), matching the nas host's `homelab` user for NFS data.
    users.groups.homelab.gid = 1000;
    users.users.homelab = {
      isSystemUser = true;
      uid = 1000;
      group = "homelab";
    };

    users.users.admin.extraGroups = [ "docker" ];

    environment.systemPackages = with pkgs; [
      nfs-utils
      rsync
    ];
  };
}
