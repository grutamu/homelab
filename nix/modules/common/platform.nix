{ lib, ... }:
{
  # Read by base.nix. Every host is a Proxmox VM except gpu-host and pikiosk.
  options.homelab.platform = lib.mkOption {
    type = lib.types.enum [
      "proxmox-vm"
      "bare-metal"
      "raspberry-pi"
    ];
    default = "proxmox-vm";
    description = ''
      What this host runs on. `proxmox-vm` adds the ttyS0 serial console for
      `qm terminal`, the VirtIO initrd drivers, and the QEMU guest agent.
      `bare-metal` drops all three: a physical box has no serial console wired
      up, and ttyS0 as the last `console=` would send boot and emergency-shell
      output there instead of to the monitor.
      `raspberry-pi` also drops systemd-boot and the server disk tools: the
      board's firmware boots Linux, and the system lives on an SD card.
    '';
  };
}
