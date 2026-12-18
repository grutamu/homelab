# NixOS Tailscale subnet router and exit node (replaces Debian VM 103).
# Same zero-downtime staging pattern as nas and docker-01:
#
# Phase 1 (staging at 192.168.99.29 while Debian VM 103 serves 192.168.99.20):
#   enable_tailscale_home = true, tailscale_home_prod = false,
#   tailscale_home_attach_iso = true -> false, tailscale_home_agent_enabled = false -> true
# Phase 2 (production after cutover to 192.168.99.20 / 100.83.201.23):
#   enable_tailscale_home = true, tailscale_home_prod = true,
#   tailscale_home_attach_iso = false, tailscale_home_agent_enabled = true
module "tailscale_home" {
  count  = var.enable_tailscale_home ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 107
  name        = "tailscale-home"
  description = "NixOS Tailscale subnet router (192.168.10.0/24, 192.168.99.0/24) and exit node"
  tags        = concat(local.common_tags, ["network", "tailscale", var.tailscale_home_prod ? "prod" : "staging"])
  on_boot     = var.tailscale_home_prod
  started     = true
  cores       = 2
  cpu_type    = "host"
  # 4 GiB while booted from the RAM-backed NixOS installer ISO so flake eval +
  # nixos-install have headroom; drops to 1 GiB (with 2 GiB disk swap) in normal operation.
  memory_mb     = var.tailscale_home_attach_iso ? 4096 : 1024
  datastore_id  = var.vm_datastore
  bridge        = var.vlan99_bridge
  iso_file_id   = var.tailscale_home_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = var.tailscale_home_agent_enabled
  # Boot early alongside adguard (order 1) and nas (order 1) so remote access
  # comes up immediately after a host reboot.
  startup_order = var.tailscale_home_prod ? 1 : null

  disks = [
    {
      interface = "scsi0"
      size_gb   = 20
    }
  ]
}
