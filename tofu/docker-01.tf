# Production NixOS Docker host for homelab-docker Compose stacks (VM 106).
# Requires the Proxmox PCI resource mapping `intel-arc-a310` on pve-01.
module "docker_01" {
  source = "./modules/proxmox-vm"

  node_name     = var.proxmox_node
  vm_id         = 106
  name          = "docker-01"
  description   = "NixOS Docker host for homelab-docker stacks (replacement for Ubuntu VM 102)"
  tags          = concat(local.common_tags, ["docker", "prod"])
  on_boot       = true
  started       = true
  cores         = 6
  cpu_type      = "host"
  memory_mb     = 16384
  datastore_id  = var.vm_datastore
  bridge        = var.vlan99_bridge
  firewall      = false
  net_queues    = 4
  iso_file_id   = var.docker_01_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = !var.docker_01_attach_iso
  # Starts after nas (order 1, 120s up-delay) so NFS is serving before stacks mount it.
  startup_order = 3

  # scsi0: ESP + / (Nix store, /var/lib/docker images and named volumes)
  # scsi1: /docker-data (bind-mounted stack state)
  disks = [
    {
      interface = "scsi0"
      size_gb   = 100
    },
    {
      interface = "scsi1"
      size_gb   = 150
    }
  ]

  hostpci = [
    {
      device  = "hostpci0"
      mapping = "intel-arc-a310"
      pcie    = true
      rombar  = true
    }
  ]
}
