{
  config,
  lib,
  pkgs,
  ...
}:
let
  ctkTools = lib.getOutput "tools" config.hardware.nvidia-container-toolkit.package;
in
{
  imports = [
    ./disko.nix
    ./hardware.nix
    ./onepassword.nix
    ./pikiosk-update.nix
    ./qwen-agent
  ];

  # ── Network ───────────────────────────────────────────────────────────────
  # Physical desktop on the home LAN (192.168.1.0/24), not VLAN 99. Address and
  # DNS (192.168.99.204, 192.168.99.5) come from the UDM's DHCP, as on Ubuntu.
  # The onboard Wi-Fi (wlp3s0) is left unconfigured.
  networking = {
    hostName = "gpu-host";
    domain = "calzone.zone";
    useDHCP = false;
    useNetworkd = true;
    wireless.enable = false;
  };

  # Match the I225-V by name, not Type=ether: Docker veths are ether too.
  systemd.network = {
    enable = true;
    networks."10-lan" = {
      matchConfig.Name = "en*";
      networkConfig.DHCP = "yes";
    };
  };

  # Explicit SSH host keys. The ed25519 key is restored from Ubuntu
  # (root@hermes); .sops.yaml derives &gpu_host from it.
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

  # Ubuntu logins were all Tailscale SSH (no authorized_keys anywhere). Keep it.
  # 100.123.167.70 survives the reinstall because /var/lib/tailscale is restored
  # (docs/runbooks/gpu-host-nixos.md); Prometheus targets and the Renovate
  # reviewer hardcode it.
  services.tailscale = {
    enable = true;
    openFirewall = true;
    extraSetFlags = [
      "--ssh"
      "--auto-update=false"
      "--update-check=false"
    ];
  };
  systemd.services.tailscaled.unitConfig.OnFailure = "homelab-notify-failure@%n.service";

  # ── Users ─────────────────────────────────────────────────────────────────
  # UID/GID 1000 match Ubuntu so the restored ~/club-3090 and ~/.t3 keep their
  # ownership (club-3090 passes DOCKER_GID=1000 into its containers, too).
  # Lingering keeps the restored t3code user unit running without a login.
  users.groups.zbardwell.gid = 1000;
  users.users.zbardwell = {
    isNormalUser = true;
    uid = 1000;
    group = "zbardwell";
    description = "zach";
    extraGroups = [
      "wheel"
      "docker"
    ];
    linger = true;
    openssh.authorizedKeys.keys = config.users.users.admin.openssh.authorizedKeys.keys;
  };

  # The T3 Code runtime (~/.t3/runtime/versions/*/t3), Antigravity CLI
  # (~/.local/bin/agy), and Playwright's bundled Chromium binaries are prebuilt
  # glibc binaries expecting /lib64/ld-linux-x86-64.so.2 and standard desktop
  # shared libraries.
  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      # Runtime shared libraries for Playwright's bundled Chromium / headless shell.
      alsa-lib
      at-spi2-core
      cairo
      cups
      dbus
      expat
      fontconfig
      freetype
      glib
      libdrm
      libgbm
      libx11
      libxcb
      libxcomposite
      libxdamage
      libxext
      libxfixes
      libxkbcommon
      libxrandr
      nspr
      nss
      pango
    ];
  };

  # Expose ~/.local/bin (t3, agy launchers) in both login shells and systemd
  # user units (t3code.service).
  environment.localBinInPath = true;
  environment.etc."environment.d/90-local-bin.conf".text = ''
    PATH="$HOME/.local/bin:$PATH"
  '';

  # ── Docker + NVIDIA ───────────────────────────────────────────────────────
  # Not homelab.docker: that module is docker-01's (it claims UID 1000 for a
  # `homelab` service user and refuses to start without /docker-data).
  virtualisation.docker = {
    enable = true;
    logDriver = "json-file";
    storageDriver = "overlay2";
    daemon.settings = {
      # Same reasoning as docker-01 (nix/modules/docker/engine.nix): stay on
      # the overlay2 graph driver rather than the containerd image store.
      features.containerd-snapshotter = false;
      live-restore = true;
      log-opts = {
        max-size = "10m";
        max-file = "3";
      };
    };
    # Every club-3090 compose file requests the GPU with
    # `deploy.resources.reservations.devices: [{driver: nvidia, ...}]`
    # (267 of them; none use CDI names). Docker 29 serves that request through
    # CDI when `nvidia-cdi-hook` is on dockerd's PATH, using the spec that
    # hardware.nvidia-container-toolkit generates into /var/run/cdi. Without
    # this, `driver: nvidia` fails with "could not select device driver".
    extraPackages = [ ctkTools ];
    # Deliberately no autoPrune: the estate switches between multi-GB engine
    # images (qengine 11 GB, llama.cpp 7 GB) that sit unused between switches,
    # and `prune --all` would force a re-pull on every swap back.
  };
  hardware.nvidia-container-toolkit.enable = true;

  users.users.admin.extraGroups = [ "docker" ];

  # No /share/doc: building Python's docs is broken in nixpkgs (3.14.11, missing
  # tools/static/search_scorer.js) and failed the whole system. Man pages stay.
  documentation.doc.enable = false;

  environment.systemPackages = with pkgs; [
    btop
    chromium
    fd
    gh
    # Required by T3 Code's Antigravity provider and general JS/TS dev work.
    nodejs
    nvtopPackages.nvidia
    ripgrep
    rsync
    zstd
    claude-code
    # club-3090's scripts (settings.sh, qengine-up.sh, launch.sh, ...) shell
    # out to python3 and import yaml / jinja2.
    (python3.withPackages (ps: [
      ps.pyyaml
      ps.jinja2
    ]))
  ];

  # 32 GiB RAM with a ~20 GiB model resident: compressed RAM swap first, then
  # the same 8 GiB of disk swap Ubuntu had.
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

  # ── Secrets / alerts / monitoring ─────────────────────────────────────────
  sops = {
    defaultSopsFile = ../../../secrets/gpu-host.yaml;
    secrets.discord_webhook_url = { };
    # Client key for CLIProxyAPI (op://docker/cliproxyapi/API_KEY), read by
    # Claude Code's apiKeyHelper below.
    secrets.cliproxy_api_key = {
      owner = "zbardwell";
      mode = "0400";
    };
  };

  # ── Claude Code → CLIProxyAPI ─────────────────────────────────────────────
  # Claude Code from nixpkgs, sent to cliproxy on docker-01 instead of
  # api.anthropic.com. Managed settings apply to every `claude` launch,
  # including the ones T3 Code's systemd user unit spawns (which never see a
  # login shell's environment), and take precedence over ~/.claude settings.
  # apiKeyHelper keeps the key in /run/secrets rather than in a settings file.
  # The store copy can't self-update; bump nixpkgs instead.
  environment.etc."claude-code/managed-settings.json".text = builtins.toJSON {
    apiKeyHelper = "${pkgs.coreutils}/bin/cat ${config.sops.secrets.cliproxy_api_key.path}";
    env = {
      ANTHROPIC_BASE_URL = "https://cliproxy.calzone.zone";
      DISABLE_AUTOUPDATER = "1";
    };
  };

  # The local model as a coding agent, without this user's access to the lab.
  homelab.qwenAgent = {
    enable = true;
    user = "zbardwell";
    repository = "/home/zbardwell/homelab";
    sshHosts = [
      "192.168.99.5" # adguard
      "192.168.99.10" # nas
      "192.168.99.20" # tailscale-home
      "192.168.99.30" # games
      "192.168.99.41" # docker-01
    ];
  };

  homelab.alerts = {
    enable = true;
    discordWebhookFile = config.sops.secrets.discord_webhook_url.path;
  };

  # node_exporter on :9100 replaces the node-exporter container one for one
  # (Prometheus job gpu-host-node scrapes the Tailscale address). Syslog goes
  # to Alloy over Tailscale: this host is not on VLAN 99.
  homelab.monitoring = {
    enable = true;
    # Grafana pikiosk dashboard tracks pikiosk-update.service failure state here.
    enableSystemdCollector = true;
    systemdUnitInclude = "^pikiosk-update[.]service$";
    enableSyslogForwarding = true;
    syslogTarget = "100.79.25.97:1514";
  };

  # Replaces the nvidia-gpu-exporter container (same upstream project,
  # utkuozdemir/nvidia_gpu_exporter, so the nvidia_smi_* series and the
  # gpu-host dashboard are unchanged). Port 9835 is not opened on the LAN;
  # Prometheus reaches it over tailscale0, a trusted interface.
  services.prometheus.exporters.nvidia-gpu.enable = true;
  # The shared exporter template sets DeviceAllow = [ "" ]; whether that leaves
  # the GPU reachable depends on systemd's DevicePolicy=auto edge case. Grant
  # the two device majors nvidia-smi opens (195: nvidia0/nvidiactl/modeset,
  # and nvidia-uvm) explicitly instead.
  systemd.services.prometheus-nvidia-gpu-exporter = {
    after = [ "nvidia-persistenced.service" ];
    serviceConfig.DeviceAllow = lib.mkForce [
      "char-nvidia rw"
      "char-nvidia-uvm rw"
    ];
  };

  # Never auto-reboot bare-metal Windows dual-boot / interactive inference box.
  # Userspace updates switch live; kernel updates take effect on next manual reboot.
  # persistent = true catches up automatically the next time it boots into NixOS.
  homelab.autoUpgrade = {
    enable = true;
    dates = "Wed *-*-* 05:15:00";
    allowReboot = false;
  };
}
