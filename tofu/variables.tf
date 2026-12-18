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

# nas defaults describe the live production VM (cut over from TrueNAS),
# so a bare `tofu plan`/`apply` is a no-op for it. With the old staging-era
# defaults (enable_nas = false) a plan proposed destroying VM 105.
variable "enable_nas" {
  description = "Manage the production storage VM (nas, VMID 105). Setting this to false DESTROYS VM 105."
  type        = bool
  default     = true
}

variable "nas_attach_iso" {
  description = "Attach the NixOS minimal ISO to nas (only for a reinstall)."
  type        = bool
  default     = false
}

variable "nas_attach_hba" {
  description = "Pass through PCI mapping sas3416-hba (0000:41:00.0), 16 GiB RAM and on_boot. false = staging mode (no pools); only for a TrueNAS rollback."
  type        = bool
  default     = true
}

variable "nas_agent_enabled" {
  description = "Enable QEMU guest agent polling on nas."
  type        = bool
  default     = true
}

# docker-01 defaults describe the live production VM (cut over from Ubuntu VM 102),
# so a bare `tofu plan`/`apply` is a no-op for both nas and docker-01.
variable "enable_docker_01" {
  description = "Manage the production Docker host (docker-01, VMID 106). Setting this to false DESTROYS VM 106."
  type        = bool
  default     = true
}

variable "docker_01_attach_iso" {
  description = "Attach the NixOS minimal ISO to docker-01 (only for a reinstall)."
  type        = bool
  default     = false
}

variable "docker_01_attach_gpu" {
  description = "Pass through PCI mapping intel-arc-a310 (0000:3f:00.0), 16 GiB RAM, on_boot and startup order 3. false = staging mode (only for a rollback to Ubuntu VM 102)."
  type        = bool
  default     = true
}

variable "docker_01_agent_enabled" {
  description = "Enable QEMU guest agent polling on docker-01."
  type        = bool
  default     = true
}

variable "docker_01_started" {
  description = "Power state of docker-01. Set false only to park VM 106 during a rollback to Ubuntu VM 102."
  type        = bool
  default     = true
}

variable "enable_tailscale_home" {
  description = "Manage the Tailscale subnet router / exit node VM (tailscale-home, VMID 107). Setting this to false DESTROYS VM 107."
  type        = bool
  default     = true
}

variable "tailscale_home_prod" {
  description = "Production mode for tailscale-home (enables on_boot, startup order 1, and prod tag). false = staging while Debian VM 103 is active."
  type        = bool
  default     = true
}

variable "tailscale_home_attach_iso" {
  description = "Attach the NixOS minimal ISO to tailscale-home (only for initial install or reinstall)."
  type        = bool
  default     = false
}

variable "tailscale_home_agent_enabled" {
  description = "Enable QEMU guest agent polling on tailscale-home (set true after NixOS is installed)."
  type        = bool
  default     = true
}

variable "enable_adguard" {
  description = "Manage the AdGuard Home DNS VM (adguard, VMID 108). Setting this to false DESTROYS VM 108."
  type        = bool
  default     = true
}

variable "adguard_prod" {
  description = "Production mode for adguard (enables on_boot, startup order 1, and prod tag). false = staging while Alpine LXC 100 is active."
  type        = bool
  default     = true
}

variable "adguard_attach_iso" {
  description = "Attach the NixOS minimal ISO to adguard (only for initial install or reinstall)."
  type        = bool
  default     = false
}

variable "adguard_agent_enabled" {
  description = "Enable QEMU guest agent polling on adguard (set true after NixOS is installed)."
  type        = bool
  default     = true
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
