{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.docker.intelGpu;
in
{
  options.homelab.docker.intelGpu = {
    enable = lib.mkEnableOption "the passed-through Intel Arc A310 (DG2) for container VA-API/QSV/OpenVINO (Frigate, Immich, Plex)";

    renderGid = lib.mkOption {
      type = lib.types.int;
      default = 993;
      description = ''
        GID of the `render` group that owns /dev/dri/renderD128. immich pins
        `group_add: ["993"]` (Ubuntu's dynamic render GID) because uid 1000 is
        not otherwise allowed to open the device; with the NixOS default (303)
        transcoding and ML would silently fall back to the CPU.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # GuC/HuC/GSC firmware: i915 will not bring DG2 up without it.
    hardware.enableRedistributableFirmware = true;

    # The containers ship their own userspace drivers. These are only for
    # host-side checks (vainfo, intel_gpu_top).
    hardware.graphics = {
      enable = true;
      extraPackages = with pkgs; [
        intel-media-driver
        vpl-gpu-rt
      ];
    };

    users.groups.render.gid = lib.mkForce cfg.renderGid;

    environment.systemPackages = with pkgs; [
      intel-gpu-tools
      libva-utils
    ];
  };
}
