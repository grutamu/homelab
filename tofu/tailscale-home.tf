# Production NixOS Tailscale subnet router and exit node (VM 107).
module "tailscale_home" {
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 107
  name        = "tailscale-home"
  description = "NixOS Tailscale subnet router (192.168.10.0/24, 192.168.99.0/24) and exit node"
  tags        = concat(local.common_tags, ["network", "tailscale", "prod"])
  on_boot     = true
  started     = true
  cores       = 2
  cpu_type    = "host"
  # 4 GiB while booted from the RAM-backed NixOS installer ISO; 1 GiB (+ 2 GiB swapfile) in steady state.
  memory_mb     = var.tailscale_home_attach_iso ? 4096 : 1024
  datastore_id  = var.vm_datastore
  bridge        = var.vlan99_bridge
  firewall      = false
  iso_file_id   = var.tailscale_home_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = !var.tailscale_home_attach_iso
  # Boot early alongside adguard (order 1) and nas (order 1) so remote access comes up immediately.
  startup_order = 1

  disks = [
    {
      interface = "scsi0"
      size_gb   = 20
    }
  ]
}
