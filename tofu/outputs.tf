output "nas_vm_id" {
  description = "Production nas VMID (null when disabled)."
  value       = var.enable_nas ? module.nas[0].vm_id : null
}

output "nas_test_vm_id" {
  description = "Test nas-test VMID (null when disabled)."
  value       = var.enable_nas_test ? module.nas_test[0].vm_id : null
}

output "docker_01_vm_id" {
  description = "docker-01 VMID (null when disabled)."
  value       = var.enable_docker_01 ? module.docker_01[0].vm_id : null
}

output "tailscale_home_vm_id" {
  description = "tailscale-home VMID (null when disabled)."
  value       = var.enable_tailscale_home ? module.tailscale_home[0].vm_id : null
}

output "adguard_vm_id" {
  description = "adguard VMID (null when disabled)."
  value       = var.enable_adguard ? module.adguard[0].vm_id : null
}
