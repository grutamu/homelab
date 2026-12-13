# Lightweight throwaway NixOS VM for end-to-end validation of the ZFS,
# SMB, NFS, Sanoid, rclone, NUT, Scrutiny, and alert modules without
# touching TrueNAS VM 101 or the physical SAS3416 HBA.
module "nas_test" {
  count  = var.enable_nas_test ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name     = var.proxmox_node
  vm_id         = 950
  name          = "nas-test"
  description   = "Throwaway NixOS test VM for homelab-iac storage validation"
  tags          = concat(local.common_tags, ["storage", "test"])
  on_boot       = false
  started       = true
  cores         = 2
  cpu_type      = "host"
  memory_mb     = 4096
  datastore_id  = var.vm_datastore
  bridge        = var.vlan99_bridge
  iso_file_id   = var.nas_test_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = var.nas_test_agent_enabled

  # scsi0: OS disk; scsi1 + scsi2: virtual test disks for hdd-pool and ssd-pool
  disks = [
    {
      interface = "scsi0"
      size_gb   = 20
    },
    {
      interface = "scsi1"
      size_gb   = 4
    },
    {
      interface = "scsi2"
      size_gb   = 4
    }
  ]
}
