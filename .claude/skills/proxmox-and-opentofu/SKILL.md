---
name: proxmox-and-opentofu
description: Manage Proxmox VE 9 VMs (VMs 105-110 on pve-01) via OpenTofu (tofu/), inspect cluster health via proxmox-ro MCP, add new VMs, or attach NixOS ISOs for VM recovery.
---

# Proxmox VE & OpenTofu (`tofu/`)

Use this skill for inspecting Proxmox (`pve-01.calzone.zone`, `192.168.10.10`), modifying VM resources/disks/firewalls under `tofu/`, adding a new Proxmox VM, or attaching a NixOS recovery ISO.

## 1. Pre-Flight Ground Truth

Read-only inspection first:

- **Via `homelab-portal` MCP (read-only `PVEAuditor`):**
  - `proxmox-ro_get_cluster_status`, `proxmox-ro_get_nodes`, `proxmox-ro_get_vms`, `proxmox-ro_get_vm_config`, `proxmox-ro_get_node_storage`, `proxmox-ro_list_backups`, `proxmox-ro_get_node_firewall_log`.
- **Via OpenTofu (`tofu/`, offline — works on `gpu-host` with ZERO age key!):**
  ```bash
  nix shell nixpkgs#opentofu -c sh -c 'tofu -chdir=tofu init -backend=false -input=false && tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'
  ```
  (Do NOT run `make tofu-validate` on `gpu-host`: it wraps `sops exec-env secrets/tofu.yaml`, which requires `&admin_workstation`'s age key.)

Current Proxmox VM inventory (`tofu/*.tf`):

| VMID | Name | Bridge / VLAN | Special Hardware / Notes |
|---|---|---|---|
| 105 | `nas` | `vlan99` | PCI mapping `sas3416-hba` (LSI HBA passthrough) |
| 106 | `docker-01` | `vlan99` | PCI mapping `intel-arc-a310`; split disks `scsi0` (100G) + `scsi1` (150G `/docker-data`) |
| 107 | `tailscale-home` | `vlan99` | Subnet router & exit node |
| 108 | `adguard` | `vlan99` | DNS server |
| 109 | `games` | `vlan99` | Split disks `scsi0` (50G) + `scsi1` (100G `/home/amp`) |
| 110 | `edge-01` | `dmz30` (VLAN 30) | Proxmox firewall rules in `tofu/edge-01.tf`; split disks 40G + 40G |

## 2. Hard Footguns & Invariants

1. **Remote state is encrypted in Cloudflare R2 (`homelab-iac-tofu-state`)** using OpenTofu native AES-GCM (`TF_VAR_state_passphrase` + R2 creds in `secrets/tofu.yaml`). Never commit `*.tfstate`, `*.tfvars`, or decrypted `secrets/tofu.yaml`.
2. **SOPS admin key required for `tofu-plan` / `tofu-apply`:** `secrets/tofu.yaml` is encrypted ONLY to `&admin_workstation` (`.sops.yaml`). If `~/.config/sops/age/keys.txt` is NOT present on `gpu-host`, **STOP** — `tofu plan`/`apply` must run on the admin workstation, while `tofu init -backend=false && tofu fmt -check -recursive && tofu validate` works offline anywhere!
3. **`proxmox-ro` MCP is read-only by token (`PVEAuditor`).** Write tools (`start_vm`, `delete_vm`, etc.) exist in the MCP tool list but Proxmox rejects them with `403`. Never expect `proxmox-ro` to mutate VMs.
4. **PCI Resource Mappings are created manually on `pve-01`:** `tofu@pve!iac` has `Mapping.Use` but NOT `Mapping.Modify`. New hardware passthrough requires `pvesh create /cluster/mapping/pci ...` on `pve-01` first.
5. **NEVER `tofu apply` without explicit user approval and reviewing the exact plan.** Check that zero VMs or disks show `destroy` / `must be replaced`!
6. **`edge-01` firewall (`tofu/edge-01.tf`) is one of three security boundaries.** Never widen outbound rules to private subnets (`192.168.x`, `10.x`, `172.16-31.x`) except the explicitly documented NAS NFS / `docker-01:8444` / DNS rules.
7. **Always `tofu/` edits are High-Blast-Radius:** Call out exact VM changes, expected reboot/replacement impact, and rollback in the PR description.

## 3. Procedure A — Offline OpenTofu Validation (Works on `gpu-host` Without Age Key)

```bash
# On workstation (with tofu installed) or on gpu-host via nix shell:
nix shell nixpkgs#opentofu -c sh -c '
  tofu -chdir=tofu init -backend=false -input=false &&
  tofu -chdir=tofu fmt -check -recursive &&
  tofu -chdir=tofu validate
'
```

## 4. Procedure B — Planning / Applying a VM Change (Admin Workstation w/ Age Key + `make`, Only When Asked)

```bash
# Run on admin workstation (requires ~/.config/sops/age/keys.txt + make; NOT on gpu-host):
make tofu-validate
make tofu-plan
```

Inspect EVERY line of `tofu plan`:
- Expected for normal repo state: `No changes.`
- If any resource says `-/+ destroy and then create replacement` on a production VM or disk → **STOP IMMEDIATELY** and escalate to the user!
- Only run `tofu apply` after the user explicitly reviews and approves the plan.

## 5. Procedure C — Adding a Future Proxmox VM

1. If hardware passthrough is needed, ask the user to create the Proxmox PCI mapping on `pve-01` (`pvesh create /cluster/mapping/pci ...`).
2. Add `tofu/<name>.tf` calling `module "<name>" { source = "./modules/proxmox-vm" ... }`, add `<name>_attach_iso` variable in `tofu/variables.tf`, and expose outputs in `tofu/outputs.tf`.
3. Add `nix/hosts/<name>/{default.nix,disko.nix}` and register `<name>` in `flake.nix`.
4. Add host age recipient + creation rule in `.sops.yaml` and create encrypted `secrets/<name>.yaml`.
5. Add deploy/eval/test/sops targets in `Makefile`, add `tests/verify_<name>.sh`, add Prometheus `node_exporter` scrape target in `docker/monitoring/prometheus/prometheus.yaml`, and update `README.md` + `AGENTS.md`.

## 6. Procedure D — Attaching NixOS ISO for VM Reinstall / Recovery

Only when executing disaster recovery (load `disaster-recovery-and-drills` too):

```bash
# 1. Attach ISO (disables guest-agent polling & bumps 1 GiB VMs to 4 GiB RAM)
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
  'tofu -chdir=tofu apply -var=<name>_attach_iso=true'

# 2. Boot VM from ISO, wait for shell prompt, then bootstrap SSH over QMP+serial
scripts/bootstrap-installer-ssh.sh <vmid>

# 3. After disko + SSH host key restore/update + nixos-install, detach ISO:
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
  'tofu -chdir=tofu apply'
```

## 7. Procedure E — Proxmox VE Hypervisor Platform Upgrades (`pve-01` — TIER 3)

Upgrading `pve-01` itself (`192.168.10.10` / Tailscale `100.103.82.4`) is ALWAYS human-executed on `pve-01` — provide this exact checklist:

1. **Pre-upgrade backup verification:** Confirm recent `vzdump` backups exist on `nas` AND offsite ChaMe S3 / B2, plus fresh Backrest snapshot.
2. **Minor point update (`apt update && apt full-upgrade`):**
   - Check if kernel/QEMU updates require a hypervisor reboot (`[ -f /var/run/reboot-required ]`).
   - Before rebooting `pve-01`, cleanly stop VMs in dependency order: `edge-01` (110) → `docker-01` (106) → `games` (109) → `adguard` (108) → `tailscale-home` (107) → `nas` (105) LAST (so NFS clients unmount cleanly!).
3. **Major Proxmox release upgrade (e.g., PVE 9 → 10):** Run upstream checker (`pve9to10 --full` or equivalent), resolve all FAILs/WARNs, update Debian/Proxmox APT repos, run `apt dist-upgrade` inside `tmux` on console, reboot.
4. **Post-reboot verification:**
   - Verify PCI passthrough mappings (`sas3416-hba` on VM 105 `nas`, `intel-arc-a310` on VM 106 `docker-01`) attached cleanly.
   - Verify `systemctl status pve-firewall-loki.service` is active on `pve-01` (required for `edge-01` break-in alarm!).
   - Run `python3 scripts/ops/homelab-ops.py triage --overview` and `verify` across all 6 VMs.

## 8. Verification Gate

```bash
nix shell nixpkgs#opentofu -c sh -c 'tofu -chdir=tofu init -backend=false -input=false && tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'
python3 scripts/ops/homelab-ops.py preflight
```

## 9. Stop & Escalate Triggers

STOP immediately if:
- `~/.config/sops/age/keys.txt` is missing when a live `tofu plan`/`apply` is needed.
- `tofu plan` proposes destroying or replacing any existing VM, disk, or PCI passthrough device.
- A change weakens `tofu/edge-01.tf` Proxmox firewall isolation.
- Proxmox node `pve-01` shows storage full (`>90%`) or missing backup storage (`truenas`).
