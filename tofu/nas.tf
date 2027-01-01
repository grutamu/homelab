# Production NixOS ZFS storage VM (VM 105).
# Requires the Proxmox PCI resource mapping `sas3416-hba` on pve-01.
module "nas" {
  source = "./modules/proxmox-vm"

  node_name        = var.proxmox_node
  vm_id            = 105
  name             = "nas"
  description      = "NixOS ZFS storage VM (replacement for TrueNAS VM 101)"
  tags             = concat(local.common_tags, ["storage", "prod"])
  on_boot          = true
  started          = true
  cores            = 4
  cpu_type         = "host"
  memory_mb        = 16384
  datastore_id     = var.vm_datastore
  bridge           = var.vlan99_bridge
  firewall         = false
  net_queues       = 4
  iso_file_id      = var.nas_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled    = !var.nas_attach_iso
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
