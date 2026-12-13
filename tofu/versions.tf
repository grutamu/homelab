terraform {
  required_version = ">= 1.8.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = ">= 0.78.0, < 1.0.0"
    }
  }

  # Remote state stored in Cloudflare R2 (independent of the homelab/NAS)
  # with native S3 lockfile and client-side AES-GCM encryption below.
  # Credentials (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY) are loaded via
  # `sops exec-env secrets/tofu.yaml`.
  backend "s3" {
    bucket = "homelab-iac-tofu-state"
    key    = "proxmox/terraform.tfstate"
    region = "auto"

    endpoints = {
      s3 = "https://b4341433eedc051f29073ba3c6dbf9fe.r2.cloudflarestorage.com"
    }

    use_lockfile                = true
    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_s3_checksum            = true
  }

  encryption {
    key_provider "pbkdf2" "state_key" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "state_cipher" {
      keys = key_provider.pbkdf2.state_key
    }

    state {
      method   = method.aes_gcm.state_cipher
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state_cipher
      enforced = true
    }
  }
}
