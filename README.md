# homelab-iac

Git-based Infrastructure-as-Code for `pve-01.calzone.zone` using **OpenTofu** (Proxmox VE VMs & hardware passthrough), **NixOS Flakes** (declarative OS & services), **disko** (declarative disk partitioning), and **sops-nix** (age-encrypted secrets in Git).

## Architecture

- **Hypervisor:** Proxmox VE 9 (`pve-01.calzone.zone`), managed via dedicated least-privilege API token `tofu@pve!iac` (`OpenTofu` role) and Proxmox PCI Resource Mappings (`sas3416-hba` for `0000:41:00.0`).
- **Storage VM (`nas`):** NixOS 26.11 with OpenZFS 2.4 (`feature@fast_dedup` compatible), replacing TrueNAS VM 101 (formerly named `nas-home`; distinct from your offsite Tailscale peer `nas-01` at `100.126.242.19`) while preserving existing ZFS pools (`hdd-pool`, `ssd-pool`), mountpoints (`/mnt/hdd-pool`, `/mnt/ssd-pool`), UIDs/GIDs (`1000`, `3000`, `3001`), 3 SMB shares, 9 hardened NFS exports, Sanoid snapshots, 4 scheduled `rclone` offsite sync jobs (daily S3 replication to offsite `nas-01` / ChaMe NAS at `100.126.242.19:9000` + weekly Backblaze B2), NUT UPS netclient, native Tailscale, Scrutiny SMART collector, Prometheus exporters (`node`, `zfs`, `smartctl`), and Discord webhook failure alerts (ZFS ZED, `smartd`, systemd `OnFailure`).
- **Docker VM (`docker-01`, VM 106):** NixOS 26.11 host for the [homelab-docker](https://github.com/grutamu/homelab-docker) Compose stacks, replacing Ubuntu `docker01` (VM 102) on the same IP (`192.168.99.41`), SSH host keys and Tailscale node. NixOS owns the OS, Docker Engine (overlay2, json-file log rotation, weekly prune), Intel Arc A310 passthrough (`intel-arc-a310` mapping, render GID 993), nftables, native `node_exporter`, NUT, and bootstrap secrets (1Password Connect credentials and token, GitHub deploy key). homelab-docker keeps the stacks, `op://` app secrets and merge-to-main deploys. Disks are split: `scsi0` (100 GiB) holds the OS and `/var/lib/docker`, `scsi1` (150 GiB) holds `/docker-data`. Migration runbook with per-service test and backout plans: [docs/docker-01-cutover-plan.md](docs/docker-01-cutover-plan.md).
- **DNS VM (`adguard`, VM 108):** NixOS 26.11 AdGuard Home DNS VM (`192.168.99.5` / Tailscale `100.95.31.52`, replacing Alpine LXC 100) with declarative core DNS/filter/30d querylog settings (`mutableSettings = true` so `adguard-sync` on `docker-01` and `adguard-mcp` retain dynamic `filtering.rewrites` and credentials), preserved SSH host keys and Tailscale identity (`--ssh`, `--accept-dns=false`), native `node_exporter`, syslog forwarding to Alloy/Loki (`192.168.99.41:1514`), NUT UPS netclient, and Discord `OnFailure` alerts.
- **Tailscale Router VM (`tailscale-home`, VM 107):** NixOS 26.11 Tailscale subnet router (`192.168.10.0/24`, `192.168.99.0/24`) and exit node (`192.168.99.20` / Tailscale `100.83.201.23`, replacing Debian VM 103) with preserved SSH host keys and Tailscale identity (`--ssh`, `--advertise-routes`, `--advertise-exit-node`), UDP GRO forwarding, nftables (UDP `41641` open, loose reverse-path filtering), native `node_exporter`, syslog forwarding to Alloy/Loki (`192.168.99.41:1514`), NUT UPS netclient, 2 GiB swapfile, and Discord `OnFailure` alerts.

## Repository Layout

```text
.
├── flake.nix                   # NixOS hosts: nas (prod), nas-test (throwaway), docker-01, tailscale-home, adguard
├── flake.lock                  # Pinned nixpkgs (nixos-26.11), disko, sops-nix
├── Makefile                    # Daily OpenTofu, NixOS deploy, SOPS, and test commands
├── .sops.yaml                  # age recipients for secrets/*.yaml
├── docs/
│   ├── cutover-plan.md         # TrueNAS VM 101 -> nas VM 105 (done)
│   ├── rename-nas-home-to-nas.md  # Live rename runbook (nas-home -> nas)
│   └── docker-01-cutover-plan.md  # Ubuntu docker01 VM 102 -> NixOS docker-01 VM 106
├── secrets/
│   ├── tofu.yaml               # Encrypted Proxmox API token & OpenTofu state passphrase
│   ├── nas.yaml                # Encrypted production NAS secrets
│   ├── nas-test.yaml           # Encrypted disposable test secrets
│   ├── docker-01.yaml          # Encrypted docker-01 bootstrap secrets (Connect, deploy key, ...)
│   ├── tailscale-home.yaml     # Encrypted tailscale-home secrets (Discord webhook, NUT observer password)
│   └── adguard.yaml            # Encrypted adguard secrets (Discord webhook, NUT observer password)
├── tofu/
│   ├── versions.tf             # OpenTofu >= 1.8, AES-GCM state encryption, backend config
│   ├── modules/proxmox-vm/     # Reusable Proxmox VM module (OVMF, q35, serial0, PCI mappings)
│   ├── nas.tf                  # Production storage VM (defaults describe the live VM 105)
│   ├── nas-test.tf             # Throwaway test VM (VMID 950, virtual ZFS test disks)
│   ├── docker-01.tf            # Docker VM 106 (staging until docker_01_attach_gpu = true)
│   ├── tailscale-home.tf       # Tailscale subnet router / exit node VM 107 (replaces Debian VM 103)
│   └── adguard.tf              # AdGuard Home DNS VM 108 (replaces Alpine LXC 100)
├── nix/
│   ├── modules/common/         # Shared base OS, Discord alerts, Prometheus exporters, NUT client
│   ├── modules/storage/        # ZFS, SMB/NFS shares, Sanoid, rclone backups, Scrutiny
│   ├── modules/docker/         # Docker Engine, Intel Arc GPU, homelab-docker deploy plumbing
│   └── hosts/
│       ├── nas/                # Production NAS host (192.168.99.10)
│       ├── nas-test/           # Throwaway test NAS host (192.168.99.19)
│       ├── docker-01/          # Docker host (staging 192.168.99.49, production 192.168.99.41)
│       ├── tailscale-home/     # Tailscale router / exit node (staging 192.168.99.29, production 192.168.99.20)
│       └── adguard/            # AdGuard Home DNS host (staging 192.168.99.59, production 192.168.99.5)
└── tests/
    ├── verify_nas.sh           # Automated end-to-end integration test suite (nas-test)
    ├── verify_docker.sh        # docker-01 verification (MODE=staging | production)
    ├── verify_tailscale_home.sh # tailscale-home verification (MODE=staging | production)
    └── verify_adguard.sh       # adguard verification (MODE=staging | production)
```

## Prerequisites & Secrets

1. **Back up your age private key** (`~/.config/sops/age/keys.txt`) into 1Password immediately. Without it, `secrets/*.yaml` cannot be decrypted.
2. Local CLI tools required: `tofu` (`brew install opentofu`), `sops`, `age`.
3. **OpenTofu Remote State & Encryption (Cloudflare R2):**
   - State is stored remotely in Cloudflare R2 bucket `homelab-iac-tofu-state` (`proxmox/terraform.tfstate`) with native S3 lockfile (`use_lockfile = true`), completely independent of the homelab/NAS.
   - OpenTofu native AES-GCM client-side state & plan encryption is enforced in `tofu/versions.tf` using `TF_VAR_state_passphrase` from `secrets/tofu.yaml`, alongside the bucket-scoped R2 S3 credentials (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`).

## Common Commands

```bash
make help                 # List all targets
make tofu-validate        # Format-check and validate OpenTofu configs
make tofu-plan            # Should report "No changes" (defaults describe the live VMs)
make tofu-plan-test       # Plan throwaway nas-test VM (VMID 950)
make sops-edit-nas        # Populate production secrets in secrets/nas.yaml
make deploy-nas           # Sync flake and rebuild nas (192.168.99.10)
make eval-docker-01       # Evaluate docker-01 on nas (this workstation has no nix)
make test-docker-01       # Verify docker-01 end to end (MODE=staging variant: test-docker-01-staging)
```

> [!WARNING]
> `enable_nas` defaults to `true` because VM 105 is production. Passing `-var=enable_nas=false` plans a **destroy** of VM 105, which is what the staging-era Makefile test targets used to do.

## Production Cutover Runbook (TrueNAS VM 101 -> `nas` VM 105)

> [!NOTE]
> VM 105 was originally named `nas-home`. To roll the rename out to the live host, follow [docs/rename-nas-home-to-nas.md](docs/rename-nas-home-to-nas.md).

TrueNAS VM 101 stays intact and untouched until you explicitly perform this cutover.

### 1. Prepare `nas` Secrets
All 7 production secrets (SMB NT hashes for `veeam` & `zbardwell`, Discord webhook, NUT `observer` password, offsite `nas-01` / ChaMe S3 keys, and Backblaze B2 credentials) are populated and SOPS-encrypted in `secrets/nas.yaml`. To edit any secret later:
```bash
make sops-edit-nas
```

### 2. Provision & Install `nas` (Reversible Window)
1. Pause NFS consumers cleanly (`docker-01` or unmount NFS shares; avoid active `vzdump`).
2. Gracefully shut down TrueNAS VM `101` (`qm shutdown 101`) and disable autoboot (`qm set 101 --onboot 0`). **Do not delete VM 101.**
3. Enable `nas` in `tofu/terraform.tfvars` (`enable_nas = true`, `nas_attach_iso = true`) and run:
   ```bash
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml 'tofu -chdir=tofu apply'
   ```
4. Boot `nas` from the NixOS ISO, partition `/dev/sda` via `disko`, generate `/mnt/etc/ssh/ssh_host_ed25519_key`, add its `ssh-to-age` public key to `.sops.yaml` under `&nas`, run `sops updatekeys -y secrets/nas.yaml`, and install:
   ```bash
   nixos-install --no-root-passwd --flake /tmp/homelab-iac#nas
   ```
5. Detach the ISO (`nas_attach_iso = false`, re-apply OpenTofu) and reboot into `nas` (`192.168.99.10`).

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
4. Authenticate Tailscale (`tailscale up --hostname=nas`), verify SMB (`veeam`, `zbardwell`), NFS mounts from `pve-01` & `docker-01`, `rclone sync --dry-run` against offsite `nas-01` (`100.126.242.19:9000`) & B2, `sanoid --cron --verbose`, and `upsc rack-ups@192.168.99.204:3493`.

### Instant Rollback to TrueNAS VM 101
If anything goes wrong during burn-in (as long as `zpool upgrade` was not run):
1. `zpool export hdd-pool ssd-pool` on `nas` and shut down VM `105`.
2. Set `enable_nas = false` (or disable `onboot` on VM `105`).
3. Re-enable and start TrueNAS VM `101` (`qm set 101 --onboot 1 && qm start 101`).

## Ubuntu `docker01` (VM 102) -> NixOS `docker-01` (VM 106)

Follow [docs/docker-01-cutover-plan.md](docs/docker-01-cutover-plan.md): stage VM 106 next to the live VM, verify it with `make test-docker-01-staging`, pre-seed data, then a ~10 minute cutover that moves `192.168.99.41`, the Arc A310 and the Tailscale node. VM 102 stays intact for a 2-minute rollback.

## Adding Future VMs

1. Create a Proxmox PCI mapping by hand if passing through hardware (`pvesh create /cluster/mapping/pci ...`). The `tofu@pve` role has `Mapping.Use` but not `Mapping.Modify`.
2. Add `tofu/<name>.tf` invoking `module "<name>" { source = "./modules/proxmox-vm" ... }`.
3. Add `nix/hosts/<name>/{default.nix,disko.nix}` and register it under `nixosConfigurations` in `flake.nix`.
4. Add `secrets/<name>.yaml` and a creation rule in `.sops.yaml`.
