# NixOS Docker host replacing Ubuntu docker01 (VM 102). Same zero-downtime
# pattern as nas-home: build and verify it next to the live VM, then a short
# cutover that moves 192.168.99.41 and the Intel Arc A310 over.
#
# Phase 1 (staging while VM 102 keeps the GPU and every stack):
#   enable_docker_01 = true, docker_01_attach_gpu = false
# Phase 2 (cutover, after VM 102 is shut down):
#   enable_docker_01 = true, docker_01_attach_gpu = true,
#   docker_01_attach_iso = false, docker_01_agent_enabled = true
#
# Requires the Proxmox PCI resource mapping `intel-arc-a310` on pve-01. It is
# created by hand like sas3416-hba, because the tofu@pve role has Mapping.Use
# but not Mapping.Modify (see docs/docker-01-cutover-plan.md, Phase 1).
module "docker_01" {
  count  = var.enable_docker_01 ? 1 : 0
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 106
  name        = "docker-01"
  description = "NixOS Docker host for homelab-docker stacks (replacement for Ubuntu VM 102)"
  tags        = concat(local.common_tags, ["docker", var.docker_01_attach_gpu ? "prod" : "staging"])
  on_boot     = var.docker_01_attach_gpu
  # false only while parked during a rollback to Ubuntu VM 102: the installed
  # generation would otherwise boot straight onto 192.168.99.41.
  started  = var.docker_01_started
  cores    = 8
  cpu_type = "host"
  # 6 GiB while staging so pve-01 keeps headroom with VM 102 (16 GiB) still
  # running; the full 16 GiB once VM 102 is stopped and the GPU moves over.
  memory_mb     = var.docker_01_attach_gpu ? 16384 : 6144
  datastore_id  = var.vm_datastore
  bridge        = var.vlan99_bridge
  iso_file_id   = var.docker_01_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = var.docker_01_agent_enabled
  # Same slot VM 102 had: after nas-home (order 1, 120s up-delay), so NFS is
  # serving before any stack mounts it.
  startup_order = var.docker_01_attach_gpu ? 3 : null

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

  hostpci = var.docker_01_attach_gpu ? [
    {
      device  = "hostpci0"
      mapping = "intel-arc-a310"
      pcie    = true
      rombar  = true
    }
  ] : []
}
