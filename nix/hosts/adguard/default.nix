{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Staging vs production is chosen per flake output, so the cutover never
  # edits this file:
  #   nixosConfigurations.adguard-staging (homelab.adguard.staging = true)
  #     temporary IP 192.168.99.59, UPS shutdown in dry-run mode, and no
  #     tailscaled-set flags while Alpine LXC 100 serves 192.168.99.5 and
  #     the adguard Tailnet identity (100.95.31.52).
  #   nixosConfigurations.adguard         (default, production)
  #     takes over 192.168.99.5, enforces Tailscale SSH + --accept-dns=false
  #     (so calzone.zone Split DNS never loops back onto itself), and arms UPS shutdown.
  isStaging = config.homelab.adguard.staging;
in
{
  imports = [
    ./disko.nix
  ];

  options.homelab.adguard.staging = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Build the staging variant (192.168.99.59, UPS dry-run, no Tailscale set flags) instead of production.";
  };

  config = {
    networking = {
      hostName = "adguard";
      domain = "calzone.zone";
      useDHCP = false;
      useNetworkd = true;
      resolvconf.enable = false;
    };

    # Disable systemd-resolved so nothing binds 127.0.0.53:53 and conflicts with
    # AdGuard Home listening on 0.0.0.0:53. Write /etc/resolv.conf statically with
    # external resolvers (not 192.168.99.5 / 127.0.0.1) so nixos-rebuild,
    # Tailscale, filter updates, and Discord alerts still resolve if AdGuard restarts.
    services.resolved.enable = false;
    environment.etc."resolv.conf".text = ''
      search calzone.zone
      nameserver 1.1.1.1
      nameserver 1.0.0.1
    '';

    # Match the VirtIO NIC by name (en* covers both q35 enp6s18 and i440fx ens18).
    systemd.network = {
      enable = true;
      networks."10-vlan99" = {
        matchConfig.Name = "en*";
        address = [ (if isStaging then "192.168.99.59/24" else "192.168.99.5/24") ];
        routes = [ { Gateway = "192.168.99.1"; } ];
      };
    };

    # Reuse Alpine LXC 100's SSH host keys, copied into /mnt/etc/ssh before
    # nixos-install. Existing known_hosts entries and Tailscale SSH keep working,
    # and sops-nix derives this host's age identity (&adguard in .sops.yaml)
    # from the ed25519 key.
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

    # Tailscale provides 100.95.31.52, which Tailnet Split DNS uses for calzone.zone.
    # --accept-dns=false prevents tailscaled from overwriting /etc/resolv.conf with
    # 100.100.100.100 and creating a DNS loop back to this host.
    services.tailscale = {
      enable = true;
      openFirewall = true;
      extraSetFlags = lib.optionals (!isStaging) [
        "--ssh"
        "--accept-dns=false"
        "--auto-update=false"
        "--update-check=false"
      ];
    };

    # AdGuard Home: declaratively manage core DNS, HTTP, filter, and retention
    # settings while keeping mutableSettings = true and omitting `users` and
    # `filtering.rewrites` so adguard-sync (on docker-01), adguard-mcp, and
    # admin credentials survive restarts untouched.
    services.adguardhome = {
      enable = true;
      mutableSettings = true;
      openFirewall = true;
      settings = {
        http = {
          address = "0.0.0.0:80";
          session_ttl = "30d";
          doh = {
            routes = [
              "GET /dns-query"
              "POST /dns-query"
              "GET /dns-query/{ClientID}"
              "POST /dns-query/{ClientID}"
            ];
            insecure_enabled = false;
          };
          pprof = {
            port = 6060;
            enabled = false;
          };
        };

        auth_attempts = 5;
        block_auth_min = 15;
        theme = "auto";

        dns = {
          bind_hosts = [ "0.0.0.0" ];
          port = 53;
          upstream_mode = "load_balance";
          upstream_dns = [
            "https://dns.cloudflare.com/dns-query"
            "tls://one.one.one.one"
          ];
          bootstrap_dns = [ "1.1.1.1" ];
          trusted_proxies = [
            "127.0.0.0/8"
            "::1/128"
          ];
          blocked_hosts = [
            "version.bind"
            "id.server"
            "hostname.bind"
          ];
          aaaa_disabled = true;
          anonymize_client_ip = false;
          bootstrap_prefer_ipv6 = false;
          cache_enabled = true;
          cache_size = 4194304;
          cache_ttl_min = 0;
          cache_ttl_max = 0;
          cache_optimistic = false;
          cache_optimistic_answer_ttl = "30s";
          cache_optimistic_max_age = "12h";
          enable_dnssec = false;
          fastest_timeout = "1s";
          handle_ddr = true;
          hostsfile_enabled = true;
          max_goroutines = 300;
          pending_requests.enabled = true;
          ratelimit = 20;
          ratelimit_subnet_len_ipv4 = 24;
          ratelimit_subnet_len_ipv6 = 56;
          refuse_any = true;
          serve_http3 = false;
          serve_plain_dns = true;
          upstream_timeout = "10s";
          use_dns64 = false;
          use_http3_upstreams = false;
          use_private_ptr_resolvers = true;
        };

        tls.enabled = false;

        querylog = {
          enabled = true;
          file_enabled = true;
          interval = "30d";
          size_memory = 1000;
          ignored_enabled = false;
        };

        statistics = {
          enabled = true;
          interval = "1d";
          ignored_enabled = false;
        };

        filters = [
          {
            enabled = true;
            url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt";
            name = "AdGuard DNS filter";
            id = 1;
          }
          {
            enabled = true;
            url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_2.txt";
            name = "AdAway Default Blocklist";
            id = 2;
          }
        ];

        dhcp.enabled = false;

        filtering = {
          filtering_enabled = true;
          rewrites_enabled = true;
          protection_enabled = true;
          parental_enabled = false;
          safebrowsing_enabled = false;
          blocking_mode = "default";
          blocked_response_ttl = 10;
          cache_time = 30;
          filters_update_interval = 24;
          max_http_size = "256MB";
          safe_fs_patterns = [ "/var/lib/AdGuardHome/userfilters/*" ];
        };

        log = {
          file = "";
          enabled = true;
          verbose = false;
        };
      };
    };

    # services.adguardhome.openFirewall opens the web UI port (80/tcp) only.
    # Open DNS (53/tcp and 53/udp) explicitly; tailscale0 is already trusted by base.nix.
    networking.firewall = {
      allowedTCPPorts = [ 53 ];
      allowedUDPPorts = [ 53 ];
    };

    # Alert via Discord if AdGuard Home or Tailscale fails.
    systemd.services.adguardhome.unitConfig.OnFailure = "homelab-notify-failure@%n.service";
    systemd.services.tailscaled.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

    environment.systemPackages = with pkgs; [
      dnsutils
    ];

    # Compressed RAM swap (priority 5) + 2 GiB disk swapfile overflow (priority 1)
    # so 1 GiB steady-state RAM stays fast while nixos-rebuild never OOMs.
    zramSwap.enable = true;
    swapDevices = [
      {
        device = "/var/lib/swapfile";
        size = 2048;
        priority = 1;
      }
    ];

    # Encrypted host secrets (managed via `sops secrets/adguard.yaml`).
    sops = {
      defaultSopsFile = ../../../secrets/adguard.yaml;
      secrets = {
        discord_webhook_url = { };
        nut_observer_password = { };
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
      dryRunShutdown = isStaging;
    };
  };
}
