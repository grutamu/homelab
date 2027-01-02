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

    # Vendor kernel and firmware for pikiosk. Keeps its own nixpkgs: following
    # ours would miss its binary cache and mean compiling a kernel for ARM.
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/develop";
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      sops-nix,
      nixos-raspberrypi,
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

        # Tailscale subnet router (192.168.10.0/24, 192.168.30.0/24, 192.168.99.0/24) and exit node (192.168.99.20).
        tailscale-home = mkHost ./nix/hosts/tailscale-home;

        # AdGuard Home DNS server (192.168.99.5 / 100.95.31.52).
        adguard = mkHost ./nix/hosts/adguard;

        # CubeCoders AMP game server host (192.168.99.30 / 100.109.158.28).
        games = mkHost ./nix/hosts/games;

        # Public-facing apps (docker/edge/) on their own network (192.168.30.10).
        edge-01 = mkHost ./nix/hosts/edge-01;

        # Bare-metal RTX 3090 inference box, dual-boots Windows (DHCP on 192.168.1.0/24 / 100.123.167.70).
        gpu-host = mkHost ./nix/hosts/gpu-host;

        # Raspberry Pi Zero 2 W photo kiosk (wifi, 100.86.212.93).
        pikiosk = nixos-raspberrypi.lib.nixosSystem {
          inherit nixpkgs;
          trustCaches = false; # it never builds or downloads packages itself
          specialArgs = { inherit inputs self; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-02.base
            sops-nix.nixosModules.sops
            ./nix/modules/common/base.nix
            ./nix/modules/common/alerts.nix
            ./nix/modules/common/monitoring.nix
            ./nix/hosts/pikiosk
          ];
        };
      };

      # SD card image for (re)installing pikiosk: docs/runbooks/pikiosk-nixos.md.
      packages.aarch64-linux.pikiosk-image =
        (self.nixosConfigurations.pikiosk.extendModules {
          modules = [ ./nix/hosts/pikiosk/image.nix ];
        }).config.system.build.sdImage;

      # Compiled by GitHub for gpu-host to download (.github/workflows/nix-cache.yml).
      packages.aarch64-linux.pikiosk-mpv =
        self.nixosConfigurations.pikiosk.config.homelab.pikiosk.mpvPackage;

      # Built and tested by CI when it or its Go dependencies change.
      packages.${system}.pikiosk-frame =
        (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [ ./nix/modules/pikiosk ];
        }).config.homelab.pikiosk.framePackage;

      # VM tests. They need /dev/kvm: run them on gpu-host with `nix build .#checks.x86_64-linux.<name> -L`.
      checks.${system} = {
        pikiosk = import ./nix/modules/pikiosk/test.nix {
          pkgs = nixpkgs.legacyPackages.${system};
        };
        qwen-agent = import ./nix/hosts/gpu-host/qwen-agent/test.nix {
          pkgs = nixpkgs.legacyPackages.${system};
        };
      };
    };
}
