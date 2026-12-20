{ ... }:
{
  imports = [
    ./zfs.nix
    ./media-pool.nix
    ./shares.nix
    ./snapshots.nix
    ./backups.nix
    ./scrutiny.nix
  ];
}
