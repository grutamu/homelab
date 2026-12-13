# Production NixOS storage VM replacing TrueNAS VM 101.
# Named nas-home (mirroring tailscale-home) to avoid colliding with offsite nas-01 (100.126.242.19).
# Gated behind `enable_nas_home` (default false) so `tofu apply` cannot collide
# with the live TrueNAS VM or its SAS3416 HBA until intentional cutover.
module "nas_home" {
  count  = var.enable_nas_home ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name        = var.proxmox_node
  vm_id            = 105
  name             = "nas-home"
  description      = "NixOS ZFS storage VM (replacement for TrueNAS VM 101)"
  tags             = concat(local.common_tags, ["storage", "prod"])
  on_boot          = true
  started          = true
  cores            = 4
  cpu_type         = "host"
  memory_mb        = 16384
  datastore_id     = var.vm_datastore
  bridge           = var.vlan99_bridge
  iso_file_id      = var.nas_home_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled    = !var.nas_home_attach_iso
  startup_order    = 1
  startup_up_delay = 120

  disks = [
    {
      interface = "scsi0"
      size_gb   = 50
    }
  ]

  hostpci = [
    {
      device  = "hostpci0"
      mapping = "sas3416-hba"
      pcie    = true
      rombar  = true
    }
  ]
}
