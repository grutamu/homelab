{ ... }:
{
  imports = [
    ./zfs.nix
    ./media-pool.nix
    ./metrics.nix
    ./shares.nix
    ./snapshots.nix
    ./backups.nix
    ./scrutiny.nix
  ];
}
