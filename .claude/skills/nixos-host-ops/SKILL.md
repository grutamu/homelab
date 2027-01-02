---
name: nixos-host-ops
description: Edit, evaluate, deploy, verify, and roll back any of the 8 NixOS hosts (nas, docker-01, tailscale-home, adguard, games, edge-01, gpu-host, pikiosk) using flake.nix and Makefile targets.
---

# NixOS Host Operations (All 8 Hosts)

Use this skill for modifying `flake.nix`, `flake.lock`, `nix/modules/**`, or `nix/hosts/**`, evaluating configurations, running host verification suites, deploying (only when asked), or rolling back a NixOS generation.

## 1. Pre-Flight Ground Truth

```bash
python3 scripts/ops/homelab-ops.py inventory --hosts
python3 scripts/ops/homelab-ops.py triage --host <hostname> --dry-run
```

Host map (`flake.nix` `nixosConfigurations`):

| Host | IP / Tailscale | Platform | Auto-Upgrade (Wed) | Auto-Reboot | Key Notes |
|---|---|---|---|---|---|
| `adguard` | `192.168.99.5` / `100.95.31.52` | VM 108 | `04:00` | Yes | `resolved` disabled; `mutableSettings = true`; static `/etc/resolv.conf` (`1.1.1.1`) |
| `tailscale-home` | `192.168.99.20` / `100.83.201.23` | VM 107 | `04:15` | Yes | Subnet router (`10/30/99`) + exit node + UDP GRO; 2 GiB swap |
| `games` | `192.168.99.30` / `100.109.158.28` | VM 109 | `04:30` | Yes | AMP `ADS01` (`nix-ld`) + Docker + nginx/ACME; 4 GiB swap |
| `nas` | `192.168.99.10` / `100.109.50.70` | VM 105 | `04:45` | **NO** | ZFS (`hdd-pool`, `ssd-pool`), SnapRAID/mergerfs, NFS/SMB, Sanoid, rclone |
| `docker-01` | `192.168.99.41` / `100.79.25.97` | VM 106 | `05:00` | Yes | Docker `overlay2` + `live-restore`, Arc A310, 1Password Connect, `authflair-key` timer |
| `edge-01` | `192.168.30.10` (no Tailscale) | VM 110 | `05:10` | Yes | DMZ VLAN 30, 3 firewalls, `edge-stack` pulls nightly `04:00`; use SSH `ControlMaster` |
| `gpu-host` | DHCP `192.168.1.x` / `100.123.167.70` | Bare metal | `05:15` | **NO** | RTX 3090 (290W, CDI), dual-boot Windows NVMe, `t3code`, `claude-code` managed-settings, `pikiosk-update` |
| `pikiosk` | Wi-Fi / `100.86.212.93` | RPi Zero 2 W | `05:45` (via `gpu-host`) | Screen-off only | Built on `gpu-host` (ARM binfmt + `nix-cache` release), never builds locally |

## 2. Hard Footguns & Invariants

1. **Docker hosts MUST match NIC by `matchConfig.Name = "en*"`, NEVER `Type = "ether"`.** Docker `veth` interfaces are also `ether` and would steal the host's static IP! (`nas` has no Docker so `Type = "ether"` is OK there only.)
2. **Never enable `allowReboot = true` on `nas` or `gpu-host`.** `nas` holds live NFS mounts for `docker-01` and `edge-01`; `gpu-host` dual-boots Windows and runs interactive inference/T3 Code.
3. **Never change `sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ]`** or regenerate host keys without updating `.sops.yaml` and running `sops updatekeys`.
4. **`adguard` MUST keep `services.resolved.enable = false` and `mutableSettings = true`** (omitting `users` and `filtering.rewrites` so `adguard-sync` dynamic records survive restarts).
5. **`nas` NFS reload warning:** Changing `homelab.storage.shares` (e.g., `edgeIp`) restarts `nfsd` and stalls all NFS clients (`docker-01`, `edge-01`) for up to **90 seconds**.
6. **`gpu-host` Docker `extraPackages = [ ctkTools ]` and NO `autoPrune`:** Removing `ctkTools` breaks `driver: nvidia` on all 267 `club-3090` compose files; enabling `autoPrune` deletes multi-GB cached engine images (`qengine` 11 GB, `llama.cpp` 7 GB).
7. **`pikiosk` kernel/firmware flags are load-bearing:** Never remove `cma-128`, `cgroup_enable=memory`, `nolpo` wifi settings, or `auto-optimise-store = false`.
8. **`edge-01` SSH rate-limiting:** Router IPS drops rapid separate SSH connections across VLANs; always reuse one connection (`ControlMaster auto`).
9. **High-blast-radius paths:** Every file under `flake.nix`, `flake.lock`, `nix/modules/common/`, and `nix/hosts/` is high-blast-radius — document affected hosts, downtime/restarts, and rollback in the PR.

## 3. Procedure A — Editing & Evaluating NixOS Configs

1. Make minimal changes under `nix/modules/` or `nix/hosts/<host>/`.
2. **Evaluate locally on `gpu-host` (fast — `nix` is installed locally!):**
   ```bash
   # Single host
   nix eval --raw ".#nixosConfigurations.<host>.config.system.build.toplevel.drvPath" && echo

   # All 8 hosts (matches validate.yml!)
   for h in nas docker-01 tailscale-home adguard games edge-01 gpu-host pikiosk; do
     printf "%-16s " "$h"
     nix eval --raw ".#nixosConfigurations.$h.config.system.build.toplevel.drvPath" && echo
   done
   ```
   (From a workstation without Nix, run `make eval` or `make eval-<host>`, which evaluates on `nas`.)
3. If `nix/modules/pikiosk/` or `nix/hosts/pikiosk/` changed, also build & test:
   ```bash
   nix build --no-link --print-build-logs .#pikiosk-frame
   # Optional full VM integration test (takes a few minutes):
   nix build .#checks.x86_64-linux.pikiosk -L
   ```
4. Run `python3 scripts/ops/homelab-ops.py preflight` and hand back on the feature branch (open a PR only when asked).

## 4. Procedure B — Deploying & Verifying (ONLY When Explicitly Requested)

Wait until changes are evaluated (and preferably merged to `main`, or Wednesday's auto-upgrade will overwrite unmerged edits!).

```bash
# Deploy a single host (requires `make`, or `nix shell nixpkgs#gnumake -c make deploy-<host>` on gpu-host)
make deploy-<host>

# Verify production health (works on gpu-host without `make`!)
python3 scripts/ops/homelab-ops.py verify <host>
```

**Notes:**
- **NEVER run `make deploy-gpu-host` or `nixos-rebuild switch` on `gpu-host` while running as the agent on `gpu-host`** — hand the command to the user so you don't interrupt your own inference server or T3 Code unit!
- `make deploy-pikiosk` builds on `gpu-host` using binary caches (`nixos-raspberrypi.cachix.org` + GitHub `nix-cache` release) and switches `pikiosk` over Tailscale. Prefer wired Ethernet on the Pi for large updates.
- `verify edge-01` (`make test-edge-01`) intentionally triggers `EdgeBlockedAttempt` on Discord — inform the user that those test alerts are expected.
- After `make deploy-docker-01`, also verify app health via `python3 scripts/ops/homelab-ops.py triage --overview`.

## 5. Procedure C — Major NixOS Release Upgrade (e.g., `nixos-26.11` → next release)

1. Work on a feature branch (`chore/nixos-upgrade-XX.YY`). Never touch `system.stateVersion` on existing hosts!
2. Update `nixpkgs.url` in `flake.nix` and check `nixos-raspberrypi` + `disko` + `sops-nix` compatibility with the new release.
3. Run `nix flake update` and evaluate ALL 8 hosts + `pikiosk-frame` + `checks.x86_64-linux.pikiosk` locally on `gpu-host`.
4. Review release notes for deprecated/renamed NixOS options (especially `services.adguardhome`, `services.sanoid`, `hardware.nvidia`, `boot.zfs.package`, `virtualisation.docker`).
5. Roll out in staged order (ONLY with user approval — lowest blast radius first), running `homelab-ops.py verify <host>` after EACH host before advancing:
   `adguard` → `tailscale-home` → `games` → `edge-01` → `docker-01` → `nas` → `gpu-host` (human runs) → `pikiosk`.

## 6. Procedure D — Rolling Back a Bad NixOS Switch

If the host is still reachable over SSH:

```bash
ssh -i ~/.ssh/truenas root@<host-ip> 'nixos-rebuild switch --rollback'
python3 scripts/ops/homelab-ops.py verify <host>
```

If the host cannot boot:
- **Proxmox VMs (105–110):** Open Proxmox console or `qm terminal <vmid>` on `pve-01` and pick the previous generation in `systemd-boot` (last 10 generations kept).
- **`gpu-host`:** Pick previous generation in `systemd-boot` menu at console.
- **`pikiosk`:** Mount SD card FIRMWARE partition on another machine and point `os_prefix` in `config.txt` at an older `nixos/<N>-default/` directory.

## 7. Verification Gate

```bash
# Local Nix eval of changed host(s) (or all 8 if nix/modules/common/ changed)
nix eval --raw ".#nixosConfigurations.<host>.config.system.build.toplevel.drvPath" && echo
python3 scripts/ops/homelab-ops.py preflight
```

## 8. Stop & Escalate Triggers

STOP and ask the user if:
- Asked to deploy or reboot `gpu-host` mid-session (self-restart hazard — hand command to user).
- A change modifies `disko.nix` (partitioning only applies at install; live disk edits risk data loss).
- A change touches `networking`, `firewall`, `tailscale`, or `openssh` on `nas`, `docker-01`, `edge-01`, or `gpu-host` — double-check you cannot lock out SSH!
- A manual reboot is needed on `nas` or `gpu-host` (confirm active workloads/mounts/Windows boot order first).
- `nix eval` fails twice with an unclear module evaluation error.
