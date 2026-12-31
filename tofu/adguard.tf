# Production NixOS AdGuard Home DNS VM (VM 108).
module "adguard" {
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 108
  name        = "adguard"
  description = "NixOS AdGuard Home DNS server (replacement for Alpine LXC 100)"
  tags        = concat(local.common_tags, ["dns", "adguard", "prod"])
  on_boot     = true
  started     = true
  cores       = 1
  cpu_type    = "host"
  # 4 GiB while booted from the RAM-backed NixOS installer ISO; 1 GiB (ballooning 512–1024 MiB,
  # plus zramSwap + 2 GiB swapfile) in steady state.
  memory_mb          = var.adguard_attach_iso ? 4096 : 1024
  floating_memory_mb = var.adguard_attach_iso ? 0 : 512
  datastore_id       = var.vm_datastore
  bridge             = var.vlan99_bridge
  firewall           = false
  iso_file_id        = var.adguard_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled      = !var.adguard_attach_iso
  # Boot first (order 1) alongside nas and tailscale-home so LAN/Tailscale DNS is up before docker-01.
  startup_order = 1

  disks = [
    {
      interface = "scsi0"
      size_gb   = 20
    }
  ]
}
