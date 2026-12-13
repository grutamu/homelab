# Reads PROXMOX_VE_ENDPOINT, PROXMOX_VE_API_TOKEN, and PROXMOX_VE_INSECURE
# from the environment (loaded via `sops exec-env secrets/tofu.yaml`).
provider "proxmox" {}
