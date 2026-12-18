# NixOS AdGuard Home DNS VM replacing Alpine LXC 100.
# Same zero-downtime staging pattern as nas, docker-01, and tailscale-home:
#
# Phase 1 (staging at 192.168.99.59 while Alpine LXC 100 serves 192.168.99.5 / 100.95.31.52):
#   enable_adguard = true, adguard_prod = false,
#   adguard_attach_iso = true -> false, adguard_agent_enabled = false -> true
# Phase 2 (production after cutover to 192.168.99.5 / 100.95.31.52):
#   enable_adguard = true, adguard_prod = true,
#   adguard_attach_iso = false, adguard_agent_enabled = true
module "adguard" {
  count  = var.enable_adguard ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 108
  name        = "adguard"
  description = "NixOS AdGuard Home DNS server (replacement for Alpine LXC 100)"
  tags        = concat(local.common_tags, ["dns", "adguard", var.adguard_prod ? "prod" : "staging"])
  on_boot     = var.adguard_prod
  started     = true
  cores       = 2
  cpu_type    = "host"
  # 4 GiB while booted from the RAM-backed NixOS installer ISO so disko +
  # nixos-install have headroom; drops to 1 GiB (ballooning 512–1024 MiB,
  # plus zramSwap + 2 GiB swapfile) in normal operation.
  memory_mb          = var.adguard_attach_iso ? 4096 : 1024
  floating_memory_mb = var.adguard_attach_iso ? 0 : 512
  datastore_id       = var.vm_datastore
  bridge             = var.vlan99_bridge
  iso_file_id        = var.adguard_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled      = var.adguard_agent_enabled
  # Boot first (order 1) alongside nas and tailscale-home so LAN/Tailscale DNS
  # is up before docker-01 (order 3) starts its stacks.
  startup_order = var.adguard_prod ? 1 : null

  disks = [
    {
      interface = "scsi0"
      size_gb   = 20
    }
  ]
}
