{ ... }:
{
  # Split layout:
  #   scsi0 (50 GiB):  ESP + / (Nix store, /var/lib/docker cubecoders/ampbase images, swapfile)
  #   scsi1 (100 GiB): /home/amp (AMP .ampdata, instances, game worlds)
  # Game server state survives an OS-disk rebuild, and each disk can be grown independently.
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

      ampdata = {
        type = "disk";
        device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1";
        content = {
          type = "gpt";
          partitions = {
            amp-home = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/home/amp";
                mountOptions = [ "noatime" ];
              };
            };
          };
        };
      };
    };
  };
}
