{ ... }:
{
  imports = [
    ./zfs.nix
    ./shares.nix
    ./snapshots.nix
    ./backups.nix
    ./ups.nix
    ./scrutiny.nix
  ];
}
