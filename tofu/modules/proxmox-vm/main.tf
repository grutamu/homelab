resource "proxmox_virtual_environment_vm" "this" {
  node_name       = var.node_name
  vm_id           = var.vm_id
  name            = var.name
  description     = var.description
  tags            = var.tags
  on_boot         = var.on_boot
  started         = var.started
  bios            = "ovmf"
  machine         = "q35"
  scsi_hardware   = "virtio-scsi-single"
  boot_order      = var.iso_file_id != null ? ["scsi0", "ide2"] : ["scsi0"]
  stop_on_destroy = true
  tablet_device   = var.tablet_device
  # Prevent `tofu apply` from power-cycling multiple VMs in parallel.
  # Pending `cores` changes stay staged until a Proxmox-level `qm reboot <vmid>`
  # (or stop/start; in-guest reboot keeps the same QEMU process). Note that
  # `tablet_device` hot-unplugs harmlessly, while `network_device.queues`
  # hot-replugs the live NIC immediately under default Proxmox hotplug, so
  # apply NIC queue changes one VM at a time with `-target`.
  reboot_after_update = false

  operating_system {
    type = "l26"
  }

  agent {
    enabled = var.agent_enabled
    timeout = "2m"
  }

  cpu {
    cores = var.cores
    type  = var.cpu_type
    units = var.cpu_units
  }

  memory {
    dedicated = var.memory_mb
    floating  = var.floating_memory_mb
  }

  # Disable pre-enrolled Secure Boot keys so NixOS kernels boot cleanly under OVMF.
  efi_disk {
    datastore_id      = var.datastore_id
    file_format       = "raw"
    type              = "4m"
    pre_enrolled_keys = false
  }

  dynamic "disk" {
    for_each = var.disks
    content {
      datastore_id = var.datastore_id
      interface    = disk.value.interface
      size         = disk.value.size_gb
      ssd          = disk.value.ssd
      discard      = disk.value.discard
      iothread     = disk.value.iothread
      file_format  = "raw"
    }
  }

  cdrom {
    file_id   = var.iso_file_id != null ? var.iso_file_id : "none"
    interface = "ide2"
  }

  network_device {
    bridge      = var.bridge
    model       = "virtio"
    firewall    = var.firewall
    mac_address = var.mac_address
    queues      = var.net_queues
  }

  # Serial console enables headless recovery via `qm terminal <vmid>` on Proxmox.
  serial_device {}

  dynamic "startup" {
    for_each = var.startup_order != null ? [1] : []
    content {
      order    = var.startup_order
      up_delay = var.startup_up_delay
    }
  }

  dynamic "hostpci" {
    for_each = var.hostpci
    content {
      device  = hostpci.value.device
      mapping = hostpci.value.mapping
      pcie    = hostpci.value.pcie
      rombar  = hostpci.value.rombar
    }
  }
}
