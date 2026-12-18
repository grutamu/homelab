# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is a homelab Docker Compose configuration repository managing self-hosted services on a single host. All services are organized into stacks, each with its own directory and `docker-compose.yaml`.

## Docker Host

- Hostname: `docker-01` (NixOS VM 106 managed by `grutamu/homelab-iac`; Tailscale IP: `100.79.25.97`)
- SSH: `ssh root@docker-01`
- Repo location on host: `/root/homelab-docker/`

## Secret Management

Secrets are **never committed** — they live in 1Password and are injected at deploy time via the [1Password CLI](https://developer.1password.com/docs/cli) and a local [1Password Connect](https://developer.1password.com/docs/connect) server running on `docker-01` at `http://localhost:7070`.

Templates use `op://vault/item/field` syntax. The `docker` vault in 1Password holds all homelab credentials.

**Connect server credentials** are rendered by `sops-nix` (via `grutamu/homelab-iac`) to `/run/secrets/rendered/op-connect.env` (`OP_CONNECT_HOST`, `OP_CONNECT_TOKEN`) and sourced automatically in root login shells. No interactive sign-in is required.

### Secret injection methods

| Method | Command | When to use |
|--------|---------|-------------|
| `op run` | `op run --env-file=.env.tpl -- docker compose up -d` | Stack uses `environment:` passthrough — secrets never touch disk |
| `op inject` | `op inject -i .env.tpl -o .env -f` | Stack uses `env_file:` — Docker needs a file on disk |

When creating new stacks, use the `environment:` passthrough pattern (see `backup/docker-compose.yaml`) so secrets stay in memory only.

## Deploying / Managing Services

Use `deploy.sh` — it handles `git pull`, secret injection, and `docker compose up` automatically:

```bash
# Deploy a single stack
ssh root@docker-01 'bash -l -c "/root/homelab-docker/deploy.sh [stack]"'

# Deploy all stacks
ssh root@docker-01 'bash -l -c "/root/homelab-docker/deploy.sh"'
```

The `bash -l` is required so the root login shell sources `/run/secrets/rendered/op-connect.env` (loads `OP_CONNECT_*` vars).

**Traefik first-time setup** (required before other stacks):
```bash
ssh root@docker-01 'touch /root/homelab-docker/traefik/config/acme.json && chmod 600 /root/homelab-docker/traefik/config/acme.json'
```

## Architecture

### Networking
All services join an external Docker network called `proxy`, which is created and owned by the Traefik stack. Services that need to be reverse-proxied must connect to `proxy`. Internal service communication (e.g., app ↔ database) uses isolated internal networks defined within each stack.

### DNS
AdGuard Home runs at `192.168.99.5`. The `adguard-sync` container watches Docker events and automatically creates CNAME rewrites (`service.calzone.zone → docker-01.calzone.zone`) for any container with Traefik host labels. No manual DNS setup needed when adding new services.

### Reverse Proxy (Traefik)
Traefik handles TLS termination via Let's Encrypt with Cloudflare DNS challenge. Services expose themselves to Traefik through Docker labels — copy the label block from an existing stack. Auth-protected services route through the `pocket-id-auth@file` middleware.

### Storage
- **Local persistent data**: bind-mounted from `/docker-data/[stack]/`
- **Shared media/photos**: NFS mounts from TrueNAS (`truenas.calzone.zone`) at `/mnt/hdd-pool/` or `/mnt/ssd-pool/`

### Backup
Application data is backed up to TrueNAS (`/mnt/hdd-pool/backups/docker01`) via Backrest. A pre-backup hook dumps all PostgreSQL databases (immich, netbox, paperless) before each run. TrueNAS syncs the share to Backblaze B2.

### Conventions
- New stacks should use `environment:` passthrough (not `env_file:`) for secret injection
- Containers on multiple networks **must** include `traefik.docker.network=proxy` label, otherwise Traefik picks the wrong network and returns a gateway timeout
- Pin all container images to explicit version tags (no `:latest` or untagged images)

## Agentic Development & Git Policy

This repository is **public** and merges to `main` **auto-deploy** to `docker-01` via GitHub Actions. Follow these guardrails in every session:

- **Branch + PR only**: Always work on a feature branch (e.g., `feat/...`, `fix/...`, `chore/...`, `perf/...`). Never push directly to `main`, force-push `main`, or bypass branch protection.
- **No self-merging or unsolicited deploys**: Open a PR and wait for CI (`validate` and `lint`) to pass, then hand back to the user for review and merge. Do **not** run `gh pr merge` or execute `deploy.sh` / mutating `docker compose` commands over SSH unless the user explicitly asks you to deploy or merge.
- **Do not weaken CI or repo protections**: Never disable checks, alter GitHub rulesets/branch protection, or skip hooks to make a PR pass.
- **Strict secret hygiene**: Never commit `.env` files, resolved configs (`acme.json`, `1password-credentials.json`, `frigate/config/config.yml`, `mediaserver/recyclarr/recyclarr.yml`), or literal secret values. Use `op://` templates only, and never read or echo secret values from 1Password into files or logs.
- **High-blast-radius paths**: Call out blast radius and rollback steps explicitly in the PR description whenever touching `.github/workflows/`, `deploy.sh`, `github-runner/`, `traefik/`, `pocket-id/`, `1password/`, `immich/`, `frigate/`, `mcp-servers/`, or `cliproxyapi/`.
