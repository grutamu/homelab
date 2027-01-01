# Restore Procedures

## Backup Strategy Overview

docker-01 has two independent backup layers:

| Layer | Tool | Schedule | Destination | Retention | Best for |
|-------|------|----------|-------------|-----------|----------|
| VM snapshot | Proxmox | Nightly 21:00 | `nas` (`truenas.calzone.zone`) → ChaMe S3 (daily) & Backblaze B2 (weekly) | 7 daily (`keep-last=7`) | Full VM recovery, disaster recovery |
| File-level | Backrest (Restic) | Nightly 03:00 | `nas` (`/mnt/hdd-pool/backups/docker01`) → ChaMe S3 (daily) & Backblaze B2 (weekly) | 7 daily, 4 weekly, 6 monthly | Granular file/DB restore without touching the VM |

**Primary recovery path is always Proxmox.** Backrest exists for fast granular restores — recovering a single service or database without the overhead of a full VM restore.

> **Note:** NFS-mounted data (Immich photos, Paperless documents, Grimmory ebooks, media) lives on `nas` (`truenas.calzone.zone`, running NixOS) directly and is not on docker-01's disk. `nas` manages ZFS snapshots (`nix/modules/storage/snapshots.nix`: 24 hourly / 7 daily on `ssd-pool/{nas-data,photos,apps/paperless,apps/paperless/consume,apps/syncthing}`; 14 daily on `hdd-pool/backups` including `docker01` and `homeassistant`; 3 daily on `hdd-pool/backups/{proxmox,veeam}` for ransomware/deletion rollback without pinning weeks of rotated archive churn) and offsite `rclone` replication (`nix/modules/storage/backups.nix`). Media and ebooks live on the mergerfs/SnapRAID pool (`/mnt/hdd-pool/media`) and Frigate recordings live on `ssd-pool/frigate` — none of those have ZFS snapshots.

---

## 1. Restore a file or directory (Backrest — fastest)

Use when you need to recover a specific file or service data directory without a full VM restore.

### Via Backrest UI

1. Open `backrest.calzone.zone`
2. Select your repo → **Snapshots**
3. Find the snapshot by date
4. Click **Restore** → browse to the path (e.g., `/source/paperless`)
5. Either **Download** the `.tar.gz` archive, or restore to a path under `/source/...`

> **Container vs. host paths:** Backrest mounts host `/docker-data` at `/source` inside the container. A Backrest UI restore target such as `/tmp/` writes to the container's ephemeral `/tmp/`, **not** `/tmp/` on the `docker-01` host. Only paths under `/source/` map back to `/docker-data/` on the host.

### Via CLI on `docker-01`

The running `backrest` container already has `/bin/restic`, the NFS repo mounted at `/backups`, and `RESTIC_PASSWORD` loaded in memory:

```bash
ssh root@docker-01

# Inspect available snapshots
docker exec backrest restic -r /backups snapshots --compact

# Extract a single file directly to the host's /tmp/
docker exec backrest restic -r /backups dump latest /source/db-dumps/netbox.sql > /tmp/netbox.sql

# Restore a directory (latest:/source strips the leading /source prefix)
docker exec backrest restic -r /backups restore latest:/source/paperless --target /tmp/restore-paperless
docker cp backrest:/tmp/restore-paperless /tmp/restore-paperless
docker exec backrest rm -rf /tmp/restore-paperless
```

---

## 2. Restore a database (Backrest)

Before each backup run, `docker/backup/scripts/pre-backup.sh` dumps `immich`, `netbox`, `paperless` (PostgreSQL via `pg_dump` 17) and `grimmory` (MariaDB via `mariadb-dump --single-transaction`) into `/docker-data/db-dumps/`. Those files are included in every snapshot as `/source/db-dumps/`.

### Step 1 — Extract the dump file to `/tmp/` on `docker-01`

Either download the `.sql` file from `backrest.calzone.zone` (**Snapshots** → `/source/db-dumps/`) or dump it directly to `/tmp/` on `docker-01`:

```bash
ssh root@docker-01

# Replace `latest` with a specific snapshot ID if rolling back to an earlier date
docker exec backrest restic -r /backups dump latest /source/db-dumps/<db>.sql > /tmp/<db>.sql
```

### Step 2 — Load the dump into the running database container

> **PostgreSQL notes (Immich, NetBox, Paperless):**
> - The pre-backup `pg_dump` files have **no `DROP` statements**, so loading them over an existing populated database fails with "already exists" errors. Stop the app container and drop + recreate the database first.
> - The `backrest` image installs `postgresql17-client`, so `pg_dump` 17 emits `SET transaction_timeout = 0;` — a PostgreSQL 17 parameter that PostgreSQL 16 (`immich_postgres` and `netbox-postgres`) rejects with `ERROR: unrecognized configuration parameter "transaction_timeout"`, causing `psql -v ON_ERROR_STOP=1` to abort immediately. Strip that line with `sed '/^SET transaction_timeout = 0;/d'` when restoring into PostgreSQL 16.

#### NetBox (`netbox-postgres`, PostgreSQL 16)

```bash
docker stop netbox-server

docker exec netbox-postgres psql -U netbox -d postgres -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE netbox WITH (FORCE)" -c "CREATE DATABASE netbox"
sed '/^SET transaction_timeout = 0;/d' /tmp/netbox.sql \
  | docker exec -i netbox-postgres psql -U netbox -d netbox --single-transaction -v ON_ERROR_STOP=1

docker start netbox-server
```

#### Paperless (`paperless-db-1`, PostgreSQL 17)

Use `TEMPLATE template0` when recreating the database so `CREATE DATABASE` does not fail if `template1` has a glibc collation version mismatch after a base image update.

```bash
docker stop paperless-webserver-1

docker exec paperless-db-1 psql -U paperless -d postgres -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE paperless WITH (FORCE)" -c "CREATE DATABASE paperless TEMPLATE template0"
docker exec -i paperless-db-1 psql -U paperless -d paperless --single-transaction -v ON_ERROR_STOP=1 \
  < /tmp/paperless.sql

docker start paperless-webserver-1
```

#### Immich (`immich_postgres`, PostgreSQL 16)

Recreating the database **discards everything in the current Immich database**; photos on the NAS are not touched.

```bash
docker stop immich_server

docker exec immich_postgres sh -c 'psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE immich WITH (FORCE)" -c "CREATE DATABASE immich"'
sed '/^SET transaction_timeout = 0;/d' /tmp/immich.sql \
  | docker exec -i immich_postgres sh -c 'psql -U "$POSTGRES_USER" -d immich \
  --single-transaction -v ON_ERROR_STOP=1'

docker start immich_server
```

**Rolling back an Immich upgrade:** Immich does not support downgrades. Once a newer version has migrated the database, the older server exits at startup with `Migration "..." was already applied to this database`. Revert the image tags and let the deploy finish (`immich_server` will crash-loop), then run the steps above with a dump taken before the upgrade. Anything uploaded after that dump stays on the NAS but is missing from the restored database.

#### Grimmory (`grimmory-mariadb`, MariaDB 11.8)

The `mariadb-dump --single-transaction` dump includes `DROP TABLE IF EXISTS` for every table, and dropping/recreating the schema also clears any tables introduced by a newer Flyway migration while preserving database-level grants in `mysql.db`. Ebook files live on the NAS (`:/mnt/hdd-pool/media/media/ebooks`) and are not touched.

```bash
docker stop grimmory

docker exec grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" \
  -e "DROP DATABASE IF EXISTS grimmory; CREATE DATABASE grimmory;"'
docker exec -i grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" grimmory' \
  < /tmp/grimmory.sql

docker start grimmory
```

Clean up `/tmp/<db>.sql` once verified.

---

### Pocket ID archive (retired 2026-12-30)

Authflair replaced Pocket ID as the OIDC provider at `auth.calzone.zone`. The final Pocket ID v3.5.0 data is in `/docker-data/archive/pocket-id-2026-12-30/` on `docker-01` (and in Backrest snapshots from 2026-12-31 on, under `/source/archive/`): a `pocket-id export` ZIP, copies of both SQLite databases, uploads and a README. The databases need `ENCRYPTION_KEY` from the `pocket-id` item in the 1Password `docker` vault, so keep that item as long as the archive.

To go back:

1. Revert the PR that removed `docker/pocket-id/`, and take `auth.calzone.zone` out of `SKIP_HOSTS` in `docker/adguard-sync/`.
2. If `/docker-data/pocket-id` is gone, recreate it from the archive (`pocket-id.db`, `francis.db`, unpacked `uploads.tar.gz`) and create `/docker-data/pocket-id-cache`. Both must be owned by `1000:1000`.
3. Take the hostname off the Authflair Worker and restore its previous public DNS record.

Anything changed in Authflair after 2026-12-27 is not in the archive.

---

## 3. Full VM restore (Proxmox — disaster recovery)

Use when docker-01 itself needs to be recovered. This restores the entire VM to a known-good state.

1. In Proxmox: **Storage (truenas) → Backups**
2. Find the `vzdump-qemu-106-*.vma.zst` backup to restore from
3. Click **Restore** → select target node → **Restore**
4. Once booted, redeploy any stacks that were updated after the backup timestamp:
   ```bash
   ssh root@docker-01 'bash -l -c "cd /root/homelab && git pull && ./docker/deploy.sh [stack]"'
   ```

> The Proxmox backup captures everything on docker-01's disk including `/docker-data/`, Docker itself, and all configs. A full restore brings the VM back to its exact state at backup time.

---

## 4. Full rebuild from scratch

Use only if the local Proxmox backup is also unavailable.

### Step 1 — Restore VM backup from offsite storage (ChaMe S3 or Backblaze B2)

NixOS `nas` syncs `/mnt/hdd-pool/backups` offsite daily to ChaMe S3 (`rclone-sync-hdd-chame` → `chame:truenas/hdd-pool`) and weekly to Backblaze B2 (`rclone-sync-hdd-b2` → `b2-backup:hdd-pool/backups`). Download the latest `vzdump-qemu-106-*.vma.zst` from ChaMe S3 or B2, copy to the NAS, then restore via Proxmox as above.

### Step 2 — If VM backup is unrecoverable, rebuild from IaC (`grutamu/homelab`)

`docker-01` (VM 106) is declaratively defined in `tofu/docker-01.tf` and `nix/hosts/docker-01/` (OpenTofu + NixOS + `disko` + `sops-nix`). Provisioning the VM and installing NixOS automatically restores Docker Engine, the Arc A310 drivers/render GID 993, `1password-cli`, `/run/secrets/onepassword_credentials_json`, and `OP_CONNECT_*` in root login shells.

Once the rebuilt NixOS host is booted:

```bash
# Clone repo (public HTTPS — no SSH deploy key needed)
git clone https://github.com/grutamu/homelab.git /root/homelab

# Start 1Password Connect (credentials already placed by sops-nix)
docker compose -f /root/homelab/docker/1password/docker-compose.yaml up -d

# Recreate proxy network with the subnet trusted by cliproxyapi
docker network create --subnet 172.19.0.0/16 proxy

# Create Traefik ACME store (if not already restored under /docker-data)
install -d -m 0755 /docker-data/traefik
touch /docker-data/traefik/acme.json
chmod 600 /docker-data/traefik/acme.json

# Restore /docker-data from Backrest repo on the NAS.
# Backrest archives host /docker-data under /source, so `latest:/source`
# strips the /source prefix and restores directly into /docker-data.
install -d -m 0755 /mnt/restore /docker-data
mount -t nfs truenas.calzone.zone:/mnt/hdd-pool/backups/docker01 /mnt/restore
bash -l -c 'RESTIC_PASSWORD=$(op read op://docker/backrest/RESTIC_PASSWORD) nix run nixpkgs#restic -- -r /mnt/restore restore latest:/source --target /docker-data'
umount /mnt/restore

# Restore databases from consistent dumps (raw DB data dirs copied mid-write may be inconsistent)
bash -l -c "/root/homelab/docker/deploy.sh immich"
# then load /docker-data/db-dumps/immich.sql as in section 2, "Immich"

bash -l -c "/root/homelab/docker/deploy.sh netbox"
# then load /docker-data/db-dumps/netbox.sql as in section 2, "NetBox"

bash -l -c "/root/homelab/docker/deploy.sh paperless"
# then load /docker-data/db-dumps/paperless.sql as in section 2, "Paperless"

bash -l -c "/root/homelab/docker/deploy.sh grimmory"
# then load /docker-data/db-dumps/grimmory.sql as in section 2, "Grimmory"

# Deploy everything + GitHub Actions runner
bash -l -c "/root/homelab/docker/deploy.sh"
bash -l -c "cd /root/homelab/docker/github-runner && op run --env-file=.env.tpl -- docker compose up -d --build"
```

---

## 5. Non-Destructive Restore Drill

Run periodically to verify repo readability, `RESTIC_PASSWORD`, dump validity, and offsite sync health without touching live databases or service data:

```bash
ssh root@docker-01 bash -s <<'EOF'
set -euo pipefail
DRILL_DIR=$(mktemp -d /tmp/restore-drill-XXXXXX)
cleanup() {
  rm -rf "$DRILL_DIR"
  docker exec netbox-postgres psql -U netbox -d postgres -c "DROP DATABASE IF EXISTS netbox_restoretest WITH (FORCE);" >/dev/null 2>&1 || true
  docker exec paperless-db-1 psql -U paperless -d postgres -c "DROP DATABASE IF EXISTS paperless_restoretest WITH (FORCE);" >/dev/null 2>&1 || true
  docker exec grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS grimmory_restoretest;"' >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 1. Verify snapshots and restore sample files from latest + oldest snapshot
docker exec backrest restic -r /backups snapshots --compact
OLDEST_ID=$(docker exec backrest restic -r /backups snapshots --json | jq -r '.[0].short_id')
docker exec backrest restic -r /backups dump "$OLDEST_ID" /source/db-dumps/netbox.sql > "$DRILL_DIR/netbox-oldest.sql"
docker exec backrest restic -r /backups dump latest /source/db-dumps/netbox.sql > "$DRILL_DIR/netbox.sql"
docker exec backrest restic -r /backups dump latest /source/db-dumps/paperless.sql > "$DRILL_DIR/paperless.sql"
docker exec backrest restic -r /backups dump latest /source/db-dumps/grimmory.sql > "$DRILL_DIR/grimmory.sql"
ls -lh "$DRILL_DIR"

# 2. Throwaway NetBox (PostgreSQL 16) load
docker exec netbox-postgres psql -U netbox -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE netbox_restoretest;"
sed '/^SET transaction_timeout = 0;/d' "$DRILL_DIR/netbox.sql" \
  | docker exec -i netbox-postgres psql -U netbox -d netbox_restoretest --single-transaction -v ON_ERROR_STOP=1 >/dev/null
docker exec netbox-postgres psql -U netbox -d netbox_restoretest -c \
  "SELECT count(*) AS tables FROM information_schema.tables WHERE table_schema = 'public';"

# 3. Throwaway Paperless (PostgreSQL 17) load
docker exec paperless-db-1 psql -U paperless -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE paperless_restoretest TEMPLATE template0;"
docker exec -i paperless-db-1 psql -U paperless -d paperless_restoretest --single-transaction -v ON_ERROR_STOP=1 \
  < "$DRILL_DIR/paperless.sql" >/dev/null
docker exec paperless-db-1 psql -U paperless -d paperless_restoretest -c \
  "SELECT count(*) AS tables FROM information_schema.tables WHERE table_schema = 'public';"

# 4. Throwaway Grimmory (MariaDB 11.8) load
docker exec grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" -e "CREATE DATABASE grimmory_restoretest;"'
docker exec -i grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" grimmory_restoretest' \
  < "$DRILL_DIR/grimmory.sql"
docker exec grimmory-mariadb sh -c 'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" grimmory_restoretest -e \
  "SELECT count(*) AS tables FROM information_schema.tables WHERE table_schema = '\''grimmory_restoretest'\'';"'
EOF
```

Also verify offsite replication health on `nas` (via the Grafana **nas · Backups & Maintenance** dashboard or `systemctl status rclone-sync-hdd-chame.service rclone-sync-hdd-b2.service` on `nas`) and confirm `op://docker/backrest/RESTIC_PASSWORD` is present in 1Password outside `docker-01`.

---

## 6. Overriding `rclone --max-delete` After a Large Cleanup

The `rclone-sync-*` jobs in `nix/modules/storage/backups.nix` cap deletions per run (`1000` on `ssd-pool`, `2000` on `hdd-pool`, `25` on personal videos) in addition to ZFS mount/non-empty guards. Because the cap applies **per run**, an unattended timer deletes up to the limit and exits non-zero on each run until it catches up. ChaMe and Backblaze B2 track deletions independently, so each destination needs its own override if a large intentional cleanup (e.g., pruning >1,000 Immich files) trips the cap.

Reuse the unit's generated script rather than running `rclone sync` by hand so the ZFS mount/non-empty guards stay in place (and `RCLONE_DRY_RUN=true` covers every sync inside the two-stage `hdd-*` scripts):

```bash
# On nas, after confirming why the files were deleted:
u=rclone-sync-ssd-chame   # or rclone-sync-ssd-b2, rclone-sync-hdd-chame, rclone-sync-hdd-b2
systemctl stop "$u.timer"
s=$(systemctl show -p ExecStart --value "$u" | grep -oE '/nix/store/[^ ;]+' | head -1)

# 1. Dry-run without the cap (note the expected deletion count):
sed -E 's/--max-delete (1000|2000)//' "$s" | RCLONE_DRY_RUN=true bash

# 2. Real run with N set just above the dry-run delete count:
sed -E 's/--max-delete (1000|2000)/--max-delete N/' "$s" | bash

systemctl start "$u.timer"
```

---

## Reference

| What | Where |
|------|-------|
| Proxmox backups | Proxmox UI → Storage (truenas) → Backups → VM 106 (docker-01) |
| Backrest UI | `backrest.calzone.zone` |
| Restic repo | `truenas.calzone.zone:/mnt/hdd-pool/backups/docker01` |
| Restic password | `op://docker/backrest/RESTIC_PASSWORD` (1Password, backed up outside `docker-01`) |
| Offsite sync — ChaMe S3 (daily 02:00) | `rclone-sync-hdd-chame` on NixOS `nas` → `chame:truenas/hdd-pool` (`nix/modules/storage/backups.nix`) |
| Offsite sync — Backblaze B2 (weekly Sun 03:00) | `rclone-sync-hdd-b2` on NixOS `nas` → `b2-backup:hdd-pool/backups` (`nix/modules/storage/backups.nix`) |
| DB dumps (in Restic snapshots) | `/source/db-dumps/` (`immich.sql`, `netbox.sql`, `paperless.sql`, `grimmory.sql`) |
