---
name: docker-stack-lifecycle
description: Add, modify, debug, or retire Docker Compose stacks on docker-01 while obeying all repo conventions, 1Password secret injection, Traefik/AdGuard wiring, and mandatory canary/Blackbox monitoring coverage.
---

# Docker Stack Lifecycle (`docker-01`)

Use this skill for adding a new self-hosted service, modifying an existing `docker/<stack>/`, debugging container/deploy failures on `docker-01`, or retiring a stack.

## 1. Pre-Flight Ground Truth

Before touching any stack:

```bash
# Inspect an existing stack's exact containers, routes, secrets, and checks
python3 scripts/ops/homelab-ops.py inventory --service <stack-or-service>

# See all stacks deployed by deploy.sh in dependency order
bash docker/deploy.sh --list

# Adding a brand-new stack? Use `add-stack --apply` to wire ALL 6 files deterministically!
python3 scripts/ops/homelab-ops.py add-stack --name <stack> --subdomain <subd> --image <repo:tag> --port <port> --auth sso --health-path /api/health --apply

# Retiring an existing stack? Use `retire-stack <stack> --apply` to clean ALL repo references!
python3 scripts/ops/homelab-ops.py retire-stack <stack> --apply
```

## 2. Hard Footguns & Invariants

Every PR touching `docker/*` is gated by `.github/workflows/validate.yml` (`lint` + `validate`) and `homelab-ops.py preflight`:

1. **Secrets via `environment:` passthrough ONLY.** Put `VAR=op://docker/<item>/<field>` in `docker/<stack>/.env.tpl`, and list bare `- VAR` (or `VAR:` with empty value) under `environment:` in `docker-compose.yaml`. **NEVER use `env_file:` and NEVER put literal passwords/tokens in compose files.**
2. **Pin every image tag.** No `:latest`, no untagged images, no `:stable`/`:release`. Digest pins (`image:tag@sha256:...`) are fine.
3. **Multi-network Traefik rule:** Any container with `traefik.*` labels joining >1 network including `proxy` **MUST** include `traefik.docker.network=proxy`.
4. **Auth middleware:** Internal web UIs without strong native auth MUST include `traefik.http.routers.<name>.middlewares=pocket-id-auth@file`. Never remove `pocket-id-auth@file` from a service listed under `blackbox_sso` in `prometheus.yaml`!
5. **Monitoring coverage is CI-enforced:**
   - Every `Host(\`<fqdn>\`)` in any `docker/*/docker-compose.yaml` MUST have `- https://<fqdn>/` in `docker/monitoring/prometheus/prometheus.yaml` (`blackbox_sso` if behind `pocket-id-auth@file`, `blackbox_http` otherwise).
   - Every stack in `docker/deploy.sh` `STACKS=(...)` MUST have a check in `docker/canary/canary/checks.py` (or an explicit entry in `NO_CHECK` in `docker/canary/tests/test_canary.py`).
   - Every `docker/<stack>/docker-compose.yaml` MUST be listed in `docker/deploy.sh` `STACKS=(...)` (except `edge` and `github-runner`).
6. **Verify real health-endpoint response formats.** When writing a new `canary` check, check the upstream app's actual HTTP status/body (never guess JSON keys like `{"status": "ok"}`); if you can't verify it offline, check HTTP 200 only and explicitly flag the check as unverified in your handback!
7. **Persistent data lives in `/docker-data/<stack>/`** (swept nightly by Backrest). Shared media/photos use NFSv4.2 (`o: "addr=truenas.calzone.zone,rw,nolock,soft,nfsvers=4.2,nconnect=4,noatime"`).
8. **Bind-mount config directories, not single files** (single-file binds keep stale inodes across `git pull`).
9. **Containers that never get Traefik routes or host ports:** `docker/mcp-servers/` (unauthenticated LAN-dangerous APIs; `cf-tunnel` only). Never add `cliproxyapi` to the Cloudflare tunnel.
10. **Stacks NOT deployed by `deploy.sh`:** `docker/edge/` (`edge-01` pulls nightly 04:00) and `docker/github-runner/` (manual deploy on `docker-01`).
11. **Databases need backups:** If adding Postgres or MariaDB, add a dump step to `docker/backup/scripts/pre-backup.sh` AND a restore section to `docs/runbooks/restore.md`, and check `backup`'s external networks!
12. **Deploying manually on `docker-01` requires `bash -l`:** Root login shell sources `/run/secrets/rendered/op-connect.env`, exporting `OP_CONNECT_HOST` and `OP_CONNECT_TOKEN` for `op run` against 1Password Connect (`http://localhost:7070`). Without `bash -l`, every stack with `.env.tpl` fails!
    ```bash
    ssh -i ~/.ssh/truenas root@192.168.99.41 'bash -l -c "/root/homelab/docker/deploy.sh <stack>"'
    ```
    (Only run when the user explicitly asks to deploy.)

## 3. Procedure A — Adding a New Stack (Prefer `add-stack --apply`)

Run the deterministic CLI first (it creates `docker/<stack>/docker-compose.yaml` + `.env.tpl` if `--secrets` is passed, inserts `<stack>` into `docker/deploy.sh` before `backup`, adds the Blackbox probe to `docker/monitoring/prometheus/prometheus.yaml`, appends the `@check` in `docker/canary/canary/checks.py`, adds `<stack>` to `docker/Makefile`, updates `docker/README.md`, and updates `tests/verify_docker.sh` for public apps — ZERO need to read unrelated stacks as templates!):

```bash
python3 scripts/ops/homelab-ops.py add-stack \
  --name <stack> --subdomain <subd> --image <repo:tag> --port <port> \
  --auth sso --health-path /api/health --secrets "VAR1,VAR2" --apply
```

Then review the generated diff and check only what's custom:
1. **Create 1Password item (if needed, ONLY when user asks):** `op item create ... --vault docker`. Never print secret values.
2. **Custom volumes/env/sidecars:** Adjust `docker/<stack>/docker-compose.yaml` if the app needs extra mounts, non-default `/config`, or a database (if adding Postgres/MariaDB, wire `docker/backup/scripts/pre-backup.sh` and `renovate.json` grouping).
3. **Canary health endpoint:** `add-stack` checks HTTP 2xx on `--health-path` without guessing JSON keys; explicitly note in your handback if the live response body hasn't been verified yet.
4. **Run `python3 scripts/ops/homelab-ops.py preflight`** and hand back immediately once green! No manual AdGuard DNS needed — `adguard-sync` creates the CNAME automatically.

## 4. Procedure B — Editing an Existing Stack

Read `docker/<stack>/docker-compose.yaml` and any `readme.md` first. Key standalone stack quirks:
- **`mealie` (`docker/mealie/`):** SQLite DB at `/docker-data/mealie`, `ALLOW_SIGNUP=false`, native auth (`blackbox_http` `/api/app/about`, no Traefik SSO), container healthcheck disabled by design (CPU savings).
- **`syncthing` (`docker/syncthing/`):** Local `/docker-data/syncthing` (no NFS dependency, backed up by Backrest), `STNOUPGRADE=true`, behind `pocket-id-auth@file`, publishes sync ports `22000/tcp+udp`, legacy TrueNAS `20978/tcp`, `20979/udp`, and discovery `21027/udp`.
- **`monitoring`:** `deploy.sh` auto-reloads via `POST /-/reload`.
- **`frigate`:** `deploy.sh` hashes `config/frigate.yml` into `homelab.config-sha`.
- **`request-gateway` (`docker/mediaserver/request-gateway/default.conf`):** Needs manual `nginx -t && nginx -s reload` after merge!
- **Stacks with `Dockerfile`** (`paperless`, `backup`, `adguard-sync`, `ai-ops`, `canary`): `deploy.sh` auto-passes `--build`.
- **NFS volume edits:** `deploy.sh` `refresh_changed_nfs_volumes` recreates NFS-only volumes automatically after `up`.

### Adding a setting or secret to an existing stack

This is for stacks on `docker-01`, not `docker/edge` (see `docs/runbooks/edge-01.md`). You can't look into 1Password and don't need to. Write the reference and tell the user which field to fill.

1. Plain values go straight into `environment:` in `docker/<stack>/docker-compose.yaml`. A value the user typed out for you, such as a host name or port, is a plain value: only names the user says are in 1Password become references.
2. For each secret, add a line to `docker/<stack>/.env.tpl` (create the file if the stack has none) and pass the variable through by name:
   ```bash
   # docker/<stack>/.env.tpl
   APP_PASSWORD=op://docker/<stack>/APP_PASSWORD
   ```
   ```yaml
   # docker-compose.yaml, next to the plain values
   environment:
     APP_HOST: app.example.com
     APP_PASSWORD: ${APP_PASSWORD}
   ```
   `deploy.sh` notices the new `.env.tpl` by itself.
3. Run `preflight`, then tell the user: add these exact field names to the item `<stack>` in the `docker` vault **before** merging, because the deploy fails while a field is missing. Name any other step that is theirs, such as making an app password.

## 5. Procedure C — Retiring / Decommissioning a Stack (Prefer `retire-stack --apply`)

1. Run the deterministic CLI to remove `docker/<stack>/` AND clean `docker/deploy.sh`, `docker/monitoring/prometheus/prometheus.yaml`, `docker/canary/canary/checks.py`, `docker/Makefile`, `docker/README.md`, and `tests/verify_docker.sh` in one step:
   ```bash
   python3 scripts/ops/homelab-ops.py retire-stack <stack> --apply
   ```
2. Inspect any `Residual references` printed by `retire-stack` (e.g., `docker/canary/.env.tpl`, `docker/backup/scripts/pre-backup.sh`, `renovate.json`, `prometheus/tests/*.yml`) and remove stale entries if needed.
3. Run `python3 scripts/ops/homelab-ops.py preflight`, then hand back with the live stop + `/docker-data/archive/<stack>-YYYY-MM-DD/` archival commands (human executes after merge; `adguard-sync` removes the DNS rewrite 10 min after container destroy; keep 1Password item if an archived DB needs its key).

## 6. Procedure D — Debugging a Broken Stack (Tier 0 Read-Only — ZERO Writes!)

```bash
python3 scripts/ops/homelab-ops.py diagnose --service <exact-container-or-subdomain>
```

Common root causes:
- **504 Gateway Timeout:** Missing `traefik.docker.network=proxy`, container unhealthy, or wrong `loadbalancer.server.port`.
- **`op run` fails on deploy:** 1Password Connect unhealthy (`:7070/heartbeat`), missing `bash -l`, or wrong `op://docker/<item>/<field>`.
- **Bind mount became a directory:** Host file didn't exist before first `up` (e.g., `acme.json`, `config.yaml`).

## 7. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
python3 scripts/ops/homelab-ops.py pr-brief
```
After merge/deploy (when live verification is requested): `python3 scripts/ops/homelab-ops.py triage --overview` and `python3 scripts/ops/homelab-ops.py verify docker-01`.

## 8. Stop & Escalate Triggers (and Rollback)

- **Rollback:** `git revert <merge-sha>` via PR (auto-deploys on merge) — EXCEPT irreversible DB migrations (Immich, Postgres/MariaDB majors → `storage-nas-and-backups`).
- **STOP & ESCALATE if:** asked to perform live deploys/restarts on high-blast-radius stacks (`traefik`, `1password`, `immich`, `frigate`, `mcp-servers`, `cliproxyapi`), or if a required 1Password item/field does not exist yet.
