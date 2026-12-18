{ ... }:
{
  imports = [
    ./zfs.nix
    ./shares.nix
    ./snapshots.nix
    ./backups.nix
    ./scrutiny.nix
  ];
}
