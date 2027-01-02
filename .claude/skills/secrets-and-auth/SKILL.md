---
name: secrets-and-auth
description: Manage 1Password docker vault (Connect and gpu-host service account), SOPS/age host secrets, Authflair SSO (auth.calzone.zone), and scripted rotations for MCP portal tokens, Authflair API keys, Grafana tokens, and Frigate stream codes.
---

# Secrets, Identity & Auth Operations

Use this skill for adding/rotating secrets, editing SOPS files, managing Authflair SSO (`auth.calzone.zone`), handling `AuthflairKey*` alerts, or troubleshooting 1Password Connect / `op` errors.

## 1. Pre-Flight Ground Truth — Which Secret Store Owns What?

Never put a secret in the wrong store:

| Secret Layer | Where It Lives | How It's Consumed | Where It Can Be Edited |
|---|---|---|---|
| **Docker app secrets** | 1Password `docker` vault; references in `docker/*/.env.tpl` (`op://docker/<item>/<field>`) | `op run --env-file=.env.tpl -- docker compose up -d` via `environment:` passthrough (`1Password Connect` on `docker-01:7070`, read-only) | Admin workstation `op` OR `gpu-host` `op` service account (`read+write` on `docker` vault ONLY; edit ONLY when user asks) |
| **NixOS host & OpenTofu secrets** | Age-encrypted `secrets/<host>.yaml` and `secrets/tofu.yaml` (`.sops.yaml`) | Decrypted at boot by `sops-nix` using `/etc/ssh/ssh_host_ed25519_key`; `tofu` uses `sops exec-env secrets/tofu.yaml` | Machine holding `~/.config/sops/age/keys.txt` (`&admin_workstation`) via `make sops-edit-<host>` (encrypting new files needs only `.sops.yaml` public keys!) |
| **SSO / OIDC (`auth.calzone.zone`)** | **Authflair** (Cloudflare Worker, separate repo `grutamu/authflair`; replaced Pocket ID 2026-12-30) | Traefik `pocket-id-auth@file` middleware + Cloudflare Access OIDC (`mcp-admins` group) | Managed via `pocket-id_*` MCP tools (read+write, no destructive ops) or Authflair Web UI (passkey required for API keys) |
| **Cloudflare MCP portal tokens** | Both 1Password (`docker/mcp-servers`) AND Cloudflare MCP portal config | Portal presents bearer token / secret path to `172.30.100.x` containers | Workstation with `op` + `cf auth login` + root SSH to `docker-01` via `rotate-portal-tokens.sh` |

## 2. Hard Footguns & Invariants

1. **NEVER read and print/echo secret values into chat, files, commits, PRs, or logs.** When testing `op`, check exit status or field existence, never `op read ...` to stdout!
2. **NEVER commit forbidden files:** `.env`, `.env.local`, `acme.json`, `1password-credentials.json`, unencrypted `secrets/*.yaml`, `*.age`, `keys.txt`, `*.tfvars`, `*.tfstate`, `docker/frigate/config/config.yml`, `docker/mediaserver/recyclarr/recyclarr.yml`.
3. **NEVER modify 1Password items on `gpu-host` unless the user explicitly asks.** (`zbardwell` on `gpu-host` has read+write access to the `docker` vault; always pass `--vault docker` to `op item` commands.)
4. **Authflair API keys (`POCKET_ID_API_KEY`) require a human passkey in the browser** to mint and revoke — by design so a leaked key cannot extend itself. Never try to bypass this.
5. **Keep the `pocket-id` 1Password item** as long as `/docker-data/archive/pocket-id-2026-12-30/` exists (needs `ENCRYPTION_KEY`).
6. **SOPS key rotation rule:** After a VM/host reinstall generates a new `/etc/ssh/ssh_host_ed25519_key`, update its `age1...` key in `.sops.yaml` (`ssh-to-age -i /mnt/etc/ssh/ssh_host_ed25519_key.pub`) and run `sops updatekeys secrets/<host>.yaml`.

## 3. Procedure A — Adding a Secret for a Docker Stack

1. Check existing `.env.tpl` pattern in `docker/<stack>/.env.tpl`:
   ```env
   MY_SECRET=op://docker/<item>/<field>
   ```
2. Pass it through in `docker/<stack>/docker-compose.yaml` under `environment:` (bare key `- MY_SECRET` or `MY_SECRET:`). Never use `env_file:`.
3. If the user explicitly asked you to create/update the item in 1Password on `gpu-host`:
   - Generate random secret inside a subshell and write directly without printing:
     ```bash
     VAL=$(openssl rand -hex 32)
     op item edit "<item>" --vault docker "FIELD[password]=$VAL" >/dev/null
     unset VAL
     ```
4. Verify `python3 scripts/ops/homelab-ops.py preflight` passes.

## 4. Procedure B — Rotating Credentials (Use the Existing Scripts!)

### 1. Authflair API Key (`AuthflairKeyExpiringSoon` / `AuthflairKeyRefused`)
- Check status (read-only):
  ```bash
  cd docker/mcp-servers/scripts && ./rotate-authflair-key.sh --status
  ```
- Rotate (requires human browser + passkey + workstation `op` + `jq` + SSH to `docker-01`):
  ```bash
  cd docker/mcp-servers/scripts && ./rotate-authflair-key.sh
  # Resume partial run: ./rotate-authflair-key.sh --finish
  ```
- If `AuthflairKeyCheckStale` fired on `docker-01`:
  `ssh -i ~/.ssh/truenas root@192.168.99.41 'journalctl -u homelab-authflair-key-metrics -n 50 --no-pager'`

### 2. MCP Portal → Server Tokens (`grafana`, `netbox`, `proxmox-ro`, `pocket-id`, `home-assistant`)
- Must run from workstation with `op` + `cf auth login` + `jq` + SSH to `docker-01` (cannot run on `docker-01` or CI):
  ```bash
  cd docker/mcp-servers/scripts
  ./rotate-portal-tokens.sh <server-id>    # or --all / --finish <server-id>
  ```
- Note: `home-assistant` embeds its secret in the URL, so the script deletes & recreates the portal entry (and refuses if tool overrides exist).

### 3. Grafana Viewer Service Account Token (`grafana-mcp`)
- Run `docker/mcp-servers/scripts/grafana-service-account.sh`, then redeploy `mcp-servers`.

### 4. Frigate Camera Stream Code Leak/Replacement
1. User toggles RTSPS stream off/on in UniFi Protect UI to mint a new code.
2. Update `FRIGATE_STREAM_<CAM>` in 1Password `docker/frigate` (part after last `/`, no `?enableSrtp`).
3. Redeploy `frigate` (`ssh -i ~/.ssh/truenas root@192.168.99.41 'bash -l -c "/root/homelab/docker/deploy.sh frigate"'` when requested).

### 5. `gpu-host` 1Password Service Account Token
- Follow `docs/runbooks/gpu-host-1password.md`: create new service account (`--vault docker:read_items,write_items`), encrypt with `sops encrypt --filename-override secrets/gpu-host-1password.yaml`, merge & `make deploy-gpu-host`, verify `op whoami`, then delete old service account on 1password.com.

## 5. Procedure C — Managing Authflair SSO via `pocket-id` MCP

Read-only first:
- `pocket-id_list_users`, `pocket-id_list_groups`, `pocket-id_list_oidc_clients`, `pocket-id_list_all_audit_logs`, `pocket-id_get_admin_warnings`.
- Note: Granting someone Cloudflare MCP Portal access requires BOTH:
  1. Membership in Authflair group `mcp-admins`, AND
  2. Matching Cloudflare Access policy `Homelab owner`.
- Dangerous operations (deleting users/passkeys, minting login tokens, revoking API keys) are intentionally disabled in `pocket-id-mcp` and must be done in the Authflair UI.

## 6. Procedure D — User Onboarding & Offboarding (Cross-App Checklist)

### Adding a User / Friend
- **External media friend (Plex + Seerr only):**
  1. Generate invite link in **Wizarr** (`https://invite.calzone.zone`) — Wizarr onboards them into Plex and Seerr automatically without needing internal Authflair SSO or Tailscale.
  2. Share [`https://guide.calzone.zone`](https://guide.calzone.zone) if inviting to game servers (`games.calzone.zone` requires Tailscale share + AMP account).
- **Household / internal SSO user:**
  1. Create user in **Authflair** (`pocket-id_create_user` or UI) and assign only required OIDC groups (`pocket-id_set_user_groups`).
  2. **MCP Portal admin access** requires BOTH Authflair group `mcp-admins` AND email match in Cloudflare Access policy `Homelab owner`.
  3. Create app-specific accounts where native auth is used (`immich`, `paperless`, `audiobookshelf`, `mealie`).

### Removing / Offboarding a User (Immediate Revocation)
1. **Authflair:** Revoke all active sessions (`pocket-id_revoke_all_user_sessions`), remove from `mcp-admins` & all OIDC groups, and disable user (user deletion is intentionally disabled in `pocket-id-mcp` — user deletes in Authflair UI).
2. **Cloudflare Access:** Remove email from `Homelab owner` if present.
3. **Media / Apps:** Remove from Plex Friends/Home, Wizarr, Seerr, Immich, and Tailscale shares if applicable.

## 7. Procedure E — Other Expiring Credentials & Routine Rotations

- **GitHub Self-Hosted Runner PAT (`docker/github-runner/`):** `ACCESS_TOKEN` in 1Password `docker/github-runner` (needs `repo` scope on `grutamu/homelab`). When expiring/expired: mint new PAT on GitHub, update 1Password item, and rebuild manually on `docker-01`:
  `ssh -i ~/.ssh/truenas root@192.168.99.41 'bash -l -c "cd /root/homelab/docker/github-runner && op run --env-file=.env.tpl -- docker compose up -d --build"'`
- **Tailscale Node Keys:** Always keep **Disable key expiry** enabled on all server nodes (`nas`, `docker-01`, `tailscale-home`, `adguard`, `games`, `gpu-host`, `pikiosk`, `pve-01`) in the Tailscale admin console. If a host loses Tailscale due to key expiry, user re-authenticates (`tailscale up`) and re-disables key expiry.
- **Discord Webhooks:** Stored per-host in `secrets/<host>.yaml` (`discord_webhook_url`, edited via `make sops-edit-<host>` on workstation; `edge-01` MUST keep its own isolated webhook!) and in 1Password `docker/monitoring` (`DISCORD_WEBHOOK_URL` for `alertmanager-discord` & `ai-ops`).

## 8. Procedure F — Editing SOPS Secrets (`secrets/*.yaml`)

- Requires admin workstation age key (`~/.config/sops/age/keys.txt`):
  `make sops-edit-<host>` (or `make sops-edit-tofu`).
- If encrypting a brand-new secret from `gpu-host` without decrypting existing data, `sops encrypt --filename-override secrets/<file>.yaml` works using only public keys in `.sops.yaml` (via `nix shell nixpkgs#sops`).
- Always verify every value starts with `ENC[` before committing (`homelab-ops.py preflight` enforces this!).

## 9. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
# Check 1Password Connect health on docker-01 (read-only):
ssh -i ~/.ssh/truenas root@192.168.99.41 'curl -fsS http://localhost:7070/heartbeat && echo OK'
# Check gpu-host op service account (read-only):
op whoami
```

## 10. Stop & Escalate Triggers

STOP immediately if:
- Any plaintext secret, token, private key, or unencrypted YAML appears in `git status`/`git diff` or terminal logs (rotate the exposed secret immediately!).
- A rotation requires browser passkey interaction (Authflair UI, 1password.com) or `cf auth login` not present on this host.
- `~/.config/sops/age/keys.txt` is required to edit an existing `secrets/*.yaml` and is not on this machine.
- An OIDC change could lock out `auth.calzone.zone` (verify Cloudflare Access one-time PIN fallback remains enabled!).
