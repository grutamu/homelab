variable "node_name" {
  description = "Proxmox node name."
  type        = string
}

variable "vm_id" {
  description = "Numeric Proxmox VMID."
  type        = number
}

variable "name" {
  description = "VM hostname in Proxmox."
  type        = string
}

variable "description" {
  description = "Human-readable VM description."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Proxmox VM tags."
  type        = list(string)
  default     = []
}

variable "on_boot" {
  description = "Start VM automatically when the Proxmox host boots."
  type        = bool
  default     = false
}

variable "started" {
  description = "Desired power state."
  type        = bool
  default     = true
}

variable "cores" {
  description = "vCPU count."
  type        = number
}

variable "cpu_type" {
  description = "QEMU CPU type (use 'host' or 'x86-64-v2-AES')."
  type        = string
  default     = "host"
}

variable "cpu_units" {
  description = "CPU weight when the node is busy (null for the Proxmox default of 100)."
  type        = number
  default     = null
}

variable "memory_mb" {
  description = "Dedicated/maximum RAM in MiB."
  type        = number
}

variable "floating_memory_mb" {
  description = "Minimum RAM in MiB for virtio-ballooning (0 disables ballooning, recommended for ZFS/PCI passthrough VMs)."
  type        = number
  default     = 0
}

variable "datastore_id" {
  description = "Proxmox storage pool for disks and EFI volume."
  type        = string
}

variable "disks" {
  description = "List of VirtIO-SCSI disks attached to the VM."
  type = list(object({
    interface = string
    size_gb   = number
    ssd       = optional(bool, true)
    discard   = optional(string, "on")
    iothread  = optional(bool, true)
  }))
}

variable "bridge" {
  description = "Proxmox network bridge / SDN VNet."
  type        = string
}

variable "firewall" {
  description = "Enable Proxmox firewall on the NIC."
  type        = bool
  default     = true
}

variable "net_queues" {
  description = "VirtIO-net multiqueue count (null uses Proxmox default of 1 queue)."
  type        = number
  default     = null
}

variable "tablet_device" {
  description = "Enable the emulated USB tablet pointer (disable on headless Linux VMs to avoid constant UHCI host wakeups)."
  type        = bool
  default     = false
}

variable "mac_address" {
  description = "Optional static MAC address."
  type        = string
  default     = null
}

variable "iso_file_id" {
  description = "Optional Proxmox ISO file_id attached on ide2."
  type        = string
  default     = null
}

variable "agent_enabled" {
  description = "Enable QEMU guest agent integration (enable once OS with qemu-guest-agent is installed)."
  type        = bool
  default     = false
}

variable "startup_order" {
  description = "Proxmox startup order (null for default)."
  type        = number
  default     = null
}

variable "startup_up_delay" {
  description = "Seconds to wait before starting the next VM order group."
  type        = number
  default     = null
}

variable "hostpci" {
  description = "Proxmox PCI Resource Mappings to pass through (e.g. HBA or GPU)."
  type = list(object({
    device  = string
    mapping = string
    pcie    = optional(bool, true)
    rombar  = optional(bool, true)
  }))
  default = []
}
