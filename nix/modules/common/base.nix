{
  config,
  lib,
  pkgs,
  ...
}:
let
  isVM = config.homelab.platform == "proxmox-vm";
  isPi = config.homelab.platform == "raspberry-pi";
in
{
  imports = [
    ./platform.nix
    ./ro-ssh.nix
  ];

  # UEFI boot (Proxmox OVMF or physical firmware); VMs also get a serial
  # console for `qm terminal <vmid>` recovery. The Pi's firmware boots Linux itself.
  boot.loader = lib.mkIf (!isPi) {
    systemd-boot = {
      enable = true;
      configurationLimit = 10;
    };
    efi.canTouchEfiVariables = true;
  };
  boot.kernelParams = lib.optionals isVM [
    "console=tty0"
    "console=ttyS0,115200n8"
  ];

  # VirtIO drivers required for Proxmox SCSI, network, and balloon/RNG devices.
  boot.initrd.availableKernelModules =
    lib.optionals isVM [
      "virtio_pci"
      "virtio_scsi"
      "virtio_blk"
      "virtio_net"
    ]
    ++ lib.optionals (!isPi) [
      "ahci"
      "xhci_pci"
      "sd_mod"
      "sr_mod"
    ];

  time.timeZone = "America/Chicago";
  i18n.defaultLocale = "en_US.UTF-8";

  nix = {
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = !isPi; # hashing every file is slow on an SD card
      trusted-users = [
        "root"
        "@wheel"
      ];
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
  };

  services.qemuGuest.enable = isVM;

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  # Dedicated admin user (UID 1050 avoids UID 1000 used by container/NFS data ownership).
  users.groups.admin.gid = 1050;
  users.users.admin = {
    isNormalUser = true;
    uid = 1050;
    group = "admin";
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILVxsaX35RUbUYPyDjBSU24CtL6PLN8RO2XaQPNKamRy zach"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILW6Zl8644IY3txmbCo4b4WizlrfoXYTtx7XguCDy8Rf claude-truenas"
    ];
  };

  users.users.root.openssh.authorizedKeys.keys = config.users.users.admin.openssh.authorizedKeys.keys;

  security.sudo.wheelNeedsPassword = false;

  # Native Tailscale daemon.
  services.tailscale = {
    enable = lib.mkDefault true;
    useRoutingFeatures = lib.mkDefault "none";
  };

  networking.nftables.enable = true;

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 ];
    trustedInterfaces = [ "tailscale0" ];
  };

  environment.systemPackages =
    with pkgs;
    [
      curl
      git
      htop
      iotop
      jq
    ]
    ++ lib.optionals (!isPi) [
      lm_sensors
      lsscsi
      nvme-cli
      pciutils
      rclone
      smartmontools
    ]
    ++ [
      tmux
      vim
    ];

  # Keep sops-nix using the persistent host SSH ed25519 key for age decryption.
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  system.stateVersion = "26.11";
}
