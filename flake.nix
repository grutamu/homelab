{
  description = "Homelab IaC: Proxmox VMs (OpenTofu) + NixOS Flakes (storage & Docker hosts)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      sops-nix,
      ...
    }@inputs:
    let
      system = "x86_64-linux";

      mkHostWith =
        hostPath: extraModules:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs self; };
          modules = [
            disko.nixosModules.disko
            sops-nix.nixosModules.sops
            ./nix/modules/common/base.nix
            ./nix/modules/common/alerts.nix
            ./nix/modules/common/monitoring.nix
            ./nix/modules/common/ups.nix
            hostPath
          ]
          ++ extraModules;
        };

      mkHost = hostPath: mkHostWith hostPath [ ];
    in
    {
      nixosConfigurations = {
        # Production ZFS storage VM (TrueNAS replacement; formerly nas-home).
        # Not to be confused with the offsite nas-01 Tailscale peer at 100.126.242.19.
        nas = mkHost ./nix/hosts/nas;

        # Lightweight throwaway VM with virtual ZFS disks for end-to-end testing
        nas-test = mkHost ./nix/hosts/nas-test;

        # Docker host for the homelab-docker Compose stacks (replaces Ubuntu
        # docker01, VM 102); see docs/docker-01-cutover-plan.md
        docker-01 = mkHost ./nix/hosts/docker-01;

        # Same host at 192.168.99.49 with UPS shutdown in dry-run, built next to
        # the live Ubuntu VM before cutover. Deploy with `make deploy-docker-01-staging`.
        docker-01-staging = mkHostWith ./nix/hosts/docker-01 [ { homelab.docker01.staging = true; } ];

        # Tailscale subnet router (192.168.10.0/24, 192.168.99.0/24) and exit node
        # at 192.168.99.20 / 100.83.201.23 (replaces Debian VM 103).
        tailscale-home = mkHost ./nix/hosts/tailscale-home;

        # Same host at 192.168.99.29 with UPS dry-run and no Tailscale routing flags,
        # built next to Debian VM 103 before cutover.
        tailscale-home-staging = mkHostWith ./nix/hosts/tailscale-home [
          { homelab.tailscaleHome.staging = true; }
        ];

        # AdGuard Home DNS server at 192.168.99.5 / 100.95.31.52 (replaces Alpine LXC 100).
        adguard = mkHost ./nix/hosts/adguard;

        # Same host at 192.168.99.59 with UPS dry-run and no Tailscale set flags,
        # built next to Alpine LXC 100 before cutover.
        adguard-staging = mkHostWith ./nix/hosts/adguard [
          { homelab.adguard.staging = true; }
        ];
      };
    };
}
