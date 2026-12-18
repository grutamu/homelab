{ ... }:
{
  # Split layout:
  #   scsi0 (100 GiB): ESP + / (Nix store, /var/lib/docker images and named volumes)
  #   scsi1 (150 GiB): /docker-data (bind-mounted stack state, what Backrest backs up)
  # Stack data survives an OS-disk rebuild, and each disk can be grown on its own
  # (Proxmox resize, then growpart + resize2fs online).
  #
  # by-id paths pin each layout to its Proxmox SCSI slot instead of whichever disk
  # the kernel happens to enumerate as sda. At runtime disko mounts by partition label.
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0";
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

      data = {
        type = "disk";
        device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1";
        content = {
          type = "gpt";
          partitions = {
            docker-data = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/docker-data";
                mountOptions = [ "noatime" ];
              };
            };
          };
        };
      };
    };
  };
}
