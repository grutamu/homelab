output "nas_vm_id" {
  description = "Production nas VMID."
  value       = module.nas.vm_id
}

output "docker_01_vm_id" {
  description = "Production docker-01 VMID."
  value       = module.docker_01.vm_id
}

output "tailscale_home_vm_id" {
  description = "Production tailscale-home VMID."
  value       = module.tailscale_home.vm_id
}

output "adguard_vm_id" {
  description = "Production adguard VMID."
  value       = module.adguard.vm_id
}

output "games_vm_id" {
  description = "Production games VMID."
  value       = module.games.vm_id
}

output "edge_01_vm_id" {
  description = "Production edge-01 VMID."
  value       = module.edge_01.vm_id
}
