# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is the unified homelab monorepo managing Proxmox VMs (`tofu/`), NixOS hosts (`nix/`), encrypted host secrets (`secrets/`), verification suites (`tests/`), and Docker Compose services (`docker/`). All Docker services are organized into stacks under `docker/`, each with its own directory and `docker-compose.yaml`.

## Docker Host

- Hostname: `docker-01` (NixOS VM 106 managed under `tofu/docker-01.tf` and `nix/hosts/docker-01/`; Tailscale IP: `100.79.25.97`)
- SSH: `ssh root@docker-01`
- Repo location on host: `/root/homelab/` (stacks under `/root/homelab/docker/`)

## Secret Management

- **Host & IaC secrets (`secrets/*.yaml`)**: Encrypted with `sops` + `age` (`.sops.yaml`). Never commit decrypted values, `.age` keys, or `keys.txt`.
- **Docker app secrets (`docker/*/.env.tpl`)**: Stored in 1Password and injected at deploy time via the [1Password CLI](https://developer.1password.com/docs/cli) and a local [1Password Connect](https://developer.1password.com/docs/connect) server running on `docker-01` at `http://localhost:7070`.

Templates use `op://vault/item/field` syntax. The `docker` vault in 1Password holds all homelab container credentials.

**Connect server credentials** are rendered by `sops-nix` (via `nix/hosts/docker-01/`) to `/run/secrets/rendered/op-connect.env` (`OP_CONNECT_HOST`, `OP_CONNECT_TOKEN`) and sourced automatically in root login shells. No interactive sign-in is required.

**gpu-host** has its own access: `op` there uses a service account that can read *and write* the `docker` vault, for any process running as `zbardwell` (`docs/runbooks/gpu-host-1password.md`). Only change items when the user asks.

### Secret injection

All stacks with secrets use `op run --env-file=.env.tpl -- docker compose up -d` with `environment:` passthrough so secrets stay in memory and never touch disk (see `docker/backup/docker-compose.yaml`). Apps whose config files need credentials (Frigate via `"{FRIGATE_*}"`, Recyclarr via `!env_var`) resolve those env vars natively at runtime.

## Deploying / Managing Services

Use `docker/deploy.sh` — it handles `git pull`, secret injection, and `docker compose up` automatically:

```bash
# Deploy a single stack
ssh root@docker-01 'bash -l -c "/root/homelab/docker/deploy.sh [stack]"'

# Deploy all stacks
ssh root@docker-01 'bash -l -c "/root/homelab/docker/deploy.sh"'
```

The `bash -l` is required so the root login shell sources `/run/secrets/rendered/op-connect.env` (loads `OP_CONNECT_*` vars).

**Traefik first-time setup** (required before other stacks):
```bash
ssh root@docker-01 'install -d -m 0755 /docker-data/traefik && touch /docker-data/traefik/acme.json && chmod 600 /docker-data/traefik/acme.json'
```

`docker/edge/` is the exception: it runs on `edge-01`, a separate VM for public-facing apps that pulls `main` itself every night. `deploy.sh` never deploys it. See `docs/runbooks/edge-01.md`.

## Architecture

### Networking
All services join an external Docker network called `proxy`, which is created and owned by the Traefik stack. Services that need to be reverse-proxied must connect to `proxy`. Internal service communication (e.g., app ↔ database) uses isolated internal networks defined within each stack.

### DNS
AdGuard Home runs at `192.168.99.5`. The `adguard-sync` container watches Docker events and automatically creates CNAME rewrites (`service.calzone.zone → docker-01.calzone.zone`) for any container with Traefik host labels. No manual DNS setup needed when adding new services.

### Reverse Proxy (Traefik)
Traefik handles TLS termination via Let's Encrypt with Cloudflare DNS challenge. Services expose themselves to Traefik through Docker labels — copy the label block from an existing stack. Auth-protected services route through the `pocket-id-auth@file` middleware. The name is historical: the OIDC provider at `auth.calzone.zone` is [Authflair](https://github.com/grutamu/authflair), a Cloudflare Worker deployed from its own repo.

### Storage
- **Local persistent data**: bind-mounted from `/docker-data/[stack]/`
- **Shared media/photos**: NFS mounts from TrueNAS (`truenas.calzone.zone`) at `/mnt/hdd-pool/` or `/mnt/ssd-pool/`

### Backup
Application data is backed up to TrueNAS (`/mnt/hdd-pool/backups/docker01`) via Backrest. A pre-backup hook dumps all PostgreSQL databases (immich, netbox, paperless) before each run. NixOS `nas` then replicates the backup share offsite with rclone, daily to ChaMe S3 and weekly to Backblaze B2 (`nix/modules/storage/backups.nix`).

### Did a change break something?
`docker/canary/` uses every app for real, and the deploy workflow fails if something that worked before the deploy no longer does. To ask at any time: `ssh root@docker-01 'docker exec canary python -m canary verify --timeout 0'`. A Blackbox probe on an app behind the login proves only that the login page answers. A new service needs a target in `prometheus.yaml` and a check in `docker/canary/canary/checks.py`; CI fails without them.

### Reviewing alerts
When asked about a digest or AI triage message from the Discord alerts channel, read it from the `ai-ops` history instead of asking for a screenshot: `ssh root@docker-01 'docker exec ai-ops python -m aiops history --days 2 --json'` (see `docker/ai-ops/readme.md`).

### Conventions
- New stacks should use `environment:` passthrough (not `env_file:`) for secret injection
- Containers on multiple networks **must** include `traefik.docker.network=proxy` label, otherwise Traefik picks the wrong network and returns a gateway timeout
- Pin all container images to explicit version tags (no `:latest` or untagged images)

## Agentic Development & Git Policy

This repository is **public** and merges to `main` **auto-deploy** to `docker-01` via GitHub Actions. Follow these guardrails in every session:

- **Branch + PR only**: Always work on a feature branch (e.g., `feat/...`, `fix/...`, `chore/...`, `perf/...`). Never push directly to `main`, force-push `main`, or bypass branch protection.
- **No self-merging or unsolicited deploys**: Open a PR and wait for CI (`validate` and `lint`) to pass, then hand back to the user for review and merge. Do **not** run `gh pr merge` or execute `deploy.sh` / mutating `docker compose` commands over SSH unless the user explicitly asks you to deploy or merge.
- **Do not weaken CI or repo protections**: Never disable checks, alter GitHub rulesets/branch protection, or skip hooks to make a PR pass.
- **Strict secret hygiene**: Never commit `.env` files, resolved configs (`acme.json`, `1password-credentials.json`, `docker/frigate/config/config.yml`, `docker/mediaserver/recyclarr/recyclarr.yml`), unencrypted `secrets/*.yaml`, `.age` keys, or literal secret values. Use `op://` templates for Docker stacks and SOPS for host secrets, and never read or echo secret values from 1Password into files or logs.
- **Bot comments**: Automation that posts to GitHub must use `upsert_comment` from `.github/scripts/github_comments.py`, which stops quoted or model-written text from pinging people or linking back to other repos' issues. Never post such text any other way.
- **High-blast-radius paths**: Call out blast radius and rollback steps explicitly in the PR description whenever touching `.github/workflows/`, `docker/deploy.sh`, `docker/github-runner/`, `docker/traefik/`, `docker/1password/`, `docker/immich/`, `docker/frigate/`, `docker/mcp-servers/`, `docker/cliproxyapi/`, `tofu/`, `flake.nix`, `flake.lock`, `.sops.yaml`, `secrets/`, `Makefile`, `nix/modules/common/`, or `nix/hosts/`.
