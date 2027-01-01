{
  config,
  lib,
  pkgs,
  ...
}:
let
  nvidiaSmi = "${config.hardware.nvidia.package.bin}/bin/nvidia-smi";
in
{
  # Gigabyte Z790 AORUS ELITE X AX, i7-14700K, 32 GiB, EVGA RTX 3090 FTW3 Ultra.
  # Physical box: no virtio, no serial console, no QEMU agent.
  homelab.platform = "bare-metal";

  boot.initrd.availableKernelModules = [
    "nvme"
    "usbhid"
    "usb_storage"
  ];
  boot.kernelModules = [
    "kvm-intel"
    # OpenRGB: SMBus (motherboard RGB) and the NVIDIA i2c adapters (GPU RGB).
    "i2c-dev"
    "i2c-i801"
  ];

  hardware.cpu.intel.updateMicrocode = true;
  # igc (I225-V) and rtw89 firmware, plus the i915/xe blobs for the iGPU.
  hardware.enableRedistributableFirmware = true;

  # Ubuntu ran thermald on this box; it is what keeps Raptor Lake out of
  # PROCHOT territory under sustained all-core load (model loads, builds).
  services.thermald.enable = true;

  # ── NVIDIA ────────────────────────────────────────────────────────────────
  # Headless compute only. `videoDrivers` is how the NixOS module is switched
  # on; it does not enable X on its own (services.xserver.enable stays off).
  services.xserver.videoDrivers = [ "nvidia" ];
  # Scoped, not allowUnfree = true: anything else unfree should fail eval.
  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "nvidia-x11"
      "nvidia-persistenced"
      "nvidia-settings"
      "claude-code" # default.nix: Claude Code CLI, pointed at cliproxy
      "1password-cli" # onepassword.nix
    ];
  hardware.graphics.enable = true;

  hardware.nvidia = {
    # Ampere is supported by the open kernel module, which is what Ubuntu ran
    # (nvidia-driver-595-open).
    open = true;
    package = config.boot.kernelPackages.nvidiaPackages.production;
    modesetting.enable = true;
    # Keep the driver initialised with no client attached, so the power limit
    # below sticks and the first CUDA context after idle is not a cold init.
    nvidiaPersistenced = true;
    nvidiaSettings = false;
    powerManagement.enable = false;
  };

  # Ubuntu's gpu-power-limit.service. 290 W of the card's 350 W stock limit.
  # Must re-run whenever the driver is (re)loaded, hence after persistenced.
  systemd.services.gpu-power-limit = {
    description = "Set NVIDIA GPU power limit";
    after = [ "nvidia-persistenced.service" ];
    requires = [ "nvidia-persistenced.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${nvidiaSmi} -pl 290";
    };
    unitConfig.OnFailure = "homelab-notify-failure@%n.service";
  };

  # ── RGB off ───────────────────────────────────────────────────────────────
  # Ported from Ubuntu's corsair-lights-off / openrgb-lights-off timers. The
  # controllers (and the H150i in particular) drift back to their firmware
  # effect, so both re-assert "off" on a short timer rather than once at boot.
  # No OpenRGB server: the CLI and a server would fight over the same devices.
  services.udev.packages = [ pkgs.openrgb ];
  environment.systemPackages = [
    pkgs.openrgb
    pkgs.liquidctl
  ];

  systemd.services.corsair-lights-off = {
    description = "Re-assert Corsair H150i Elite lighting off";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe pkgs.liquidctl} --match H150i set led color off";
    };
  };
  systemd.timers.corsair-lights-off = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10s";
      OnUnitActiveSec = "20s";
      AccuracySec = "1s";
    };
  };

  # The profile (motherboard, GPU, H150i, mouse) was saved on this machine and
  # is copied into a private config dir on each run, so OpenRGB can write its
  # own OpenRGB.json next to it without touching the store.
  systemd.services.openrgb-lights-off = {
    description = "Re-assert OpenRGB lights_off profile (motherboard + GPU)";
    after = [ "nvidia-persistenced.service" ];
    environment = {
      HOME = "/var/lib/openrgb-lights";
      XDG_CONFIG_HOME = "/var/lib/openrgb-lights/.config";
    };
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "openrgb-lights";
      ExecStartPre = "${pkgs.coreutils}/bin/install -Dm0644 ${./openrgb/lights_off.json} /var/lib/openrgb-lights/.config/OpenRGB/profiles/lights_off.json";
      ExecStart = "${lib.getExe pkgs.openrgb} --profile lights_off";
    };
  };
  systemd.timers.openrgb-lights-off = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15s";
      OnUnitActiveSec = "30s";
      AccuracySec = "1s";
    };
  };
}
