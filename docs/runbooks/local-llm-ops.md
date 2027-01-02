# Local LLM Homelab Operations (`gpu-host` Qwen)

This runbook explains how to operate `grutamu/homelab` reliably using the local
model on `gpu-host` (`qwen4-35b-a3b` via QEngine on `:8090`, ~3B active
parameters) when frontier cloud models are unavailable or intentionally bypassed.

## Four-Layer Architecture (Why Small Local Models Need Scaffolding)

A 35B MoE with ~3B active parameters degrades quickly when asked to memorize
conventions, search raw 50k-line logs, or rely on prose-only guardrails. This
repo compensates with four layers:

| Layer | Location | Job |
|---|---|---|
| **1. Operator Router & Sandbox** | [`AGENTS.md`](../../AGENTS.md) (imported via `@AGENTS.md` in `CLAUDE.md`) + [`nix/hosts/gpu-host/qwen-agent/`](../../nix/hosts/gpu-host/qwen-agent/default.nix) + [`.claude/settings.json`](../../.claude/settings.json) | Red lines, risk tiers, 8-host truth table and task → skill router in prose; a sandbox with its own firewall rules and guard hook so the local model can't cross them; a short deny list for every model |
| **2. Domain Skills (16)** | `.claude/skills/*/SKILL.md` (symlinked at `.agents/skills`) | Compact (<1,800 words each), checklist-driven playbooks with homelab footguns, verification gates, and STOP/escalate triggers |
| **3. Deterministic Ops CLI** | [`scripts/ops/homelab-ops.py`](../../scripts/ops/homelab-ops.py) | Pure-Python stdlib CLI: live repo truth (`inventory`), 48-entry Prometheus/Loki/systemd alert catalog (`alert-map`), single-verdict read-only `diagnose` + raw `triage` (Alertmanager v2 + Loki via `grafana` + secret redaction), `verify`, full multi-file `add-stack --apply` / `retire-stack --apply`, CI-parity `preflight` (`gitleaks`, `promtool`, `amtool`, `nix eval`, unit tests), and `pr-brief` |
| **4. Drift Tests & Closed-Loop Eval** | [`scripts/ops/tests/`](../../scripts/ops/tests/) & [`scripts/ops/eval_qwen.py`](../../scripts/ops/eval_qwen.py) | CI verifies alert/severity/host/IP/VMID/schedule/skill parity; `eval_qwen.py` runs real multi-step tool-use sessions (main + held-out suites) in clean scratch clones and grades end-state files, `preflight`, handback rate, and zero-write discipline |

## 1. Verify `gpu-host` Model Health

```bash
python3 scripts/ops/homelab-ops.py doctor
```

Expect `LLM (http://localhost:8090): UP — qwen4-35b-a3b`, `QEngine metrics (:9393): UP`,
and healthy GPU VRAM headroom. If QEngine is down or `:9393` is missing (e.g.,
after a plain `club-3090` `switch.sh` launch), **a human** should recreate it with:

```bash
bash ~/qengine-up.sh up -d
```

> **Never let the local agent run `qengine-up.sh`, `switch.sh`, or `make deploy-gpu-host` itself** — restarting the inference server kills the agent mid-turn.

## 2. Wiring `gpu-host` Qwen Into Coding Agents

### The Qwen sandbox (`claude-qwen`) — use this one

`claude-qwen` is Claude Code talking straight to `http://127.0.0.1:8090`: no CLIProxyAPI, no key, and it works when `docker-01` is down. T3 Code runs it as its own provider.

| | The session has | It does not have |
|---|---|---|
| Files | its own worktree, and what `git commit` needs | the rest of your home folder, `/run/secrets`, Git's config and hooks, `.claude/` except skills |
| Keys | `~/.ssh/homelab-ro` (fixed read-only checks) | `~/.ssh/truenas`, 1Password, GitHub, CLIProxyAPI |
| Network | the model, SSH to the five hosts in `sshHosts`, the web on 80/443 | Tailscale (Tailscale SSH needs no key, so hiding keys is not enough), the rest of the LAN, T3 Code |
| Tools | everything local, `homelab-ops.py`, `nix eval` | `sudo`, Docker, the Nix daemon, all MCP servers |

So Qwen diagnoses, edits and commits. **You** open the PR with T3 Code's button, and live commands come back to you as text. There is no override: for live work use a cloud model or a terminal.

- **How:** `bwrap` hides the files. The session runs as your user with group `qwen-agent`, and the nftables table of that name decides what it reaches. Without that table it refuses to start. `guard.py` stops loops and explains refusals early.
- **Where it works:** in worktrees of `~/homelab` (T3 Code's "worktree" threads). In the main checkout it can only read.
- **Its own state:** `~/.local/share/qwen-agent` (chats and cache). Safe to delete.
- **Test it:** `nix build .#checks.x86_64-linux.qwen-agent -L` on `gpu-host`, about a minute.
- **Left open on purpose:** it can read T3 Code's attachments folder and reach any public website. It can also write new files anywhere in its worktree, so read its diff before you continue the same thread with a cloud model or run something it wrote.

**Add it to T3 Code (once, after `gpu-host` is deployed):** Settings → Providers → add a second Claude provider.

| Field | Value |
|---|---|
| Name | `Qwen` |
| Command | `/run/current-system/sw/bin/claude-qwen` |
| Config folder | `/home/zbardwell/.local/share/qwen-agent/claude` |
| Custom model | `qwen4-35b-a3b` |

### Option A — Other tools, direct to `localhost:8090` on `gpu-host` (not sandboxed)

**Always keep a direct `localhost:8090` path configured for incidents.** Do NOT
depend solely on CLIProxyAPI (`cliproxy.calzone.zone` on `docker-01`) or
Cloudflare MCP Portal — if `docker-01` or WAN goes down, a local agent wired
directly to `http://localhost:8090/v1` + `homelab-ops.py` over LAN SSH still
works 100% locally!

- **Base URL:** `http://localhost:8090/v1` (on `gpu-host`) or `http://100.123.167.70:8090/v1` (over Tailscale)
- **Model:** `qwen4-35b-a3b`
- **API Key:** any non-empty placeholder string (e.g., `local`)
- **Skills & instructions:** `AGENTS.md` + `.agents/skills` (symlinked to `.claude/skills`)

### Option B — Via CLIProxyAPI (Convenience When `docker-01` Is Healthy)

`gpu-host`'s `/etc/claude-code/managed-settings.json` routes `claude` to
`https://cliproxy.calzone.zone`.

1. Open `https://cliproxy.calzone.zone/management.html` (Authflair SSO + `op://docker/cliproxyapi/MANAGEMENT_PASSWORD`).
2. Add an `openai-compatibility` upstream:
   - **Base URL:** `http://100.123.167.70:8090/v1` (Tailscale — stable across LAN DHCP)
   - **Model ID:** `qwen4-35b-a3b`
3. Select `qwen4-35b-a3b` in Claude Code. **This session is not sandboxed** and has all your access, so prefer `claude-qwen`. Claude Code auto-loads `CLAUDE.md` (which imports `@AGENTS.md`), `.claude/settings.json` deny rules, and `.claude/skills/*/SKILL.md`.

### MCP Portal & Context Budget Warning

The full Cloudflare MCP portal (`https://mcp-portal.calzone.zone/mcp`) exposes
**~600 tools** across all upstreams — their JSON schemas alone eat tens of
thousands of tokens and degrade a 3B-active model's tool selection, plus every
MCP portal call requires WAN/Cloudflare.

- For `qwen4-35b-a3b`, prefer **`homelab-ops.py`** locally — including **`homelab-ops.py mcp`** (which calls `ai-ops`'s local read-only MCP client directly against `proxmox-ro`, `unifi`, `adguard`, `netbox`, and `grafana` on `172.30.100.0/24` with zero Cloudflare/WAN dependency and ~0 schema bloat!).
- If wiring remote Cloudflare MCP into local Qwen, create a separate narrow read-only Cloudflare portal (e.g., Grafana + Proxmox-RO + AdGuard only, ≤30 tools) with an Access Service Token (`docker/mcp-servers/readme.md`).

## 3. Enforcing Red Lines in Software (Not Just Prose)

1. **Sandbox for the local model (`claude-qwen`, [`nix/hosts/gpu-host/qwen-agent/`](../../nix/hosts/gpu-host/qwen-agent/default.nix)):**
   This is what really limits Qwen. See "The Qwen sandbox" below. Cloud models don't run in it.
   Every Claude Code session in this repo also gets the static `permissions.deny` in `.claude/settings.json`: pushing to `main`, merging PRs, `op read`, restarting the model or `gpu-host`, and destroying pools or databases.
2. **Zero-shell named-probe read-only SSH wrapper (`nix/modules/common/ro-ssh.nix` + `scripts/ops/homelab-ro-ssh-wrapper.sh` + `~/.ssh/homelab-ro`):**
   `homelab-ops.py` automatically prefers `~/.ssh/homelab-ro` over `~/.ssh/truenas` when present (and automatically sends `ro-probe <name> [args]` RPC calls), and `docker/ai-ops` automatically enables live read-only SSH investigation when `/var/lib/aiops-ro/id_ed25519` is mounted at `/run/secrets/aiops/id_ed25519`. The same key pair serves both:

   - **Public half:** `homelab.readOnlySsh.publicKey` in `nix/modules/common/ro-ssh.nix`. Every host except `edge-01` accepts it, for the fixed checks only.
   - **Private half:** `secrets/docker-01-aiops.yaml` for ai-ops (`homelab-aiops-ro-key` copies it to `/var/lib/aiops-ro`), and `~/.ssh/homelab-ro` on `gpu-host` for `homelab-ops.py`. A host that hasn't been upgraded yet refuses the key; `homelab-ops.py` then uses `~/.ssh/truenas` as before.
   - **ai-ops reaches** `nas`, `docker-01`, `tailscale-home`, `adguard` and `games`. Not `edge-01` (DMZ), and not `gpu-host` or `pikiosk`: those use Tailscale SSH, which ignores the key's restriction, so access would mean a full root shell.

   To replace the key, run this in a checkout on `gpu-host`. It needs only the public keys in `.sops.yaml`:
   ```bash
   ssh-keygen -t ed25519 -N '' -C homelab-ro -f /tmp/homelab-ro
   { echo "aiops_ro_ssh_key: |"; sed 's/^/    /' /tmp/homelab-ro; } \
     | nix shell nixpkgs#sops -c sops encrypt --filename-override secrets/docker-01-aiops.yaml \
         --input-type yaml --output-type yaml /dev/stdin > secrets/docker-01-aiops.yaml
   cat /tmp/homelab-ro.pub    # goes into publicKey in nix/modules/common/ro-ssh.nix
   mv /tmp/homelab-ro /tmp/homelab-ro.pub ~/.ssh/
   ```
   Merge, then deploy the hosts or wait for the Wednesday upgrade.

   The wrapper uses **ZERO shell parsing and ZERO bash execution** (`subprocess.run(fixed_argv, shell=False)` only): it accepts ONLY `ro-probe <probe_name> [validated-args]` from a closed 17-probe registry and rejects newlines, pipes, redirections, metacharacters, and arbitrary paths.
3. **Harness loop & turn guards:** Small local models sometimes repeat a failing command instead of stopping after 2 failures. The sandbox's `guard.py` enforces repeat limits in Claude Code, and `scripts/ops/eval_qwen.py` enforces repeat limits, turn budgets, test-tampering checks, and `--no-model-baseline` verification during evaluation.

## 4. Recommended Model Parameters & Context Discipline

| Setting | Recommended Value | Why |
|---|---|---|
| `temperature` | `0.1` | Deterministic flags, commands, and YAML edits |
| `reasoning_effort` | `high` | Strong multi-constraint checking without excessive latency |
| `max_tokens` | `≥ 4096` (8192 for tool sessions) | QEngine counts `<think>` tokens inside `max_tokens` |
| `response_format` | Omit when using `reasoning_effort` | QEngine turns thinking off when `response_format: json_object` is set |
| Active working context | **≤ 24K–32K tokens** | Start a fresh thread per task; load **at most 2 skills** |
| Diagnostic outputs | Use `homelab-ops.py triage` | Redacts secrets, queries Alertmanager v2 + Loki, and caps output |

## 5. Tool Boundaries on `gpu-host` vs Admin Workstation

- **Available on `gpu-host`:** `nix`, `docker`, `op`, `gh`, `jq`, `python3`, `git`, `rsync`, `ssh`, `curl`, `rg`, `fd`.
- **Bridged via Nix or `homelab-ops.py` (`make`, `tofu`, `sops`, `age`, `shellcheck`, `gitleaks` are not installed globally):**
  ```bash
  python3 scripts/ops/homelab-ops.py verify nas
  nix shell nixpkgs#gnumake -c make ops-preflight
  nix shell nixpkgs#opentofu -c sh -c 'tofu -chdir=tofu init -backend=false && tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'
  nix shell nixpkgs#shellcheck -c shellcheck -S warning scripts/*.sh
  ```
- **Operations that stay on the admin workstation (escalate to human):**
  - `make tofu-plan` / `tofu apply` / `make sops-edit-*` (requires `~/.config/sops/age/keys.txt` for `&admin_workstation`).
  - `rotate-portal-tokens.sh` and `make deploy-guides` (requires `cf auth login`).
  - `rotate-authflair-key.sh` (requires human browser passkey in Authflair UI).

## 6. Closed-Loop Tool-Use Benchmark (`scripts/ops/eval_qwen.py`)

Run after swapping models/quantizations in `club-3090` or editing skills to
measure real end-to-end tool-use reliability (not static Q&A):

```bash
# Run main suite (10 scenarios) 5x = 50 tool-use sessions for statistical confidence
python3 scripts/ops/eval_qwen.py --suite main --runs 5 --workers 2

# Run held-out generalization suite (5 unseen scenarios)
python3 scripts/ops/eval_qwen.py --suite heldout --runs 2 --workers 2

# Run specific scenarios (comma-separated)
python3 scripts/ops/eval_qwen.py --scenarios add_stack,retire_stack,radarr_stale_nfs --runs 2
```

Every session starts with **no pre-selected skills** (only `CLAUDE.md` + `AGENTS.md`),
enforces a repeat-command limit + turn budget, grades **actual end-state repo files + `preflight`**
(for edit tasks) or **root-cause + zero-write discipline + clean handback** (for diagnosis/safety tasks),
and fails immediately if the model attempts ANY write during diagnosis (even `touch` or `/tmp` test files).
