{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.readOnlySsh;
  wrapperScript = builtins.readFile ../../../scripts/ops/homelab-ro-ssh-wrapper.sh;
  roWrapper = pkgs.writeShellScriptBin "homelab-ro-ssh-wrapper" ''
    export PATH="${
      lib.makeBinPath [
        pkgs.bash
        pkgs.python3
        pkgs.coreutils
        pkgs.curl
      ]
    }:/run/current-system/sw/bin:$PATH"
    ${wrapperScript}
  '';
in
{
  options.homelab.readOnlySsh = {
    enable = lib.mkOption {
      type = lib.types.bool;
      # Keep DMZ edge-01 isolated from automated SSH probes by default.
      default = config.networking.hostName != "edge-01";
      description = "Install the zero-shell forced-command read-only SSH RPC dispatcher (`homelab-ro-ssh-wrapper`) for AI ops and gpu-host diagnostics.";
    };

    publicKey = lib.mkOption {
      type = lib.types.str;
      default = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKZzfPcnxv3JwdK2c3yS1/s09LLeIbwCP3nAicCo5w/T homelab-ro";
      description = "SSH public key for the dedicated `homelab-ro` keypair, restricted to `homelab-ro-ssh-wrapper` on root.";
    };

    aiopsPrivateKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Optional SOPS secret path on docker-01 copied atomically into persistent `/var/lib/aiops-ro/id_ed25519` (UID 10001, mode 0400) so Docker's bind mount survives sops-nix generation pruning.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ roWrapper ];

    users.users.root.openssh.authorizedKeys.keys = lib.mkIf (cfg.publicKey != "") [
      ''command="/run/current-system/sw/bin/homelab-ro-ssh-wrapper",restrict ${cfg.publicKey}''
    ];

    # Stable directory outside /run/secrets so Docker bind-mounting /var/lib/aiops-ro
    # never goes empty when sops-nix prunes old /run/secrets.d/<gen> directories.
    systemd.services.homelab-aiops-ro-key = lib.mkIf (cfg.aiopsPrivateKeyFile != null) {
      description = "Sync ai-ops read-only SSH key into persistent /var/lib/aiops-ro";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0750 -o 10001 -g 10001 /var/lib/aiops-ro
        install -m 0400 -o 10001 -g 10001 "${cfg.aiopsPrivateKeyFile}" /var/lib/aiops-ro/id_ed25519.tmp
        mv -f /var/lib/aiops-ro/id_ed25519.tmp /var/lib/aiops-ro/id_ed25519
      '';
    };
  };
}
