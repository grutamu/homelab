{ ... }:
{
  # gpu-host dual-boots. Two NVMe drives, and disko must only ever touch one:
  #
  #   Micron 2200S 512 GB  (nvme0n1 today) -> NixOS. Wiped and laid out below.
  #   Samsung 990 PRO 1 TB (nvme1n1 today) -> Windows, with its OWN ESP.
  #                                           NOT declared here, never touched.
  #
  # The device is pinned by EUI, not /dev/nvmeXn1 (enumeration order can swap
  # between boots) and not by the model/serial by-id link (udev has changed how
  # it pads that serial, and the Micron currently has three spellings of it).
  # Before running disko, confirm on the installer that this link still points
  # at the 512 GB Micron:
  #
  #   readlink -f /dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd
  #   lsblk -o NAME,SIZE,MODEL
  #
  # Single ext4 root, same as the Ubuntu install it replaces: the bulk of the
  # disk is ~/club-3090/models-cache and /var/lib/docker image layers, which
  # want to share free space rather than be split across partitions.
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
            mountOptions = [ "noatime" ];
          };
        };
      };
    };
  };
}
