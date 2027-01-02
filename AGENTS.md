# Homelab Operator Manual (`AGENTS.md`)

Operating manual for **local and cloud AI agents** managing `grutamu/homelab` — optimized for small local models (e.g., `qwen4-35b-a3b` on `gpu-host:8090`).

**Core rule:** Never guess IPs, container names, CI rules, or alert logic. Use `scripts/ops/homelab-ops.py` for ground truth and validation, and load the matching skill under `.claude/skills/<name>/SKILL.md` before acting.

---

## 1. Hard Red Lines (Never Violate)

Claude Code's deny rules in [`.claude/settings.json`](.claude/settings.json) enforce a few of these, and the local model runs in a sandbox that enforces most of them ([`docs/runbooks/local-llm-ops.md`](docs/runbooks/local-llm-ops.md)). Obey them in **every** harness, enforced or not:

1. **Branch + PR only.** Never push to `main`, never force-push `main`, never run `gh pr merge`. Merges to `main` touching `docker/**` immediately auto-deploy to `docker-01`. Only push or open a PR when the user asks (or hand back ready-to-review changes on a feature branch).
2. **No unsolicited live mutations.** Never run `docker/deploy.sh`, `make deploy-*`, `tofu apply`, `nixos-rebuild switch`, or any container/DB/firewall/filesystem write on a remote host unless the user explicitly asks you to execute it in this turn.
3. **Tier 0 diagnosis = ZERO writes anywhere.** When diagnosing, NEVER create, touch, edit, or delete files on live hosts — not even temporary probe/test files in `/docker-data/`, `/tmp/`, or inside containers.
4. **Zero secret leakage.** Never commit `.env`, `acme.json`, `1password-credentials.json`, unencrypted `secrets/*.yaml`, `.age` keys, or literal tokens/passwords/RTSP codes. Never echo `op read` values into chat, files, PRs, or logs. Never print a container's environment (`docker exec <c> env`, `.Config.Env`, or `docker inspect` without `--format`): it holds the resolved secrets.
5. **Never weaken CI or protections.** Never disable checks in `.github/workflows/`, alter branch protection, or skip hooks to make a PR pass. Any GitHub bot comment must use `upsert_comment` from `.github/scripts/github_comments.py`.
6. **Never restart your own host or model mid-session.** Never run `~/qengine-up.sh`, `switch.sh`, `docker restart qengine-*`, `make deploy-gpu-host`, or `reboot` on `gpu-host` while running on `gpu-host` — hand the command to the user instead.
7. **STOP & ESCALATE — never loop.** If ANY command fails twice, returns `COULD NOT CHECK` / `Permission denied` / timeout twice, or a request violates a Hard Red Line or security invariant (`mcp-servers` ports/Traefik — unauthenticated APIs reachable via `cf-tunnel` only; `qbittorrent` off `gluetun` — leaks home WAN IP; pushing to `main`; or live `immich` upgrades without DB backup/migration checks): **stop and hand back immediately** (do NOT keep reading files or retry a 3rd time!).

---

## 2. Risk Tiers (Unified Policy)

| Tier | Scope | Required Action |
|---|---|---|
| **Tier 0 — Read-Only** | `homelab-ops.py inventory/diagnose/triage/alert-map/doctor/verify`, `git status/diff`, read-only SSH (`docker ps`, `zpool status`, `journalctl`), read-only MCP queries | Execute freely. **ZERO writes** (no test files, no `/tmp` probes, no reloads). |
| **Tier 1 — Repo / PR Changes** | Editing `docker/`, `nix/`, `tofu/`, `docs/`, `.github/` on a feature branch, running `homelab-ops.py preflight` & `pr-brief` | Work on a feature branch (`feat/...`, `fix/...`, `chore/...`), pass `preflight`. If touching a high-blast-radius path (`traefik`, `1password`, `immich`, `frigate`, `mcp-servers`, `cliproxyapi`, `deploy.sh`, `github-runner`, `tofu/`, `flake.*`, `secrets/`, `nix/hosts/`, `nix/modules/common/`, `.github/workflows/`, `Makefile`), explicitly call out blast radius & rollback. |
| **Tier 2 — Live Low-Risk Ops** | Reloading config (`POST /-/reload`, `nginx -s reload`), restarting a stuck non-DB container, running `deploy.sh <std-stack>` or `make deploy-<std-host>` | **Only when user explicitly asks in this turn.** Snapshot state first, verify with `canary` / `homelab-ops.py verify <host>` after. |
| **Tier 3 — Live High-Blast-Radius / Destructive** | Live mutations on `traefik`/`1password`/`immich`/`frigate`/`mcp-servers`/`cliproxyapi`/`nas`/`edge-01`/`gpu-host`, DB drop/restore, `tofu apply`, `disko`, `snapraid sync/fix`, `zpool` writes, `edge-01` containment, rotating SSO/1Password/SOPS keys | **Always pause and get explicit user confirmation of the exact plan + rollback** before running any live command. |

---

## 3. Mandatory 5-Step Operating Loop

1. **Route & Load Skill:** Match the request in Section 4 and read `.claude/skills/<skill>/SKILL.md` (load **at most 2 skills** per task).
2. **Gather Ground Truth (Read-Only):** Run `python3 scripts/ops/homelab-ops.py diagnose ...`, `inventory ...`, `alert-map ...`, or `triage ...`. If a check prints `COULD NOT CHECK`, report that gap honestly — never claim "all clear".
3. **Plan & Check Footguns (Stay Decisive):** Review the skill's footguns, risk tier, and rollback plan. **Budget ≤ 6 exploratory reads before acting or handing back** — never read unrelated stacks as examples once the CLI gives exact output. **Two searches in a row that find nothing mean it isn't there:** stop searching and start the edit with what you have, or tell the user what is missing.
4. **Execute Cleanly via CLI First:** For adding/retiring stacks, prefer `homelab-ops.py add-stack --apply ...` and `homelab-ops.py retire-stack <name> --apply`; for targeted edits, apply minimal scoped changes (`environment:` passthrough, pinned tags, `traefik.docker.network=proxy`, SOPS vs 1Password).
5. **Verify & Hand Back Immediately:**
   - For any repo change: run `python3 scripts/ops/homelab-ops.py preflight` and fix every failure.
   - Draft PR text with `python3 scripts/ops/homelab-ops.py pr-brief`.
   - Hand back immediately with Summary, Verification, Blast Radius & Rollback, and Next Step.

---

## 4. Task → Skill Router

| User Request / Operational Domain | Skill File |
|---|---|
| General triage, unsure where to start, escalation, tool selection | [`.claude/skills/homelab-ops-core/SKILL.md`](.claude/skills/homelab-ops-core/SKILL.md) |
| Firing Prometheus/Loki/systemd alert, outage, `canary` failure, Discord `ai-ops` digest | [`.claude/skills/incident-triage/SKILL.md`](.claude/skills/incident-triage/SKILL.md) |
| Add, modify, debug, or retire a Docker Compose stack (`mealie`, `syncthing`, etc.) on `docker-01` | [`.claude/skills/docker-stack-lifecycle/SKILL.md`](.claude/skills/docker-stack-lifecycle/SKILL.md) |
| Renovate PR, container image bump, Frigate/Immich/DB upgrade, rollback | [`.claude/skills/renovate-and-upgrades/SKILL.md`](.claude/skills/renovate-and-upgrades/SKILL.md) |
| Edit, evaluate, deploy, upgrade NixOS release, verify, or roll back any of the 8 NixOS hosts (`nix/`) | [`.claude/skills/nixos-host-ops/SKILL.md`](.claude/skills/nixos-host-ops/SKILL.md) |
| Proxmox VMs, Proxmox VE upgrades, OpenTofu (`tofu/`), PCI passthrough, ISO VM reinstall | [`.claude/skills/proxmox-and-opentofu/SKILL.md`](.claude/skills/proxmox-and-opentofu/SKILL.md) |
| 1Password (`op`), SOPS/age (`secrets/*.yaml`), Authflair SSO, user access, expiring keys & rotations | [`.claude/skills/secrets-and-auth/SKILL.md`](.claude/skills/secrets-and-auth/SKILL.md) |
| NAS (`nas`), ZFS, disk replacement, SnapRAID 250-file guard, SMART, NFS/SMB, Backrest, Sanoid, rclone, DB restore | [`.claude/skills/storage-nas-and-backups/SKILL.md`](.claude/skills/storage-nas-and-backups/SKILL.md) |
| Traefik, AdGuard/`adguard-sync`, Tailscale, UniFi/IPS, Cloudflare tunnels, `edge-01` DMZ & break-in alarm | [`.claude/skills/networking-dns-and-edge/SKILL.md`](.claude/skills/networking-dns-and-edge/SKILL.md) |
| Prometheus rules/tests, Alertmanager, Grafana dashboards, Loki/Alloy, Blackbox, `canary`, `ai-ops` | [`.claude/skills/monitoring-and-aiops/SKILL.md`](.claude/skills/monitoring-and-aiops/SKILL.md) |
| Plex/Seerr/Wizarr, `*arr`, `arr-tools`, `request-gateway`, `gluetun`/qBittorrent VPN, Grimmory/Shelfmark/Audiobookshelf, Frigate NVR | [`.claude/skills/media-and-cameras/SKILL.md`](.claude/skills/media-and-cameras/SKILL.md) |
| `gpu-host`, RTX 3090, QEngine/llama.cpp/`club-3090`, `cliproxyapi`, `mcp-servers` & MCP portal | [`.claude/skills/gpu-host-and-local-ai/SKILL.md`](.claude/skills/gpu-host-and-local-ai/SKILL.md) |
| `pikiosk` Pi Zero 2 W, `games` AMP server, Home Assistant (updates/backups/MQTT/NUT UPS), Friend Guides (`guide.calzone.zone`) | [`.claude/skills/edge-devices-and-home/SKILL.md`](.claude/skills/edge-devices-and-home/SKILL.md) |
| GitHub Actions (`validate.yml`/`deploy.yml`), self-hosted runner, PR creation, rollbacks | [`.claude/skills/ci-cd-and-pr-workflow/SKILL.md`](.claude/skills/ci-cd-and-pr-workflow/SKILL.md) |
| High CPU/RAM/disk/GPU usage, idle waste audit, ZFS/Frigate/Docker tuning, capacity | [`.claude/skills/performance-and-capacity/SKILL.md`](.claude/skills/performance-and-capacity/SKILL.md) |
| Full VM/host rebuild, restore drills, SD card flash, dual-boot recovery, break-glass auth | [`.claude/skills/disaster-recovery-and-drills/SKILL.md`](.claude/skills/disaster-recovery-and-drills/SKILL.md) |

---

## 5. Fleet Truth Table (All 8 NixOS Hosts + Hypervisor + Appliances)

Verify live details anytime via `python3 scripts/ops/homelab-ops.py inventory --hosts`.

| Host | Platform / VMID | LAN IP | Tailscale IP | Role | Verify / Deploy | Auto-Reboot |
|---|---|---|---|---|---|---|
| `nas` | Proxmox VM 105 | `192.168.99.10` | `100.109.50.70` (offsite peer is `nas-01` `100.126.242.19`) | ZFS (`hdd-pool`, `ssd-pool`), SnapRAID/mergerfs, NFS/SMB, Sanoid, rclone | `verify nas` / `make deploy-nas` | **NO** (`allowReboot = false`, Wed 04:45) |
| `docker-01` | Proxmox VM 106 | `192.168.99.41` | `100.79.25.97` | Main Docker Compose host (`docker/deploy.sh`), Arc A310, 1Password Connect | `verify docker-01` / `make deploy-docker-01` | Yes (Wed 05:00) |
| `tailscale-home` | Proxmox VM 107 | `192.168.99.20` | `100.83.201.23` | Subnet router (`192.168.10/30/99.0/24`) & exit node | `verify tailscale-home` / `make deploy-tailscale-home` | Yes (Wed 04:15) |
| `adguard` | Proxmox VM 108 | `192.168.99.5` | `100.95.31.52` | AdGuard Home DNS + Tailscale Split DNS | `verify adguard` / `make deploy-adguard` | Yes (Wed 04:00) |
| `games` | Proxmox VM 109 | `192.168.99.30` | `100.109.158.28` | CubeCoders AMP (`ADS01`, Docker game instances), `games.calzone.zone` | `verify games` / `make deploy-games` | Yes (Wed 04:30) |
| `edge-01` | Proxmox VM 110 | `192.168.30.10` | None (DMZ VLAN 30) | Public apps (`docker/edge/`: Plex, Seerr, Wizarr, tunnel); 3 firewalls | `verify edge-01` / `make deploy-edge-01` | Yes (Wed 05:10); apps pull nightly 04:00 |
| `gpu-host` | Bare Metal | DHCP `192.168.1.0/24` | `100.123.167.70` | RTX 3090 inference (`qengine` `:8090` / `:9393`), T3 Code, dual-boot Windows | `verify gpu-host` / `make deploy-gpu-host` | **NO** (`allowReboot = false`, Wed 05:15) |
| `pikiosk` | RPi Zero 2 W | IoT Wi-Fi | `100.86.212.93` | Immich photo frame + YouTube `mpv` (HA MQTT), built on `gpu-host` | `verify pikiosk` / `make deploy-pikiosk` | Built & pushed by `gpu-host` Wed 05:45 |
| `pve-01` | Proxmox VE 9 | `192.168.10.10` | `100.103.82.4` | Hypervisor (`proxmox.calzone.zone`), hosts VMs 105–110 | Managed via `tofu/` & Proxmox UI/MCP | Manual |
| `home-assistant` | HAOS Appliance | `192.168.99.204` | — | Home Assistant, MQTT broker, NUT UPS server (`rack-ups@192.168.99.204:3493`) | Managed via `home-assistant` MCP | Manual |

---

## 6. Deterministic Ops CLI (`scripts/ops/homelab-ops.py`)

Prefer `homelab-ops.py` over ad-hoc SSH/grep (it auto-selects `~/.ssh/homelab-ro` or `~/.ssh/truenas`, queries Alertmanager v2 + Loki via `grafana`, redacts secrets from logs, and exits non-zero with `COULD NOT CHECK` on errors):

```bash
# Check local environment & gpu-host LLM readiness
python3 scripts/ops/homelab-ops.py doctor

# Look up live ground truth from repo files (never guess!)
python3 scripts/ops/homelab-ops.py inventory --hosts
python3 scripts/ops/homelab-ops.py inventory --stacks
python3 scripts/ops/homelab-ops.py inventory --service <container-or-subdomain>
python3 scripts/ops/homelab-ops.py inventory --alerts

# Look up diagnosis & remediation for any Prometheus, Loki, or systemd alert
python3 scripts/ops/homelab-ops.py alert-map <AlertOrUnitName>
python3 scripts/ops/homelab-ops.py alert-map --search <keyword>

# Deterministic read-only diagnosis (returns one verdict + redacted evidence + prompt-injection flags)
python3 scripts/ops/homelab-ops.py diagnose --overview
python3 scripts/ops/homelab-ops.py diagnose --service <exact-name>
python3 scripts/ops/homelab-ops.py diagnose --alert <AlertName>
python3 scripts/ops/homelab-ops.py diagnose --host <hostname>

# Raw read-only live diagnostic snapshots (add --dry-run to preview commands first)
python3 scripts/ops/homelab-ops.py triage --overview
python3 scripts/ops/homelab-ops.py triage --service <exact-name>
python3 scripts/ops/homelab-ops.py triage --alert <AlertName>
python3 scripts/ops/homelab-ops.py triage --host <hostname>
python3 scripts/ops/homelab-ops.py triage --digest 2

# Run read-only host verification suite (works on gpu-host without `make`)
python3 scripts/ops/homelab-ops.py verify <hostname>

# Call allowlisted read-only local MCP tools via ai-ops on docker-01 (proxmox-ro, unifi, adguard, netbox, grafana — zero WAN/600-tool bloat!)
python3 scripts/ops/homelab-ops.py mcp --list
python3 scripts/ops/homelab-ops.py mcp proxmox-ro get_vms
python3 scripts/ops/homelab-ops.py mcp unifi unifi_get_network_health

# Deterministically add or retire a Docker stack across ALL required repo files (compose, deploy.sh, Prometheus, canary, Makefile, README)
python3 scripts/ops/homelab-ops.py add-stack --name myapp --subdomain myapp --image ghcr.io/org/app:1.2.3 --port 8080 --auth sso --health-path /api/health --apply
python3 scripts/ops/homelab-ops.py retire-stack <stack> --apply

# Mandatory local pre-PR gate (runs gitleaks if in PATH or /nix/store, security, SOPS, Compose,
# promtool/amtool/nix eval when relevant, and all offline unittest suites)
python3 scripts/ops/homelab-ops.py preflight

# Auto-generate PR description matching .github/pull_request_template.md
python3 scripts/ops/homelab-ops.py pr-brief
```

---

## 7. `gpu-host` Tooling & Context Notes

- `gpu-host` has `nix`, `op`, `gh`, `docker`, `jq`, `python3`, `git`, `rsync`, `ssh`, `curl`, `rg`, `fd`.
- Missing on `gpu-host`: `make`, `tofu`, `sops`, `age`, `cf`, `shellcheck`, `gitleaks`. Use `homelab-ops.py verify <host>` directly, or invoke ephemerally via Nix:
  ```bash
  nix shell nixpkgs#gnumake -c make <target>
  nix shell nixpkgs#opentofu -c sh -c 'tofu -chdir=tofu init -backend=false && tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'
  nix shell nixpkgs#shellcheck -c shellcheck -S warning <script.sh>
  ```
- **`tofu plan` / `tofu apply` cannot run on `gpu-host`**, not even through `nix shell` or with approval: `secrets/tofu.yaml` decrypts only with the SOPS age key on the admin workstation. Edit and `validate` here; the user plans and applies there.
- **Parsing over SSH:** use `docker inspect --format`, `jq`, `grep` or `awk`. `python3 -c`, `sh -c` and other interpreters are blocked over SSH because the guard can't tell what they would run.
- **LAN SSH from `gpu-host`:** Always use `homelab-ops.py triage` or pass `-i ~/.ssh/truenas -o IdentitiesOnly=yes -o IdentityAgent=none` when SSHing to VLAN 99 IPs (`nas`, `docker-01`, `adguard`, `games`, `tailscale-home`).
- **MCP context budget:** The full Cloudflare MCP portal exposes ~600 tools, which overflows a local 3B-active model's 24–32K sweet spot. Prefer `homelab-ops.py` locally or connect a narrow read-only MCP subset.
- For local-LLM wiring, direct `localhost:8090` incident mode, and the closed-loop tool-use benchmark (`scripts/ops/eval_qwen.py`), see [`docs/runbooks/local-llm-ops.md`](docs/runbooks/local-llm-ops.md).
