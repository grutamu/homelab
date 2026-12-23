# Pi Zero 2 W: vendor kernel and firmware, boot partition, wifi quirks.
{
  config,
  lib,
  pkgs,
  nixos-raspberrypi,
  ...
}:
let
  # Taken from the flake's own package set rather than rebuilt against ours, so
  # they always come from its binary cache. The vendor kernel is what has the
  # H.264 decoder (YouTube mode) and vcgencmd.
  vendor = nixos-raspberrypi.packages.aarch64-linux;

  # The wifi firmware can lock up the chip, and sometimes the whole SoC. The
  # "nolpo" settings clock it from the internal oscillator, which made that much
  # rarer; Raspberry Pi ships them for the CM0 with this same chip. Installing
  # only these two files also avoids linux-firmware's, meant for another board.
  wifiFirmware = pkgs.runCommand "pikiosk-wifi-firmware" { } ''
    src=${vendor.raspberrypiWirelessFirmware}/lib/firmware/brcm
    dst=$out/lib/firmware/brcm
    mkdir -p "$dst"
    cp "$src/brcmfmac43436s-sdio.bin" "$dst/brcmfmac43430-sdio.raspberrypi,model-zero-2-w.bin"
    cp "$src/brcmfmac43436s-sdio.nolpo.txt" "$dst/brcmfmac43430-sdio.raspberrypi,model-zero-2-w.txt"
  '';

  # YouTube mode only. The Raspberry Pi fork of ffmpeg hands decoded frames to the
  # GPU without copying them: 29 % of a core at 720p, against 102 % for the stock
  # one. No public cache has it, so .github/workflows/nix-cache.yml compiles it.
  # The fork can lag on security fixes; it runs as the unprivileged pikiosk user
  # and only opens YouTube links.
  mpv = pkgs.mpv.override {
    mpv-unwrapped = pkgs.mpv-unwrapped.override {
      ffmpeg = pkgs.callPackage "${nixos-raspberrypi}/pkgs/ffmpeg_8-rpi.nix" {
        ffmpeg = pkgs.ffmpeg_8;
      };
    };
  };

  on = {
    enable = true;
  };
  value = v: {
    enable = true;
    value = v;
  };
in
{
  boot = {
    kernelPackages = vendor.linuxPackages_rpi02;
    loader.raspberry-pi = {
      bootloader = "kernel"; # the firmware loads Linux directly, as on DietPi
      firmwarePackage = vendor.raspberrypifw;
      configurationLimit = 2;
    };
    kernelParams = [
      # The firmware turns the memory controller off, which silently disables
      # every MemoryMax. The DietPi install had that bug.
      "cgroup_enable=memory"
      "panic=10"
    ];
    kernelModules = [ "bcm2835_codec" ];
    consoleLogLevel = 4;
    tmp.useTmpfs = false;
  };

  hardware = {
    enableRedistributableFirmware = lib.mkForce false;
    wirelessRegulatoryDatabase = true;
    firmware = [ wifiFirmware ];

    raspberry-pi.config.all = {
      options = {
        gpu_mem = value 64;
        disable_splash = value 1;
        camera_auto_detect = value 0;
        display_auto_detect = value 0;
        temp_limit = value 65;
        initial_turbo = value 20;
        arm_freq = value 1000;
        core_freq = value 400;
        sdram_freq = value 450;
        hdmi_force_hotplug = value 1;
      };
      base-dt-params.sd_poll_once = on;
      dt-overlays = {
        # Bluetooth shares the wifi chip and nothing uses it.
        disable-bt = on;
        # Keeps the last kernel messages across a crash, in /var/lib/systemd/pstore.
        ramoops = on // {
          params = {
            console-size = value "0x20000";
            total-size = value "0x40000";
            record-size = value "0x4000";
          };
        };
        # vc4-kms-v3d keeps the flake's cma-128. The overlay's default of 256 MB
        # leaves too little memory to unpack the initrd, and the Pi never boots.
      };
    };
  };

  # Wifi power saving off: it makes this chip drop out.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", KERNEL=="wlan0", RUN+="${lib.getExe pkgs.iw} dev wlan0 set power_save off"
  '';

  # Filesystem labels and sizes come from the SD image (image.nix).
  fileSystems = {
    "/" = {
      device = "/dev/disk/by-label/NIXOS_SD";
      fsType = "ext4";
      options = [ "noatime" ];
    };
    "/boot/firmware" = {
      device = "/dev/disk/by-label/FIRMWARE";
      fsType = "vfat";
      options = lib.mkForce [
        "noatime"
        "nofail"
        "umask=0077"
      ];
    };
  };

  zramSwap.enable = true;

  # A reset right after the first boot leaves NixOS's user database as files
  # full of zeros. Every later boot then has no users, so no secrets and no
  # wifi. Drop such files, and get new ones onto the card at once.
  system.activationScripts = {
    dropZeroedUserMaps = ''
      for f in /var/lib/nixos/*; do
        if [ -s "$f" ] && [ -z "$(head -c 64 "$f" | tr -d '\0')" ]; then
          echo "removing $f: it was zeroed by a reset"
          rm -f "$f"
        fi
      done
    '';
    users.deps = [ "dropZeroedUserMaps" ];
    syncUserMaps = lib.stringAfter [ "users" "groups" "etc" ] ''
      sync -f /var/lib/nixos
    '';
  };

  # Resets the board if the kernel or systemd stops. 90 s, because 15 s used to
  # fire during heavy card writes.
  systemd.settings.Manager = {
    RuntimeWatchdogSec = "90s";
    RebootWatchdogSec = "2min";
  };

  # 1000 is a power-on reset, 1020 a normal reboot or the watchdog.
  systemd.services.pikiosk-reset-log = {
    description = "Record why the Pi last reset";
    wantedBy = [ "multi-user.target" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ vendor.raspberrypi-utils ];
    script = ''
      echo "$(date '+%F %T') $(vcgencmd get_rsts) $(vcgencmd get_throttled)" | tee -a /var/lib/pikiosk-rsts.log
    '';
  };

  homelab.pikiosk = {
    mpvPackage = mpv;
    metricsPackages = [ vendor.raspberrypi-utils ];
  };

  documentation.enable = false;
  environment.defaultPackages = [ ];
  programs.command-not-found.enable = false;
  services.udisks2.enable = false;
  security.polkit.enable = lib.mkDefault false;

  assertions = [
    {
      assertion = config.boot.kernelPackages.kernel.stdenv.hostPlatform.isAarch64;
      message = "pikiosk needs the aarch64 vendor kernel.";
    }
  ];
}
