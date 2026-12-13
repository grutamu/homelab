# Production NixOS storage VM replacing TrueNAS VM 101.
# Named nas-home (mirroring tailscale-home) to avoid colliding with offsite nas-01 (100.126.242.19).
#
# Phase 1 (zero-downtime staging while TrueNAS VM 101 is still online):
#   enable_nas_home = true, nas_home_attach_hba = false
# Phase 2 (cutover after TrueNAS VM 101 is shut down):
#   enable_nas_home = true, nas_home_attach_hba = true, nas_home_attach_iso = false, nas_home_agent_enabled = true
module "nas_home" {
  count  = var.enable_nas_home ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 105
  name        = "nas-home"
  description = "NixOS ZFS storage VM (replacement for TrueNAS VM 101)"
  tags        = concat(local.common_tags, ["storage", var.nas_home_attach_hba ? "prod" : "staging"])
  on_boot     = var.nas_home_attach_hba
  started     = true
  cores       = 4
  cpu_type    = "host"
  # Use 4 GiB during zero-downtime staging so pve-01 keeps ample headroom while TrueNAS (16 GiB) is still running;
  # automatically scales to 16 GiB once nas_home_attach_hba = true after TrueNAS VM 101 is stopped.
  memory_mb        = var.nas_home_attach_hba ? 16384 : 4096
  datastore_id     = var.vm_datastore
  bridge           = var.vlan99_bridge
  iso_file_id      = var.nas_home_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled    = var.nas_home_agent_enabled
  startup_order    = var.nas_home_attach_hba ? 1 : null
  startup_up_delay = var.nas_home_attach_hba ? 120 : null

  disks = [
    {
      interface = "scsi0"
      size_gb   = 50
    }
  ]

  hostpci = var.nas_home_attach_hba ? [
    {
      device  = "hostpci0"
      mapping = "sas3416-hba"
      pcie    = true
      rombar  = true
    }
  ] : []
}
