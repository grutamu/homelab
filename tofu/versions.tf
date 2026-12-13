terraform {
  required_version = ">= 1.8.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = ">= 0.78.0, < 1.0.0"
    }
  }

  # Local state is encrypted at rest via OpenTofu AES-GCM below.
  # To use remote S3 state on Backblaze B2 (recommended over local MinIO to avoid
  # a circular dependency when rebuilding the NAS), replace this block with:
  #   backend "s3" {}
  # and run:
  #   sops exec-env secrets/tofu.yaml 'tofu -chdir=tofu init -migrate-state -backend-config=backend-b2.hcl'
  backend "local" {
    path = "terraform.tfstate"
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
