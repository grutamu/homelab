{ ... }:
{
  # Host side of github.com/grutamu/homelab-docker. NixOS owns the OS, Docker
  # Engine, GPU, firewall and bootstrap secrets; the Compose stacks, their
  # app secrets (op://) and merge-to-main deploys stay in homelab-docker.
  imports = [
    ./engine.nix
    ./gpu.nix
    ./deploy.nix
  ];
}
