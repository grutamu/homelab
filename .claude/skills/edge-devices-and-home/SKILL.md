---
name: edge-devices-and-home
description: Operate pikiosk (Raspberry Pi Zero 2 W photo/YouTube frame), games (CubeCoders AMP NixOS VM), Home Assistant (via HA MCP skill guide + NUT UPS + MQTT), and the public friend guides site (docs/site/ -> guide.calzone.zone).
---

# Edge Devices (`pikiosk`, `games`), Home Assistant & Friend Guides

Use this skill for `pikiosk` (`100.86.212.93`), `games` (`192.168.99.30` / `games.calzone.zone`), Home Assistant (`192.168.99.204`), NUT UPS alerts, or friend setup guides (`docs/site/` → `https://guide.calzone.zone`).

## 1. Pre-Flight Ground Truth

```bash
python3 scripts/ops/homelab-ops.py triage --host pikiosk --dry-run
python3 scripts/ops/homelab-ops.py triage --host games --dry-run
```

**Mandatory Home Assistant rule:** Before ANY Home Assistant lookup, automation, entity, script, dashboard, or upgrade request, **ALWAYS call `home-assistant_ha_get_skill_guide()` first** (no arguments) and read every reference file its table directs you to!

## 2. `pikiosk` (Raspberry Pi Zero 2 W — `100.86.212.93`)

Config: `nix/hosts/pikiosk/` + `nix/modules/pikiosk/`. Runbook: `docs/runbooks/pikiosk-nixos.md`.

### Key Facts & Invariants
- Shows **Immich photos** (`pikiosk-frame`, Go) or a **YouTube stream** (`mpv`, hardware decoded), switched from Home Assistant (**Pi Kiosk** device over MQTT — set **YouTube link** first, then **Mode**).
- Display schedule: on `07:00`, off `22:00` (manual override holds until next 07:00/22:00).
- **Cannot build locally:** `make deploy-pikiosk` builds on `gpu-host` (ARM binfmt + `nixos-raspberrypi.cachix.org` + GitHub `nix-cache` release for patched `ffmpeg`/`mpv`) and pushes over Tailscale. Weekly auto-update runs from `gpu-host` (`pikiosk-update.timer`, Wed `05:45`, reboots for new kernel only while display is OFF).
- **Deliberate load-bearing settings (NEVER remove):**
  - `cma-128` (256 MB OOMs initrd unpack!)
  - `cgroup_enable=memory` (without it `MemoryMax` is ignored)
  - `nolpo` wifi firmware params (defaults wedge the wifi chip)
  - `pikiosk-netwatch` `FailureAction=reboot-force` (reboots on dead wifi bus)
  - `auto-optimise-store = false` (too slow on SD card)
  - `services.rsyslogd.defaultConfig = ""` (avoids duplicate writes to SD card)
- **Diagnostic commands (read-only):**
  ```bash
  ssh root@100.86.212.93 'systemctl status pikiosk-player pikiosk-netwatch pikiosk-mqtt --no-pager; tail -n 20 /var/lib/pikiosk-rsts.log'
  # Reset codes: 1000 = power-on / mystery reset, 1020 = clean reboot / watchdog
  # Note: wifi wedges stop Loki shipping — check local persistent journal & /var/lib/systemd/pstore on the Pi!
  ```
- **Offline test without touching the Pi:**
  ```bash
  nix build --no-link --print-build-logs .#pikiosk-frame
  nix build .#checks.x86_64-linux.pikiosk -L   # full VM test (fake Immich + real MQTT)
  ```
- **Prefer wired USB Ethernet** before large `make deploy-pikiosk` pushes (heavy wifi copies can reset the Pi).
- **Rollback:** `ssh root@100.86.212.93 'nixos-rebuild switch --rollback'` (or edit `os_prefix` in SD card FIRMWARE `config.txt`).

## 3. `games` (CubeCoders AMP VM 109 — `192.168.99.30` / `100.109.158.28`)

Config: `nix/hosts/games/` + `nix/modules/amp/`.

- Runs `ampinstmgr` + `ADS01` natively via `nix-ld`, game instances (e.g., `Minecraft01`) in Docker (`cubecoders/ampbase:*`), and declarative `nginx` + Cloudflare DNS-01 ACME TLS (`https://games.calzone.zone`, resolves to Tailscale `100.109.158.28`).
- Split disks: `scsi0` (50 GiB OS + Docker), `scsi1` (100 GiB `/home/amp`).
- Open game ports in `nix/hosts/games/default.nix`: TCP `2223`, `2224`, `25565`; UDP `25565`. Adding a new game server means opening its ports here, evaluating, deploying, and updating the friend guide.
- **Read-only diagnostics:**
  ```bash
  ssh -i ~/.ssh/truenas root@192.168.99.30 'systemctl status amp-ads01 nginx acme-games.calzone.zone --no-pager; docker ps; df -h / /home/amp'
  python3 scripts/ops/homelab-ops.py verify games
  ```

## 4. Home Assistant (`192.168.99.204`), Updates, Backups & NUT UPS

- **Always call `home-assistant_ha_get_skill_guide()` first** before making any HA recommendations, entity/automation edits, backups, or upgrades.
- **Updates, Backups & Restore (via HA MCP — Tier 2/3, confirm before applying!):**
  1. Check health & pending updates (read-only): `home-assistant_ha_get_system_health`, `home-assistant_ha_manage_updates` (list/check), and verify recent HA backups exist both in HA (`home-assistant_ha_manage_backup`) AND on `nas` (`/mnt/hdd-pool/backups/homeassistant`, 14-day ZFS snapshots + daily ChaMe S3 / weekly B2 offsite).
  2. Always create a fresh HA backup before applying HA Core or HAOS upgrades.
  3. After any HA upgrade/restart, verify BOTH dependent homelab infrastructure services recovered:
     - **NUT UPS server** (`rack-ups@192.168.99.204:3493`, user `observer`): all VLAN 99 NixOS VMs (`nas`, `docker-01`, `tailscale-home`, `adguard`, `games`) run NUT netclients (`nix/modules/common/ups.nix`).
     - **MQTT broker** on HA: serves Frigate detections and PiKiosk mode/display switching.
  4. Verify `canary` check `home-assistant/web interface` (`manifest.json`) stays green.

## 5. Friend Guides (`docs/site/` → `https://guide.calzone.zone`)

Runbook: `docs/README.md`.

- Only `docs/site/` is published to Cloudflare Workers Static Assets (`calzone-guides`); `docs/README.md`, `docs/guide-template.html`, `docs/worker.config.json` are NEVER published.
- **Adding a guide:**
  1. Copy `docs/guide-template.html` → `docs/site/<service>/index.html`.
  2. Add card to `docs/site/index.html`, nav link, and `docs/site/404.html` `ls`/`cd` entries.
  3. Preview locally: `python3 -m http.server 8080 --directory docs/site`.
  4. Never include internal secrets, private tokens, or sensitive credentials (site is public, `noindex` only!).
  5. Deploy (only when user asks, on machine with `cf` CLI): `make deploy-guides`.

## 6. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
# Host-specific verification (works without `make` on gpu-host):
python3 scripts/ops/homelab-ops.py verify pikiosk
python3 scripts/ops/homelab-ops.py verify games
```

## 7. Stop & Escalate Triggers

STOP and ask the user before:
- Flashing an SD card (`scripts/flash-pikiosk.sh`) — verify removable block device (`lsblk`) and required restore directory (`etc/ssh/ssh_host_ed25519_key`, `var/lib/tailscale/`).
- Modifying Home Assistant automations/entities without first consulting `ha_get_skill_guide()` and confirming recovery path.
- Running `make deploy-guides` (publishes publicly to `guide.calzone.zone`).
- Stopping/restarting active game servers when players may be online.
