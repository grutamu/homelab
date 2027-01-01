# Production NixOS VM for the public-facing apps in docker/edge/ (VM 110).
# Requires the SDN VNet `dmz30` on pve-01, which is created by hand: this token
# has SDN.Use but not SDN.Allocate.
module "edge_01" {
  source = "./modules/proxmox-vm"

  node_name   = var.proxmox_node
  vm_id       = 110
  name        = "edge-01"
  description = "NixOS Docker host for public-facing apps (Plex, Seerr, Wizarr), isolated on VLAN 30"
  tags        = concat(local.common_tags, ["docker", "edge", "prod"])
  on_boot     = true
  started     = true
  cores       = 8
  # Plex transcodes on the CPU here. Half the default weight, so a busy evening
  # slows Plex down before it slows DNS or the internal apps.
  cpu_units     = 50
  cpu_type      = "host"
  memory_mb     = 6144
  datastore_id  = var.vm_datastore
  bridge        = var.dmz_bridge
  net_queues    = 4
  iso_file_id   = var.edge_01_attach_iso ? var.nixos_iso_file_id : null
  agent_enabled = !var.edge_01_attach_iso
  # Last: it needs nas (media) and nothing needs it.
  startup_order = 4

  # scsi0: ESP + / (Nix store, /var/lib/docker images)
  # scsi1: /docker-data (bind-mounted app state)
  disks = [
    {
      interface = "scsi0"
      size_gb   = 40
    },
    {
      interface = "scsi1"
      size_gb   = 40
    }
  ]
}

# The firewall outside the VM. Someone with root on edge-01 can switch off the
# VM's own rules, but not these. The router enforces the same limits again.
resource "proxmox_virtual_environment_firewall_options" "edge_01" {
  node_name = var.proxmox_node
  vm_id     = module.edge_01.vm_id

  # Off while installing, because the installer needs DHCP. The router's rules
  # still apply then.
  enabled       = !var.edge_01_attach_iso
  input_policy  = "DROP"
  output_policy = "DROP"
  log_level_in  = "info"
  log_level_out = "info"

  # Only its own MAC address and the address in the ipset below.
  macfilter = true
  ipfilter  = true
  dhcp      = false
  ndp       = false
  radv      = false
}

# The name is special: Proxmox applies `ipfilter-net0` to the VM's first NIC.
resource "proxmox_virtual_environment_firewall_ipset" "edge_01_address" {
  node_name = var.proxmox_node
  vm_id     = module.edge_01.vm_id
  name      = "ipfilter-net0"
  comment   = "Addresses edge-01 may send from"

  cidr {
    name = "192.168.30.10"
  }
}

resource "proxmox_virtual_environment_firewall_rules" "edge_01" {
  node_name = var.proxmox_node
  vm_id     = module.edge_01.vm_id

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "32400"
    comment = "Plex, open to everyone"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    source  = "192.168.99.41"
    proto   = "tcp"
    dport   = "5055,9100"
    comment = "docker-01: Maintainerr to Seerr, Prometheus to node_exporter"
  }

  # The datacenter-level `management` ipset, shared with the node's own rules.
  rule {
    type    = "in"
    action  = "ACCEPT"
    source  = "+dc/management"
    proto   = "tcp"
    dport   = "22"
    comment = "SSH from admin devices and the Tailscale router"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    dest    = "192.168.99.10"
    proto   = "tcp"
    dport   = "2049"
    comment = "nas: media, read-only NFSv4"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    dest    = "192.168.99.41"
    proto   = "tcp"
    dport   = "8444"
    comment = "docker-01: Seerr's limited route to Radarr and Sonarr"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    dest    = "192.168.99.41"
    proto   = "udp"
    dport   = "1514"
    comment = "docker-01: syslog"
  }

  # Must stay above the internet rules, which have no destination of their own.
  rule {
    type    = "out"
    action  = "DROP"
    dest    = "10.0.0.0/8,100.64.0.0/10,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16"
    log     = "info"
    comment = "Everything else at home"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "53,80,443,7844"
    comment = "Internet: DNS, web, Cloudflare Tunnel"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    proto   = "udp"
    dport   = "53,123,7844"
    comment = "Internet: DNS, NTP, Cloudflare Tunnel"
  }
}
