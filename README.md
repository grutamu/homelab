# homelab

Unified homelab monorepo for `pve-01.calzone.zone` using **OpenTofu** (Proxmox VE VMs & hardware passthrough), **NixOS Flakes** (declarative OS & services), **disko** (declarative disk partitioning), **sops-nix** (age-encrypted host secrets in Git), and **Docker Compose** (self-hosted application stacks with 1Password Connect secret injection).

## Architecture

- **Hypervisor:** Proxmox VE 9 (`pve-01.calzone.zone`), managed via dedicated least-privilege API token `tofu@pve!iac` (`OpenTofu` role) and Proxmox PCI Resource Mappings (`sas3416-hba`, `intel-arc-a310`).
- **Storage VM (`nas`, VM 105 — `192.168.99.10`):** NixOS 26.11 with OpenZFS 2.4 (`hdd-pool`, `ssd-pool` mounted under `/mnt/*`), LSI SAS3416 HBA passthrough, 3 SMB shares, 10 hardened NFS exports, Sanoid snapshots, 4 scheduled `rclone` offsite sync jobs (daily S3 replication to offsite `nas-01` at `100.126.242.19:9000` + weekly Backblaze B2), Prometheus exporters (`node`, `zfs`, `smartctl`), syslog forwarding to Alloy/Loki, NUT UPS netclient, native Tailscale, and Discord webhook failure alerts (ZFS ZED, `smartd`, systemd `OnFailure`).
- **Docker VM (`docker-01`, VM 106 — `192.168.99.41` / `100.79.25.97`):** NixOS 26.11 host for the [`docker/`](./docker/) Compose stacks. NixOS owns the OS, Docker Engine (`overlay2`, `json-file` log rotation, weekly prune), Intel Arc A310 passthrough (`intel-arc-a310`, render GID 993), nftables, native `node_exporter`, NUT, and bootstrap secrets (1Password Connect credentials/token). Split disks: `scsi0` (100 GiB) holds OS + `/var/lib/docker`, `scsi1` (150 GiB) holds `/docker-data`.
- **Tailscale Router VM (`tailscale-home`, VM 107 — `192.168.99.20` / `100.83.201.23`):** NixOS 26.11 Tailscale subnet router (`192.168.10.0/24`, `192.168.30.0/24`, `192.168.99.0/24`) and exit node (`--ssh`, `--advertise-routes`, `--advertise-exit-node`), UDP GRO forwarding, nftables (UDP `41641` open, loose reverse-path filtering), native `node_exporter`, syslog forwarding to Alloy/Loki, NUT UPS netclient, 2 GiB swapfile, and Discord `OnFailure` alerts.
- **DNS VM (`adguard`, VM 108 — `192.168.99.5` / `100.95.31.52`):** NixOS 26.11 AdGuard Home DNS VM with declarative core DNS/filter/30d querylog settings (`mutableSettings = true` so `adguard-sync` on `docker-01` and `adguard-mcp` retain dynamic `filtering.rewrites` and credentials), Tailscale Split DNS (`--ssh`, `--accept-dns=false`), native `node_exporter`, syslog forwarding to Alloy/Loki, NUT UPS netclient, zram + 2 GiB swapfile, and Discord `OnFailure` alerts.
- **Game Server VM (`games`, VM 109 — `192.168.99.30` / `100.109.158.28`):** NixOS 26.11 CubeCoders AMP host running `ampinstmgr` + `ADS01` natively via `nix-ld` and game instances (e.g., `Minecraft01`) inside Docker (`cubecoders/ampbase:*`), declarative `nginx` + Cloudflare DNS-01 ACME TLS (`https://games.calzone.zone`), Tailscale (`--ssh`), native `node_exporter`, syslog forwarding to Alloy/Loki, NUT UPS netclient, zram + 4 GiB swapfile, and Discord `OnFailure` alerts. Split disks: `scsi0` (50 GiB) holds OS + `/var/lib/docker`, `scsi1` (100 GiB) holds `/home/amp`.
- **Edge VM (`edge-01`, VM 110 — `192.168.30.10`):** NixOS 26.11 Docker host for the apps strangers can reach ([`docker/edge/`](./docker/edge/)), on a network of its own. No Tailscale, no 1Password Connect, no CI runner, no NUT. Pulls its own updates from `main` nightly, and is limited by three firewalls: nftables, Proxmox (`tofu/edge-01.tf`), and the router. Split disks: `scsi0` (40 GiB) holds OS + `/var/lib/docker`, `scsi1` (40 GiB) holds `/docker-data`. Runs Plex, Seerr and Wizarr: [`docs/runbooks/edge-01.md`](./docs/runbooks/edge-01.md).
- **GPU Host (`gpu-host`, bare metal — DHCP on `192.168.1.0/24` / `100.123.167.70`):** The only bare-metal PC (`homelab.platform = "bare-metal"`): i7-14700K + RTX 3090 inference box that dual-boots Windows from a separate NVMe (chosen in the firmware boot menu). NixOS 26.11 with the NVIDIA open driver (`production`), `nvidia-persistenced` and a 290 W power limit, Docker with CDI GPU passthrough for the `club-3090` model estate (compose `driver: nvidia` still works), native `node_exporter` + `nvidia_gpu_exporter`, `nix-ld` for the user-level T3 Code service, RGB-off timers (liquidctl/OpenRGB), Tailscale (`--ssh`), syslog to Alloy over Tailscale, and Discord `OnFailure` alerts. Migration: [`docs/runbooks/gpu-host-nixos.md`](./docs/runbooks/gpu-host-nixos.md).
- **Photo Kiosk (`pikiosk`, Raspberry Pi Zero 2 W — wifi / `100.86.212.93`):** NixOS 26.11 with the Raspberry Pi vendor kernel (`nixos-raspberrypi`). Shows Immich photos with `pikiosk-frame`, or a YouTube link with `mpv`, switched from Home Assistant over MQTT. Off from 22:00 to 07:00, recovers its own wifi, native `node_exporter` plus kiosk metrics, syslog to Alloy/Loki. Built elsewhere and pushed. Install and rollback: [`docs/runbooks/pikiosk-nixos.md`](./docs/runbooks/pikiosk-nixos.md).

## Repository Layout

```text
.
├── AGENTS.md                   # Local & cloud AI operator manual + task-to-skill router
├── .claude/skills/             # 16 domain ops skills (symlinked at .agents/skills)
├── flake.nix                   # NixOS hosts: nas, docker-01, tailscale-home, adguard, games, edge-01, gpu-host, pikiosk
├── flake.lock                  # Pinned nixpkgs (nixos-26.11), disko, sops-nix, nixos-raspberrypi
├── Makefile                    # Daily OpenTofu, NixOS deploy, eval, SOPS, and verify commands
├── .sops.yaml                  # age recipients for secrets/*.yaml
├── secrets/
│   ├── tofu.yaml               # Encrypted Proxmox API token, R2 S3 creds & state passphrase
│   ├── nas.yaml                # Encrypted nas secrets
│   ├── docker-01.yaml          # Encrypted docker-01 bootstrap secrets
│   ├── tailscale-home.yaml     # Encrypted tailscale-home secrets
│   ├── adguard.yaml            # Encrypted adguard secrets
│   ├── games.yaml              # Encrypted games secrets (Discord, NUT, Cloudflare ACME)
│   ├── edge-01.yaml            # Encrypted edge-01 secrets (Discord, Cloudflare Tunnel)
│   ├── gpu-host.yaml           # Encrypted gpu-host secrets (Discord)
│   └── pikiosk.yaml            # Encrypted pikiosk secrets (wifi, Immich, MQTT)
├── scripts/
│   ├── bootstrap-installer-ssh.sh  # QMP + serial helper to bootstrap SSH on a NixOS installer ISO
│   ├── flash-pikiosk.sh        # Writes the pikiosk image, host key and saved state to an SD card
│   └── ops/                    # Deterministic homelab-ops CLI, alert catalog, drift tests, and Qwen eval harness
├── tofu/
│   ├── versions.tf             # OpenTofu >= 1.8, AES-GCM state encryption, R2 S3 backend
│   ├── modules/proxmox-vm/     # Reusable Proxmox VM module (OVMF, q35, serial0, PCI mappings)
│   ├── nas.tf                  # VM 105 (storage + sas3416-hba)
│   ├── docker-01.tf            # VM 106 (Docker + intel-arc-a310)
│   ├── tailscale-home.tf       # VM 107 (Tailscale subnet router & exit node)
│   ├── adguard.tf              # VM 108 (AdGuard Home DNS)
│   ├── games.tf                # VM 109 (CubeCoders AMP game server host)
│   └── edge-01.tf              # VM 110 (public-facing apps) and its Proxmox firewall
├── nix/
│   ├── modules/common/         # Shared base OS, Discord alerts, auto-upgrades, Prometheus exporters, NUT client
│   ├── modules/storage/        # ZFS, SMB/NFS shares, Sanoid, rclone backups, SnapRAID/mergerfs
│   ├── modules/docker/         # Docker Engine, Intel Arc GPU, docker/deploy.sh plumbing
│   ├── modules/pikiosk/        # Photo kiosk: pikiosk-frame (Go), YouTube, MQTT, metrics, wifi recovery
│   ├── modules/amp/            # CubeCoders AMP (ampinstmgr .deb, nix-ld, Docker, nginx/ACME)
│   └── hosts/
│       ├── nas/                # 192.168.99.10
│       ├── docker-01/          # 192.168.99.41
│       ├── tailscale-home/     # 192.168.99.20
│       ├── adguard/            # 192.168.99.5
│       ├── games/              # 192.168.99.30
│       ├── edge-01/            # 192.168.30.10
│       ├── gpu-host/           # bare metal, 100.123.167.70
│       └── pikiosk/            # Raspberry Pi Zero 2 W, 100.86.212.93
├── docker/                     # Docker Compose stacks & deploy.sh (see docker/README.md)
├── docs/
│   └── runbooks/               # Restore, logging, GPU inference, and local-LLM ops runbooks
└── tests/
    ├── verify_nas.sh           # Read-only production healthcheck for nas
    ├── verify_docker.sh        # Production healthcheck for docker-01 + stacks
    ├── verify_tailscale_home.sh # Production healthcheck for tailscale-home
    ├── verify_adguard.sh       # Production healthcheck for adguard
    ├── verify_games.sh         # Production healthcheck for games (AMP + Docker + TLS)
    ├── verify_edge_01.sh       # Production healthcheck for edge-01, including what it must not reach
    ├── verify_pikiosk.sh       # Production healthcheck for pikiosk
    └── verify_gpu_host.sh      # Production healthcheck for gpu-host (NVIDIA + CDI + exporters)
```

## Prerequisites & Secrets

1. **Back up your age private key** (`~/.config/sops/age/keys.txt`) in 1Password. Without it, `secrets/*.yaml` cannot be decrypted.
2. Local CLI tools required: `tofu` (`brew install opentofu`), `sops`, `age`.
3. **OpenTofu Remote State & Encryption (Cloudflare R2):**
   - State is stored remotely in Cloudflare R2 bucket `homelab-iac-tofu-state` (`proxmox/terraform.tfstate`) with native S3 lockfile (`use_lockfile = true`), independent of the homelab/NAS.
   - OpenTofu native AES-GCM client-side state & plan encryption is enforced in `tofu/versions.tf` using `TF_VAR_state_passphrase` from `secrets/tofu.yaml`, alongside the bucket-scoped R2 S3 endpoint and credentials (`AWS_ENDPOINT_URL_S3` / `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`).

## Automated OS Updates

- **Flake updates:** Renovate's `nix` manager (`lockFileMaintenance` in `renovate.json`) opens one PR on the 1st of each month to refresh `flake.lock` (`nixos-26.11`, `disko`, `sops-nix`). `.github/workflows/validate.yml` evaluates all NixOS host configurations on every PR touching `flake.nix`, `flake.lock`, or `nix/`, and Renovate auto-merges the PR via GitHub once `validate` and `lint` pass (skipping the Docker AI review workflow).
- **Host rollout:** Every host except `pikiosk` enables `homelab.autoUpgrade` (`nix/modules/common/autoupgrade.nix`), which runs `nixos-rebuild` against `github:grutamu/homelab/main#<host>` (using `main`'s committed `flake.lock`) on a staggered Wednesday morning schedule (`America/Chicago`) with Discord `OnFailure` alerts:
  - `adguard` `04:00` → `tailscale-home` `04:15` → `games` `04:30` → `docker-01` `05:00` → `edge-01` `05:10` (`allowReboot = true` within `04:00–05:30` only when kernel/initrd/modules change)
  - `nas` `04:45` and `gpu-host` `05:15` (`allowReboot = false` — userspace updates switch live, while kernel updates wait for a manual reboot so storage/NFS and the Windows dual-boot / inference box are never rebooted unattended; `persistent = true` catches up whenever a host is next online)

## Common Commands

```bash
make help                   # List all targets
make tofu-validate          # Format-check and validate OpenTofu configs
make tofu-plan              # Plan Proxmox VM infrastructure (expect "No changes")
make eval                   # Evaluate all 8 NixOS host configs on nas (workstation has no nix)
make deploy-nas             # Sync flake and rebuild nas (192.168.99.10)
make deploy-docker-01       # Sync flake and rebuild docker-01 (192.168.99.41)
make deploy-tailscale-home  # Sync flake and rebuild tailscale-home (192.168.99.20)
make deploy-adguard         # Sync flake and rebuild adguard (192.168.99.5)
make deploy-games           # Sync flake and rebuild games (192.168.99.30)
make deploy-edge-01         # Sync flake and rebuild edge-01 (192.168.30.10)
make deploy-gpu-host        # Sync flake and rebuild gpu-host (100.123.167.70, over Tailscale)
make deploy-pikiosk         # Build on gpu-host and switch pikiosk (100.86.212.93, over Tailscale)
make test-nas               # Run production verification suite on nas
make test-docker-01         # Run production verification suite on docker-01
make test-tailscale-home    # Run production verification suite on tailscale-home
make test-adguard           # Run production verification suite on adguard
make test-games             # Run production verification suite on games
make test-edge-01           # Run production verification suite on edge-01
make test-gpu-host          # Run production verification suite on gpu-host
make test-pikiosk           # Run production verification suite on pikiosk
make sops-edit-nas          # Edit encrypted secrets in secrets/nas.yaml
make ops-doctor             # Check operator environment & local gpu-host LLM health
make ops-preflight          # Run all offline PR validation & convention checks
make ops-test               # Run offline ops toolkit & skill consistency unit tests
make ops-eval               # Benchmark local gpu-host Qwen on the 10 main closed-loop scenarios (--suite all runs 25)
```

## Reinstalling a VM (Disaster Recovery)

Each VM exposes a `<name>_attach_iso` variable in `tofu/variables.tf` (default `false`):

1. Attach the NixOS minimal ISO (also disables QEMU guest-agent polling and raises RAM to 4 GiB on 1 GiB VMs):
   ```bash
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=adguard_attach_iso=true'
   ```
2. Boot the VM from the ISO and run `scripts/bootstrap-installer-ssh.sh <vmid>` to authorize SSH and print the installer IP.
3. Partition with `disko`, restore `/mnt/etc/ssh/ssh_host_*` (or update the host's age key in `.sops.yaml` and run `sops updatekeys`), run `nixos-install --no-root-passwd --flake /tmp/homelab#<host>`, then re-apply OpenTofu with default variables to detach the ISO.

## Adding Future VMs

1. Create a Proxmox PCI mapping by hand if passing through hardware (`pvesh create /cluster/mapping/pci ...`). The `tofu@pve` role has `Mapping.Use` but not `Mapping.Modify`.
2. Add `tofu/<name>.tf` invoking `module "<name>" { source = "./modules/proxmox-vm" ... }`.
3. Add `nix/hosts/<name>/{default.nix,disko.nix}` and register it under `nixosConfigurations` in `flake.nix`.
4. Add `secrets/<name>.yaml` and a creation rule in `.sops.yaml`.
