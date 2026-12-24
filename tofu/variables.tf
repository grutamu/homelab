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

variable "dmz_bridge" {
  description = "Proxmox SDN bridge for the public-facing VLAN 30 (192.168.30.0/24)."
  type        = string
  default     = "dmz30"
}

variable "nixos_iso_file_id" {
  description = "Proxmox ISO volume ID used to bootstrap or reinstall NixOS VMs."
  type        = string
  default     = "local:iso/nixos-minimal-26.05-x86_64-linux.iso"
}

variable "nas_attach_iso" {
  description = "Attach the NixOS minimal ISO to nas (for reinstall/recovery)."
  type        = bool
  default     = false
}

variable "docker_01_attach_iso" {
  description = "Attach the NixOS minimal ISO to docker-01 (for reinstall/recovery)."
  type        = bool
  default     = false
}

variable "tailscale_home_attach_iso" {
  description = "Attach the NixOS minimal ISO to tailscale-home (for reinstall/recovery)."
  type        = bool
  default     = false
}

variable "adguard_attach_iso" {
  description = "Attach the NixOS minimal ISO to adguard (for reinstall/recovery)."
  type        = bool
  default     = false
}

variable "games_attach_iso" {
  description = "Attach the NixOS minimal ISO to games (for reinstall/recovery)."
  type        = bool
  default     = false
}

variable "edge_01_attach_iso" {
  description = "Attach the NixOS minimal ISO to edge-01 (for reinstall/recovery)."
  type        = bool
  default     = false
}
