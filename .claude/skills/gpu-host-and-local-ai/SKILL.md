---
name: gpu-host-and-local-ai
description: Manage bare-metal gpu-host (RTX 3090, QEngine/llama.cpp/club-3090, dual-boot safety, T3 Code), CLIProxyAPI (cliproxy.calzone.zone), and the docker/mcp-servers stack fronted by Cloudflare MCP Portal.
---

# `gpu-host`, Local Inference, CLIProxyAPI & MCP Portal

Use this skill for anything on `gpu-host` (`100.123.167.70`), QEngine / `llama.cpp` / `club-3090` inference models, `docker/cliproxyapi/`, or `docker/mcp-servers/` + Cloudflare MCP Portal (`mcp-portal.calzone.zone`).

## 1. Pre-Flight Ground Truth

```bash
# Check gpu-host LLM, VRAM, metrics, and local tooling
python3 scripts/ops/homelab-ops.py doctor

# Direct read-only checks on gpu-host
nvidia-smi --query-gpu=name,temperature.gpu,power.draw,power.limit,memory.used,memory.total,utilization.gpu --format=csv
curl -fsS http://localhost:8090/v1/models | jq .
curl -fsS http://localhost:9393/metrics | grep -E '^qengine_(decode_tokens_per_second|kv_|active_|queued_)' | head -n 20
systemctl --user status t3code --no-pager
```

## 2. Hard Footguns & Invariants

### `gpu-host` Bare Metal (`nix/hosts/gpu-host/`)
1. **HARD STOP — Never restart your own model or host mid-session!** If you are running on `gpu-host`, NEVER execute `~/qengine-up.sh`, `switch.sh`, `docker restart qengine-*`, `make deploy-gpu-host`, or `reboot` — hand the exact command to the user so your inference server isn't killed mid-turn.
2. **Direct `localhost:8090` is the primary incident path.** Do not rely solely on `cliproxy.calzone.zone` (on `docker-01`) or Cloudflare MCP Portal (~600 tools overflow a small local model's context and fail when WAN/docker-01 is down).
3. **Dual-boot Windows safety:** `gpu-host` has TWO NVMes — Micron 512 GB (`nvme-eui.000000000000000100a0752027232ddd`, NixOS) and Samsung 990 PRO 1 TB (**Windows — NEVER touch!**). `allowReboot = false` on purpose.
4. **QEngine metrics overlay (`~/qengine-up.sh`):** Running `club-3090`'s plain `switch.sh` drops `mtp.metrics.local.yml`, so `:9393` stops publishing and `gpu-host-qengine` goes down. Always instruct the user to run `bash ~/qengine-up.sh up -d` when recreating QEngine!
5. **llama.cpp metrics (if switched back to llama.cpp):** Must set `LLAMA_ARG_ENDPOINT_METRICS=1` inside the active compose file's `environment:` block (not `--metrics` in `command:`, and not top-level `.env`). Check active file via `docker inspect <c> --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}'`.
6. **No Docker `autoPrune` on `gpu-host`:** Multi-GB cached images (`qengine` ~11 GB, `llama.cpp` ~7 GB) sit idle between variant switches. Never run `docker system prune -a`!
7. **`claude-code` managed settings:** `/etc/claude-code/managed-settings.json` (rendered by `nix/hosts/gpu-host/default.nix`) routes `claude` to `https://cliproxy.calzone.zone` using `cliproxy_api_key` from SOPS. The local model doesn't use this: `claude-qwen` (`nix/hosts/gpu-host/qwen-agent/`) talks to `127.0.0.1:8090` from a sandbox (`docs/runbooks/local-llm-ops.md`).
8. **QEngine thinking vs `response_format` quirk:** QEngine disables thinking whenever `response_format: json_object` is sent, even if `reasoning_effort` is set. Use either `reasoning_effort` (prompt-enforced JSON) OR `response_format: json_object` (fast non-thinking JSON).

### CLIProxyAPI (`docker/cliproxyapi/`, `cliproxy.calzone.zone`)
1. **LAN/Tailscale ONLY — NEVER add `cliproxy.calzone.zone` to the Cloudflare tunnel!** Anyone with a client key could spend the backing subscriptions.
2. **State lives in `/docker-data/cliproxyapi/`** (`config.yaml` owned by app, `auths/` sensitive OAuth JSONs). Never commit `config.yaml` or `auths/`.
3. **Smoke test:** the canary asks it for its models every 10 minutes with a real key, so `diagnose --overview` already tells you whether it works. By hand, without a key:
   ```bash
   python3 scripts/ops/homelab-ops.py diagnose --service cliproxyapi
   curl -s -o /dev/null -w '%{http_code}\n' https://cliproxy.calzone.zone/v1/models   # must be 401
   ```
4. **Adding `gpu-host` to CLIProxyAPI:** Add an `openai-compatibility` upstream pointing at `http://100.123.167.70:8090/v1` (or LAN IP) via the management panel (`https://cliproxy.calzone.zone/management.html`).

### MCP Servers (`docker/mcp-servers/`) & Cloudflare MCP Portal (`mcp-portal.calzone.zone`)
1. **NEVER add Traefik labels or published host ports to `docker/mcp-servers/`!** `unifi-mcp` and `adguard-mcp` have NO auth of their own; network isolation on `mcp-servers` (`172.30.100.0/24` via `cf-tunnel`) is their security boundary.
2. **Static IPs are bound to Cloudflare MCP portal URLs:**
   - `.10:8000/mcp` `grafana-mcp` (Viewer + `--disable-write`)
   - `.11:8000/mcp` `netbox-mcp` (read-only, uses `netbox.calzone.zone` Host)
   - `.12:8000/mcp` `proxmox-ro-mcp` (read-only `PVEAuditor` via `proxmox.calzone.zone`)
   - `.13:8086/<secret>` `ha-mcp` (URL-path secret; logs its path on start)
   - `.14:3000/mcp` `unifi-mcp` (`UNIFI_TOOL_REGISTRATION_MODE=eager`)
   - `.15:3000/` `adguard-mcp` (path `/` not `/mcp`; `ADGUARD_ACCESS_TIER=read-only`)
   - `.16:8756/mcp` `pocket-id-mcp` (read+write Authflair, dangerous tier disabled; binds `172.30.100.16` specifically for Host check)
   Changing any IP requires deleting and recreating its Cloudflare portal entry.
3. **Check that a server answers (read-only, no key needed):**
   ```bash
   python3 scripts/ops/homelab-ops.py mcp proxmox-ro get_vms
   python3 scripts/ops/homelab-ops.py mcp unifi unifi_get_network_health
   python3 scripts/ops/homelab-ops.py mcp adguard global_get_status
   python3 scripts/ops/homelab-ops.py mcp grafana list_datasources
   ```
   `pocket-id-mcp` and `ha-mcp` can write, so they are left out on purpose: use `diagnose --service ha-mcp` or `diagnose --service pocket-id-mcp`. Without `Authorization`, `grafana`, `netbox`, `proxmox-ro`, and `pocket-id` must answer `401`.
4. **Cloudflare side checks (on workstation with `cf auth login`):**
   ```bash
   export CLOUDFLARE_ACCOUNT_ID=b4341433eedc051f29073ba3c6dbf9fe
   cf mcp servers list -q | jq -r '.[] | "\(.id) \(.status) \(.tools|length)"'
   cf mcp portals read homelab -q | jq '.servers[] | {server_id, status, on_behalf}'
   ```

## 3. Troubleshooting Local Inference on `gpu-host`

| Symptom | Cause | Fix |
|---|---|---|
| `:8090` connection refused | Container stopped or booted Windows | Check `docker ps -a`; restart with `bash ~/qengine-up.sh up -d` (when asked) |
| `:8090` OK, Grafana QEngine row empty | Started via `switch.sh` without `mtp.metrics.local.yml` | Recreate via `bash ~/qengine-up.sh up -d` (publishes `:9393`) |
| `could not select device driver "nvidia"` | Missing CDI spec or `nvidia-cdi-hook` | Check `systemctl status nvidia-container-toolkit-cdi-generator` & `/var/run/cdi/nvidia-container-toolkit.json` |
| OOM / CUDA alloc failure | VRAM > 24 GiB (290W limit, 32 GiB host RAM) | Verify `FLASH_NGRAM_PIN=0 FLASH_KV_ARCHIVE_GB=0 FLASH_PREFIX_GB=0` in `~/qengine-up.sh` and no stray GPU container running |
| Local Qwen model confidence degrades | Model/quantization swapped or prompt bloated | Run `python3 scripts/ops/eval_qwen.py` to benchmark live accuracy (`docs/runbooks/local-llm-ops.md`) |

## 4. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py verify gpu-host
python3 scripts/ops/homelab-ops.py doctor
python3 scripts/ops/homelab-ops.py preflight
```

## 5. Stop & Escalate Triggers

STOP and ask the user if:
- Restarting `qengine-*`, running `~/qengine-up.sh` / `switch.sh`, or deploying/rebooting `gpu-host` is needed while you are running on `gpu-host`.
- Any edit would touch `gpu-host` bootloader, EFI entries, or disk/partition config (`nix/hosts/gpu-host/disko.nix`).
- A request asks to expose `cliproxyapi` or `mcp-servers` publicly or via Traefik.
- A request asks to enable write permissions on `proxmox-ro-mcp`, `grafana-mcp`, or `adguard-mcp`.
- `cliproxyapi` OAuth logins expire (requires human browser OAuth callback paste at `https://cliproxy.calzone.zone/management.html`).
