output "nas_home_vm_id" {
  description = "Production nas-home VMID (null when disabled)."
  value       = var.enable_nas_home ? module.nas_home[0].vm_id : null
}

output "nas_test_vm_id" {
  description = "Test nas-test VMID (null when disabled)."
  value       = var.enable_nas_test ? module.nas_test[0].vm_id : null
}
