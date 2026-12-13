# Production NixOS storage VM replacing TrueNAS VM 101.
# Gated behind `enable_nas_01` (default false) so `tofu apply` cannot collide
# with the live TrueNAS VM or its SAS3416 HBA until intentional cutover.
module "nas_01" {
  count  = var.enable_nas_01 ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name        = var.proxmox_node
  vm_id            = 105
  name             = "nas-01"
  description      = "NixOS ZFS storage VM (replacement for TrueNAS VM 101)"
  tags             = concat(local.common_tags, ["storage", "prod"])
  on_boot          = true
  started          = true
  cores            = 4
  cpu_type         = "host"
  memory_mb        = 16384
  datastore_id     = var.vm_datastore
  bridge           = var.vlan99_bridge
  iso_file_id      = var.nas_01_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled    = !var.nas_01_attach_iso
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
