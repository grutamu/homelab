{
  description = "Homelab IaC: Proxmox VMs (OpenTofu) + NixOS Flakes";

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

      mkHost =
        hostPath:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs self; };
          modules = [
            disko.nixosModules.disko
            sops-nix.nixosModules.sops
            ./nix/modules/common/base.nix
            ./nix/modules/common/alerts.nix
            ./nix/modules/common/autoupgrade.nix
            ./nix/modules/common/monitoring.nix
            ./nix/modules/common/ups.nix
            hostPath
          ];
        };
    in
    {
      nixosConfigurations = {
        # ZFS storage host (192.168.99.10). Distinct from offsite Tailscale peer nas-01 (100.126.242.19).
        nas = mkHost ./nix/hosts/nas;

        # Docker host for the Compose stacks in docker/ (192.168.99.41).
        docker-01 = mkHost ./nix/hosts/docker-01;

        # Tailscale subnet router (192.168.10.0/24, 192.168.99.0/24) and exit node (192.168.99.20).
        tailscale-home = mkHost ./nix/hosts/tailscale-home;

        # AdGuard Home DNS server (192.168.99.5 / 100.95.31.52).
        adguard = mkHost ./nix/hosts/adguard;

        # CubeCoders AMP game server host (192.168.99.30 / 100.109.158.28).
        games = mkHost ./nix/hosts/games;

        # Bare-metal RTX 3090 inference box, dual-boots Windows (DHCP on 192.168.1.0/24 / 100.123.167.70).
        gpu-host = mkHost ./nix/hosts/gpu-host;
      };
    };
}
