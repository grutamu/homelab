{ ... }:
{
  # Host side of docker-01. NixOS owns the OS, Docker Engine, GPU, firewall,
  # and bootstrap secrets; the Compose stacks, their app secrets (op://), and
  # merge-to-main deploys live under docker/.
  imports = [
    ./engine.nix
    ./gpu.nix
    ./deploy.nix
    ./authflair-key.nix
  ];
}
