---
name: disaster-recovery-and-drills
description: Execute the recovery decision matrix across Backrest granular restores, Proxmox VM restores, offsite ChaMe S3 / Backblaze B2 recovery, full IaC rebuilds, gpu-host/pikiosk recovery, Pocket ID rollback, break-glass auth, and non-destructive restore drills.
---

# Disaster Recovery & Verification Drills

Use this skill for major outages, full VM/host rebuilds, running the non-destructive backup restore drill, recovering `gpu-host` or `pikiosk`, or break-glass access when SSO (`auth.calzone.zone`) or DNS (`adguard`) is down.

**Every mutating recovery step in this skill is TIER 3 — NEVER execute destructive recovery commands without explicit user confirmation of the exact plan and target.**

## 1. Recovery Decision Matrix (Pick the Fastest Safe Path)

| Failure Scenario | Primary Recovery Path | Runbook / Skill |
|---|---|---|
| Single config/file lost on `docker-01` | Backrest (Restic) granular restore from `/backups` (`/source/<stack>`) | `docs/runbooks/restore.md` §1 + `storage-nas-and-backups` |
| Corrupted DB or failed Immich/app migration | Backrest SQL dump from `/source/db-dumps/<db>.sql` (strip PG17 `transaction_timeout` for PG16!) | `docs/runbooks/restore.md` §2 + `storage-nas-and-backups` |
| `docker-01` or any Proxmox VM broken | **Proxmox `vzdump` restore** from `truenas` backup storage (nightly 21:00) | `docs/runbooks/restore.md` §3 |
| Local Proxmox backup missing / `nas` lost | Download `vzdump` or Restic repo from **ChaMe S3** (`nas-01`, daily) or **Backblaze B2** (weekly) | `docs/runbooks/restore.md` §4 Step 1 |
| Full VM rebuild from IaC (`tofu` + NixOS) | `tofu apply -var=<vm>_attach_iso=true` → `scripts/bootstrap-installer-ssh.sh <vmid>` → `disko` → restore/update SSH host key → `nixos-install` → detach ISO | `README.md` + `proxmox-and-opentofu` |
| Bad NixOS switch on reachable host | `ssh -i ~/.ssh/truenas root@<host-ip> 'nixos-rebuild switch --rollback'` (or `systemd-boot` previous gen) | `nixos-host-ops` |
| `gpu-host` booted Windows / broken EFI | Re-check `efibootmgr` (`Linux Boot Manager` first, Micron disk ONLY — NEVER touch Samsung Windows NVMe!) | `docs/runbooks/gpu-host-nixos.md` |
| `pikiosk` SD card dead | Build `pikiosk-image` on `gpu-host` + `sudo scripts/flash-pikiosk.sh <img.img> /dev/sdX <restore-dir>` (needs `ssh_host_ed25519_key` + `var/lib/tailscale`) | `docs/runbooks/pikiosk-nixos.md` |
| `auth.calzone.zone` (Authflair) down | **Break-glass:** Cloudflare Access MCP Portal still accepts **emailed one-time PIN**; Pocket ID v3.5.0 archive exists at `/docker-data/archive/pocket-id-2026-12-30/` | `docs/runbooks/restore.md` (Pocket ID archive) |
| `adguard` (`192.168.99.5`) down | Hosts can be reached directly by LAN/Tailscale IP (`AGENTS.md` §5); `adguard` itself uses static `1.1.1.1`/`1.0.0.1` so `nixos-rebuild` still works | `nixos-host-ops` |

## 2. Critical Recovery Prerequisites (Verify Before Anything Else)

1. **Age private key:** `~/.config/sops/age/keys.txt` (backed up in 1Password) — required to decrypt `secrets/*.yaml` and run `tofu`.
2. **Restic password:** `op://docker/backrest/RESTIC_PASSWORD` (backed up in 1Password outside `docker-01`).
3. **Host identity preservation:** Restoring `/etc/ssh/ssh_host_ed25519_key` preserves `sops-nix` decryption without re-encrypting; restoring `/var/lib/tailscale/` preserves the pinned Tailscale IP (`100.x`) that Prometheus scrapes. If a fresh key is generated instead, run `ssh-to-age`, update `.sops.yaml`, and run `sops updatekeys secrets/<host>.yaml`.
4. **Cold-host `docker-01` bootstrap invariants (`docs/runbooks/restore.md` §4):**
   - Clone `https://github.com/grutamu/homelab.git` to `/root/homelab`.
   - Start `1password` stack first (wait for `:7070/heartbeat`).
   - Create `proxy` network with exact subnet: `docker network create --subnet 172.19.0.0/16 proxy` (trusted by `cliproxyapi`!).
   - Create `/docker-data/traefik/acme.json` (`chmod 600`) before starting Traefik.
   - Restore `/docker-data` from Restic `latest:/source`, then reload all 4 DBs from consistent SQL dumps (raw copied DB data dirs may be inconsistent!).
   - Deploy `github-runner` manually after `deploy.sh`.

## 3. Procedure A — Non-Destructive Restore Drill (Safe Read/Throwaway Test)

Run periodically (or when verifying backup integrity) — **never touches live databases or `/docker-data`**:

1. Verify Backrest snapshots exist (latest + oldest) and dump `netbox.sql`, `paperless.sql`, `grimmory.sql` to a temp dir on `docker-01`.
2. Load each into a throwaway database (`netbox_restoretest`, `paperless_restoretest` with `TEMPLATE template0`, `grimmory_restoretest`), verify table counts > 0, and `DROP DATABASE` in a `trap cleanup EXIT` handler (exact script in `docs/runbooks/restore.md` §5).
3. Verify offsite replication health on `nas`:
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.10 'systemctl status rclone-sync-ssd-chame rclone-sync-hdd-chame rclone-sync-ssd-b2 rclone-sync-hdd-b2 --no-pager'
   ```
4. Verify `op://docker/backrest/RESTIC_PASSWORD` exists in 1Password (without printing its value!):
   ```bash
   op item get backrest --vault docker --fields label=RESTIC_PASSWORD --format json | jq '{id, label}'
   ```

## 4. Procedure B — Full Fleet Health Verification Sweep (Read-Only)

Run after power events, hypervisor reboots, or monthly NixOS rollouts:

```bash
# 1. Verify all 8 NixOS hosts (works on gpu-host without `make`; warn user: edge-01 fires EdgeBlockedAttempt!)
for h in nas adguard tailscale-home docker-01 games gpu-host pikiosk; do
  python3 scripts/ops/homelab-ops.py verify "$h"
done
# Optional (notifies Discord): python3 scripts/ops/homelab-ops.py verify edge-01

# 2. Verify all Docker apps & monitoring
python3 scripts/ops/homelab-ops.py triage --overview
```

## 5. Verification Gate

After ANY recovery or drill:
- Zero failed systemd units on recovered host(s) (`python3 scripts/ops/homelab-ops.py verify <host>` passes).
- All canary checks pass (`docker exec canary python -m canary verify --timeout 0`).
- Zero firing `critical` Prometheus/Loki alerts.
- Clean up temporary `/tmp/*.sql` files on `docker-01`.

## 6. Stop & Escalate Triggers

STOP immediately and require explicit user confirmation before:
- Running `disko`, `dd`, `scripts/flash-pikiosk.sh`, `qm restore`, `tofu apply`, `DROP DATABASE`, or deleting any VM/snapshot/backup.
- Touching `gpu-host` disks without first verifying `readlink -f /dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd` resolves to the 512 GB Micron (NEVER Samsung!).
- Rolling back Authflair to the Pocket ID archive (changes made in Authflair after 2026-12-27 are not in the archive).
