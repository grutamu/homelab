# Production NixOS CubeCoders AMP game server VM (VM 109).
module "games" {
  source = "./modules/proxmox-vm"

  node_name          = var.proxmox_node
  vm_id              = 109
  name               = "games"
  description        = "NixOS CubeCoders AMP game server host (replacement for Debian VM 104)"
  tags               = concat(local.common_tags, ["games", "amp", "docker", "prod"])
  on_boot            = true
  started            = true
  cores              = 4
  cpu_type           = "host"
  memory_mb          = 8192
  floating_memory_mb = var.games_attach_iso ? 0 : 4096
  datastore_id       = var.vm_datastore
  bridge             = var.vlan99_bridge
  firewall           = false
  iso_file_id        = var.games_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled      = !var.games_attach_iso
  # Start after core infra (nas, tailscale-home, adguard) is up.
  startup_order = 3

  # scsi0: ESP + / (Nix store, /var/lib/docker cubecoders/ampbase images, swapfile)
  # scsi1: /home/amp (AMP .ampdata, instances, game worlds — survives OS rebuilds)
  disks = [
    {
      interface = "scsi0"
      size_gb   = 50
    },
    {
      interface = "scsi1"
      size_gb   = 100
    }
  ]
}
