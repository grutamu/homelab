# Restore Procedures

## Backup Strategy Overview

docker-01 has two independent backup layers:

| Layer | Tool | Schedule | Destination | Retention | Best for |
|-------|------|----------|-------------|-----------|----------|
| VM snapshot | Proxmox | Nightly 21:00 | TrueNAS → Backblaze B2 | 7 daily, 12 monthly, 1 yearly | Full VM recovery, disaster recovery |
| File-level | Backrest (Restic) | Nightly 03:00 | TrueNAS → Backblaze B2 | 7 daily, 4 weekly, 6 monthly | Granular file/DB restore without touching the VM |

**Primary recovery path is always Proxmox.** Backrest exists for fast granular restores — recovering a single service or database without the overhead of a full VM restore.

> **Note:** NFS-mounted data (Immich photos, Paperless documents, media) lives on TrueNAS directly and is not on docker-01's disk. TrueNAS manages its own backups for those datasets.

---

## 1. Restore a file or directory (Backrest — fastest)

Use when you need to recover a specific file or service data directory without a full VM restore.

1. Open `backrest.calzone.zone`
2. Select your repo → **Snapshots**
3. Find the snapshot by date
4. Click **Restore** → browse to the path (e.g., `/source/paperless`)
5. Set restore target and click **Restore**

---

## 2. Restore a PostgreSQL database (Backrest)

Database dumps are written to `/docker-data/db-dumps/` before each backup and are included in every snapshot as `/source/db-dumps/`.

### Step 1 — Restore the dump file from Backrest UI

Restore the specific `.sql` file from a snapshot to `/tmp/` on docker-01.

### Step 2 — Load the dump into the running container

```bash
ssh root@docker-01

# Stop the app (not the database) to avoid conflicts
docker compose -f /root/homelab-docker/[stack]/docker-compose.yaml stop [app-service]

# Immich
docker exec -i immich_postgres psql -U postgres immich < /tmp/immich.sql

# NetBox
docker exec -i netbox-postgres psql -U netbox netbox < /tmp/netbox.sql

# Paperless
docker exec -i paperless-db-1 psql -U paperless paperless < /tmp/paperless.sql

# Restart the app
docker compose -f /root/homelab-docker/[stack]/docker-compose.yaml start [app-service]
```

---

## 3. Full VM restore (Proxmox — disaster recovery)

Use when docker-01 itself needs to be recovered. This restores the entire VM to a known-good state.

1. In Proxmox: **Storage (truenas) → Backups**
2. Find the `vzdump-qemu-106-*.vma.zst` backup to restore from
3. Click **Restore** → select target node → **Restore**
4. Once booted, redeploy any stacks that were updated after the backup timestamp:
   ```bash
   ssh root@docker-01 'bash -l -c "cd /root/homelab-docker && git pull && ./deploy.sh [stack]"'
   ```

> The Proxmox backup captures everything on docker-01's disk including `/docker-data/`, Docker itself, and all configs. A full restore brings the VM back to its exact state at backup time.

---

## 4. Full rebuild from scratch

Use only if the Proxmox backup is also unavailable (e.g., both local and B2 copies lost). See the Backrest restore path in this case.

### Step 1 — Restore VM backup from Backblaze B2

TrueNAS syncs Proxmox backups to B2. Download the latest `vzdump-qemu-106-*.vma.zst` from B2, copy to the NAS, then restore via Proxmox as above.

### Step 2 — If VM backup is unrecoverable, rebuild from IaC (`grutamu/homelab-iac`)

`docker-01` (VM 106) is declaratively defined in `grutamu/homelab-iac` (OpenTofu + NixOS + `disko` + `sops-nix`). Provisioning the VM and installing NixOS automatically restores Docker Engine, the Arc A310 drivers/render GID 993, `1password-cli`, the GitHub deploy key, `1password-credentials.json`, and `OP_CONNECT_*` in root login shells (see `docs/docker-01-cutover-plan.md` Phase 1A in `homelab-iac`).

Once the rebuilt NixOS host is booted:

```bash
# Clone repo
git clone git@github.com:grutamu/homelab-docker.git /root/homelab-docker

# Start 1Password Connect (credentials already placed by sops-nix)
docker compose -f /root/homelab-docker/1password/docker-compose.yaml up -d

# Recreate proxy network with the subnet trusted by cliproxyapi
docker network create --subnet 172.19.0.0/16 proxy

# Create Traefik ACME store (if not already restored under /docker-data)
install -d -m 0755 /docker-data/traefik
touch /docker-data/traefik/acme.json
chmod 600 /docker-data/traefik/acme.json

# Restore /docker-data from Backrest repo on the NAS
mkdir -p /mnt/restore
mount -t nfs truenas.calzone.zone:/mnt/hdd-pool/backups/docker01 /mnt/restore
bash -l -c 'RESTIC_PASSWORD=$(op read op://docker/backrest/RESTIC_PASSWORD) nix run nixpkgs#restic -- -r /mnt/restore restore latest --target / --include /docker-data'
umount /mnt/restore

# Restore databases from dumps
bash -l -c "/root/homelab-docker/deploy.sh immich"
docker exec -i immich_postgres psql -U postgres immich < /docker-data/db-dumps/immich.sql

bash -l -c "/root/homelab-docker/deploy.sh netbox"
docker exec -i netbox-postgres psql -U netbox netbox < /docker-data/db-dumps/netbox.sql

bash -l -c "/root/homelab-docker/deploy.sh paperless"
docker exec -i paperless-db-1 psql -U paperless paperless < /docker-data/db-dumps/paperless.sql

# Deploy everything + GitHub Actions runner
bash -l -c "/root/homelab-docker/deploy.sh"
bash -l -c "cd /root/homelab-docker/github-runner && op run --env-file=.env.tpl -- docker compose up -d --build"
```

---

## Reference

| What | Where |
|------|-------|
| Proxmox backups | Proxmox UI → Storage (truenas) → Backups → VM 106 (docker-01) |
| Backrest UI | `backrest.calzone.zone` |
| Restic repo | `truenas.calzone.zone:/mnt/hdd-pool/backups/docker01` |
| Restic password | `op://docker/backrest/RESTIC_PASSWORD` |
| B2 offsite (Proxmox VMs) | Synced by TrueNAS |
| B2 offsite (Restic repo) | Synced by TrueNAS |
| DB dumps (in Restic snapshots) | `/source/db-dumps/` |
