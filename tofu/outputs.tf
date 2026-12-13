output "nas_01_vm_id" {
  description = "Production nas-01 VMID (null when disabled)."
  value       = var.enable_nas_01 ? module.nas_01[0].vm_id : null
}

output "nas_test_vm_id" {
  description = "Test nas-test VMID (null when disabled)."
  value       = var.enable_nas_test ? module.nas_test[0].vm_id : null
}
