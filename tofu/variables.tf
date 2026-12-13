variable "state_passphrase" {
  description = "Passphrase for OpenTofu native AES-GCM state and plan encryption."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 16
    error_message = "state_passphrase must be at least 16 characters."
  }
}

variable "proxmox_node" {
  description = "Target Proxmox node name."
  type        = string
  default     = "pve-01"
}

variable "vm_datastore" {
  description = "Proxmox datastore for VM disks and EFI volumes."
  type        = string
  default     = "local-lvm"
}

variable "vlan99_bridge" {
  description = "Proxmox SDN bridge for homelab VLAN 99 (192.168.99.0/24)."
  type        = string
  default     = "vlan99"
}

variable "nixos_iso_file_id" {
  description = "Proxmox ISO volume ID used to bootstrap NixOS VMs."
  type        = string
  default     = "local:iso/nixos-minimal-26.05-x86_64-linux.iso"
}

variable "enable_nas_home" {
  description = "Provision production storage VM (nas-home). Safe in staging mode when nas_home_attach_hba = false."
  type        = bool
  default     = false
}

variable "nas_home_attach_iso" {
  description = "Attach the NixOS minimal ISO to nas-home for initial installation."
  type        = bool
  default     = true
}

variable "nas_home_attach_hba" {
  description = "Pass through PCI mapping sas3416-hba (0000:41:00.0) and enable on_boot. Keep false until TrueNAS VM 101 is powered off."
  type        = bool
  default     = false
}

variable "nas_home_agent_enabled" {
  description = "Enable QEMU guest agent polling on nas-home (set true once NixOS is installed)."
  type        = bool
  default     = false
}

variable "enable_nas_test" {
  description = "Provision lightweight NixOS test storage VM (nas-test, VMID 950) with virtual ZFS disks."
  type        = bool
  default     = false
}

variable "nas_test_attach_iso" {
  description = "Attach the NixOS minimal ISO to nas-test for initial installation."
  type        = bool
  default     = true
}

variable "nas_test_agent_enabled" {
  description = "Enable QEMU guest agent polling on nas-test (set true after NixOS is installed)."
  type        = bool
  default     = false
}
