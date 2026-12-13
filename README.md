# homelab-iac

Git-based Infrastructure-as-Code for `pve-01.calzone.zone` using **OpenTofu** (Proxmox VE VMs & hardware passthrough), **NixOS Flakes** (declarative OS & services), **disko** (declarative disk partitioning), and **sops-nix** (age-encrypted secrets in Git).

## Architecture

- **Hypervisor:** Proxmox VE 9 (`pve-01.calzone.zone`), managed via dedicated least-privilege API token `tofu@pve!iac` (`OpenTofu` role) and Proxmox PCI Resource Mappings (`sas3416-hba` for `0000:41:00.0`).
- **Storage VM (`nas-home`):** NixOS 26.11 with OpenZFS 2.4 (`feature@fast_dedup` compatible), replacing TrueNAS VM 101 (named `nas-home` to avoid colliding with your offsite Tailscale peer `nas-01` at `100.126.242.19`) while preserving existing ZFS pools (`hdd-pool`, `ssd-pool`), mountpoints (`/mnt/hdd-pool`, `/mnt/ssd-pool`), UIDs/GIDs (`1000`, `3000`, `3001`), 3 SMB shares, 9 hardened NFS exports, Sanoid snapshots, 4 scheduled `rclone` offsite sync jobs (daily S3 replication to offsite `nas-01` / ChaMe NAS at `100.126.242.19:9000` + weekly Backblaze B2), NUT UPS netclient, native Tailscale, Scrutiny SMART collector, Prometheus exporters (`node`, `zfs`, `smartctl`), and Discord webhook failure alerts (ZFS ZED, `smartd`, systemd `OnFailure`).
- **Apps VM (future `docker-01`):** Add new VMs by reusing `tofu/modules/proxmox-vm` (supports GPU PCI mappings like Intel Arc A310) and `nix/modules/common/{base,alerts,monitoring}.nix` + a new host folder under `nix/hosts/docker-01/`.

## Repository Layout

```text
.
├── flake.nix                   # NixOS hosts: nas-home (prod), nas-test (throwaway test VM)
├── flake.lock                  # Pinned nixpkgs (nixos-26.11), disko, sops-nix
├── Makefile                    # Daily OpenTofu, NixOS deploy, SOPS, and test commands
├── .sops.yaml                  # age recipients for secrets/*.yaml
├── secrets/
│   ├── tofu.yaml               # Encrypted Proxmox API token & OpenTofu state passphrase
│   ├── nas-home.yaml           # Encrypted production NAS secrets (populate before cutover)
│   └── nas-test.yaml           # Encrypted disposable test secrets
├── tofu/
│   ├── versions.tf             # OpenTofu >= 1.8, AES-GCM state encryption, backend config
│   ├── modules/proxmox-vm/     # Reusable Proxmox VM module (OVMF, q35, serial0, PCI mappings)
│   ├── nas-home.tf             # Production storage VM (gated behind enable_nas_home = false)
│   ├── nas-test.tf             # Throwaway test VM (VMID 950, virtual ZFS test disks)
│   └── backend-b2.hcl.example  # Backblaze B2 S3 remote state template
├── nix/
│   ├── modules/common/         # Shared base OS, Discord alerts, Prometheus exporters
│   ├── modules/storage/        # ZFS, SMB/NFS shares, Sanoid, rclone backups, NUT, Scrutiny
│   └── hosts/
│       ├── nas-home/           # Production NAS host (192.168.99.10)
│       └── nas-test/           # Throwaway test NAS host (192.168.99.19)
└── tests/
    └── verify_nas.sh           # Automated end-to-end integration test suite
```

## Prerequisites & Secrets

1. **Back up your age private key** (`~/.config/sops/age/keys.txt`) into 1Password immediately. Without it, `secrets/*.yaml` cannot be decrypted.
2. Local CLI tools required: `tofu` (`brew install opentofu`), `sops`, `age`.
3. **OpenTofu State Encryption & Remote Backend:**
   - OpenTofu native AES-GCM state & plan encryption is enforced in `tofu/versions.tf` using `TF_VAR_state_passphrase` from `secrets/tofu.yaml`.
   - To move state from local encrypted storage to **Backblaze B2** (recommended over local MinIO `s3.calzone.zone` because MinIO stores data on `hdd-pool/apps/minio` on the NAS itself), copy `tofu/backend-b2.hcl.example` to `tofu/backend-b2.hcl`, switch `backend "local"` to `backend "s3" {}`, and run `tofu init -migrate-state`.

## Common Commands

```bash
make help                 # List all targets
make tofu-validate        # Format-check and validate OpenTofu configs
make tofu-plan-test       # Plan throwaway nas-test VM (VMID 950)
make sops-edit-nas-home   # Populate production secrets in secrets/nas-home.yaml
make deploy-nas-home      # Sync flake and rebuild nas-home (192.168.99.10)
```

## Production Cutover Runbook (TrueNAS VM 101 -> `nas-home` VM 105)

TrueNAS VM 101 stays intact and untouched until you explicitly perform this cutover.

### 1. Prepare `nas-home` Secrets
SMB NT hashes (`smb_passdb_hashes` for `veeam` & `zbardwell`) and TrueNAS's Samba Machine SID are already migrated. Populate the remaining credentials (`discord_webhook_url`, `nut_observer_password`, offsite `nas-01` / ChaMe S3 keys, Backblaze B2 account/key):
```bash
make sops-edit-nas-home
```

### 2. Provision & Install `nas-home` (Reversible Window)
1. Pause NFS consumers cleanly (`docker-01` or unmount NFS shares; avoid active `vzdump`).
2. Gracefully shut down TrueNAS VM `101` (`qm shutdown 101`) and disable autoboot (`qm set 101 --onboot 0`). **Do not delete VM 101.**
3. Enable `nas-home` in `tofu/terraform.tfvars` (`enable_nas_home = true`, `nas_home_attach_iso = true`) and run:
   ```bash
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml 'tofu -chdir=tofu apply'
   ```
4. Boot `nas-home` from the NixOS ISO, partition `/dev/sda` via `disko`, generate `/mnt/etc/ssh/ssh_host_ed25519_key`, add its `ssh-to-age` public key to `.sops.yaml` under `&nas_home`, run `sops updatekeys -y secrets/nas-home.yaml`, and install:
   ```bash
   nixos-install --no-root-passwd --flake /tmp/homelab-iac#nas-home
   ```
5. Detach the ISO (`nas_home_attach_iso = false`, re-apply OpenTofu) and reboot into `nas-home` (`192.168.99.10`).

### 3. Import Existing ZFS Pools (First Boot Only)
1. Import both pools **without upgrading pool features**:
   ```bash
   zpool import -f -d /dev/disk/by-partuuid hdd-pool
   zpool import -f -d /dev/disk/by-partuuid ssd-pool
   ```
   > **CRITICAL:** Do **not** run `zpool upgrade` for at least 1–2 weeks so pools remain 100% compatible with TrueNAS 25.10.6 if you roll back.
2. Preserve TrueNAS's `/mnt/*` mountpoint hierarchy so zero NFS clients need path changes:
   ```bash
   zfs set mountpoint=/mnt/hdd-pool hdd-pool
   zfs set mountpoint=/mnt/ssd-pool ssd-pool
   zfs mount -a
   ```
3. Transition the two NFSv4-ACL datasets (`ssd-pool/nas-data` and `hdd-pool/backups/veeam`) to standard POSIX ACLs for upstream Samba (`vfs_acl_xattr`):
   ```bash
   zfs set acltype=posix aclmode=discard aclinherit=discard ssd-pool/nas-data
   zfs set acltype=posix aclmode=discard aclinherit=discard hdd-pool/backups/veeam
   ```
4. Authenticate Tailscale (`tailscale up --hostname=nas-home`), verify SMB (`veeam`, `zbardwell`), NFS mounts from `pve-01` & `docker-01`, `rclone sync --dry-run` against offsite `nas-01` (`100.126.242.19:9000`) & B2, `sanoid --cron --verbose`, and `upsc rack-ups@192.168.99.204:3493`.

### Instant Rollback to TrueNAS VM 101
If anything goes wrong during burn-in (as long as `zpool upgrade` was not run):
1. `zpool export hdd-pool ssd-pool` on `nas-home` and shut down VM `105`.
2. Set `enable_nas_home = false` (or disable `onboot` on VM `105`).
3. Re-enable and start TrueNAS VM `101` (`qm set 101 --onboot 1 && qm start 101`).

## Adding Future VMs (e.g. `docker-01`)

1. Create a Proxmox PCI mapping if passing through hardware (e.g. Intel Arc A310 `0000:3f:00.0`).
2. Add `tofu/docker-01.tf` invoking `module "docker_01" { source = "./modules/proxmox-vm" ... }`.
3. Add `nix/hosts/docker-01/{default.nix,disko.nix}` and register it under `nixosConfigurations` in `flake.nix`.
4. Add `secrets/docker-01.yaml` and a creation rule in `.sops.yaml`.
