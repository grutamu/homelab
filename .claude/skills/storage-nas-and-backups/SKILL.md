---
name: storage-nas-and-backups
description: Diagnose and manage NixOS nas storage (ZFS pools, SnapRAID/mergerfs media pool, SMART alerts, NFS/SMB shares), Backrest/Restic backups, Sanoid snapshots, offsite rclone (ChaMe S3 and Backblaze B2), and database/file restores.
---

# Storage (`nas`), Backups & Granular Restores

Use this skill for ZFS/SMART/media-pool/NFS/SMB issues on `nas` (`192.168.99.10`), Backrest/Sanoid/rclone backup alerts, or restoring files and databases (`immich`, `netbox`, `paperless`, `grimmory`).

## 1. Pre-Flight Ground Truth (Read-Only)

```bash
# Quick host & storage diagnostic snapshot (auto-uses ~/.ssh/homelab-ro or ~/.ssh/truenas)
python3 scripts/ops/homelab-ops.py triage --host nas

# Detailed read-only checks on nas (always pass -i ~/.ssh/truenas from gpu-host!)
ssh -i ~/.ssh/truenas root@192.168.99.10 'zpool status -x; zpool list; df -h /mnt/hdd-pool/media /mnt/ssd-pool /mnt/hdd-pool; systemctl --failed'

# Check Backrest snapshots on docker-01
ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec backrest restic -r /backups --no-lock snapshots --latest 5 --compact'

# Check offsite rclone & SnapRAID timers on nas
ssh -i ~/.ssh/truenas root@192.168.99.10 'systemctl list-timers "rclone-*" "homelab-snapraid-*" --no-pager; systemctl status rclone-sync-ssd-chame rclone-sync-hdd-chame homelab-snapraid-sync --no-pager | head -n 60'
```

## 2. Storage & Backup Architecture Map

- **ZFS Pools (`nas`):** `hdd-pool`, `ssd-pool` (ARC pinned `4–10 GiB` on 16 GiB VM; `devNodes = "/dev/disk/by-partuuid"`).
- **Media Pool (`nas`):** `/mnt/hdd-pool/media` — XFS data disks + `fuse.mergerfs` + SnapRAID parity (`nix/modules/storage/media-pool.nix`). Individual `/mnt/media-disks/*` are intentionally filled up to ~97% (`minfreespace=250G`) and excluded from `HighDiskUsage`.
- **Sanoid ZFS Snapshots (`nix/modules/storage/snapshots.nix`):**
  - `ssd-pool/{nas-data,photos,apps/paperless,apps/paperless/consume,apps/syncthing}`: 24 hourly, 7 daily.
  - `hdd-pool/backups` (recursive, incl. `docker01`, `homeassistant`): 14 daily.
  - `hdd-pool/backups/{proxmox,veeam}`: 3 daily (short ransomware/deletion window).
  - Excluded (no ZFS snapshots): `ssd-pool/frigate`, mergerfs media pool, `apps/minio`.
- **Docker Backups (`docker/backup/`):** Backrest (Restic) runs nightly `03:00` to `/mnt/hdd-pool/backups/docker01` (host `/docker-data` mounted as `/source`). `pre-backup.sh` (`ON_ERROR_FATAL`) dumps `immich`, `netbox`, `paperless` (PG 17 `pg_dump`) and `grimmory` (MariaDB `mariadb-dump --single-transaction`) into `/source/db-dumps/`.
- **Proxmox VM Snapshots:** Nightly `21:00` (`vzdump-qemu-106-*.vma.zst`) to `nas` (7 daily, 12 monthly, 1 yearly). Primary full-VM recovery path!
- **Offsite Replication (`nix/modules/storage/backups.nix`):**
  - Daily `00:00` (`ssd-pool`) & `02:00` (`hdd-pool/backups` + guarded personal videos) → ChaMe S3 (`nas-01` `100.126.242.19:9000`).
  - Weekly Sun `01:00` (`ssd-pool`) & `03:00` (`hdd-pool`) → Backblaze B2.
  - Media-pool syncs have a strict sentinel guard so a failed/unmounted branch never wipes offsite data (`--max-delete 25`).

## 3. Hard Footguns & Invariants

1. **NEVER auto-reboot or carelessly restart `nas`.** Reloading NFS (`nix/modules/storage/shares.nix`) stalls all clients (`docker-01`, `edge-01`) for up to **90 seconds**.
2. **PostgreSQL 16 dump-strip trap (`immich_postgres`, `netbox-postgres`):** Backrest runs `pg_dump` 17, which emits `SET transaction_timeout = 0;`. PostgreSQL 16 rejects that line and aborts `ON_ERROR_STOP=1`! **ALWAYS pipe through `sed '/^SET transaction_timeout = 0;/d'` when restoring `immich` or `netbox`.**
3. **Paperless PostgreSQL 17 trap (`paperless-db-1`):** Always recreate with `CREATE DATABASE paperless TEMPLATE template0` to avoid glibc collation mismatch errors.
4. **No `DROP` statements in `pg_dump` files:** Stop the app container and `DROP DATABASE ... WITH (FORCE)` + `CREATE DATABASE ...` before loading.
5. **Backrest UI path trap:** Inside the Backrest container, host `/docker-data` is `/source`. Restoring to `/tmp/` in the UI writes to the container's ephemeral `/tmp/`, NOT `docker-01`'s `/tmp/`.
6. **SMART counter distinction:**
   - `Reallocated_Sector_Ct`, `Current_Pending_Sector`, `Offline_Uncorrectable`, `Reported_Uncorrect` growth = **dying drive media** (plan replacement!).
   - `UDMA_CRC_Error_Count` growth = **SAS/SATA cable or HBA/backplane link error** (reseat/replace cable, not necessarily bad platters).
   - Historic non-zero ATA error counts on `sdb`/`sdj` are normal; only NEW growth (`SmartErrorLogGrew`) matters.

## 4. Procedure A — Diagnosing Storage & Backup Alerts

- **`ZfsPoolUnhealthy` (CRITICAL):** `ssh -i ~/.ssh/truenas root@192.168.99.10 'zpool status -v'` → identify faulted/degraded vdev and read/write/cksum errors. **STOP and escalate** before replacing or clearing drives.
- **`SmartDriveUnhealthy` / `SmartErrorLogGrew` / `SmartDiskErrorCountersIncreased`:**
  ```bash
  ssh -i ~/.ssh/truenas root@192.168.99.10 'smartctl -a /dev/<dev>; smartctl -l error /dev/<dev> | head -n 40'
  ```
  Compare power-on hours of newest error against current `Power_On_Hours` and check `zpool status -v`.
- **`MediaPoolUnmounted` (CRITICAL):**
  ```bash
  ssh -i ~/.ssh/truenas root@192.168.99.10 'mount | grep -E "media|mergerfs"; systemctl status mnt-hdd\\x2dpool-media.mount --no-pager; lsblk -f'
  ```
- **`NFSMountError` (CRITICAL on `docker-01`):**
  1. Check `nas` is up and `nfs-server` is active (`ssh -i ~/.ssh/truenas root@192.168.99.10 'systemctl status nfs-server; exportfs -v'`).
  2. Check stale mounts on `docker-01` (`ssh -i ~/.ssh/truenas root@192.168.99.41 'mount | grep nfs; dmesg -T | grep -i nfs | tail -n 30'`).
  3. Compare the error time with the last `nfs-server` start on `nas`. A restart there is the usual cause, and the mount often recovers by itself: check again before proposing anything.
  4. Still stale? Propose (Tier 2, user approval) stopping EVERY container that uses the volume, then starting them again. `docker ps --filter volume=<volume> --format '{{.Names}}'` lists them; Docker remounts on the first start. `deploy.sh` leaves unchanged containers running and restarting only one of several keeps the old mount, so neither helps. Never `umount` the volume or edit `/etc/fstab`.
- **`BackupFailed` / `BackupNeverRan` / `BackupStale` / `RepoMaintenanceFailed`:**
  1. Check Backrest logs: `ssh -i ~/.ssh/truenas root@192.168.99.41 'docker logs --tail 80 backrest'`
  2. Verify `/docker-data/backrest/config.json` exists and NFS `/backups` is mounted inside `backrest`:
     `ssh -i ~/.ssh/truenas root@192.168.99.41 'ls -la /docker-data/backrest/config.json; docker exec backrest df -m /backups'`
  3. If `pre-backup.sh` failed, check which of the 4 DB containers (`immich_postgres`, `netbox-postgres`, `paperless-db-1`, `grimmory-mariadb`) failed `pg_dump`/`mariadb-dump`.

## 5. Procedure B — Disk Replacement & Clearing the SnapRAID 250-File Guard (TIER 3 — Confirm First!)

### 1. Clearing the SnapRAID 250-File Deletion/Update Guard (`homelab-snapraid-sync` failed)
`homelab-snapraid-sync` aborts intentionally if >250 files were removed or updated (`nix/modules/storage/media-pool.nix`):
1. Read-only inspection first:
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.10 'journalctl -u homelab-snapraid-sync -n 60 --no-pager; snapraid diff | tail -n 50'
   ```
2. Verify EVERY disk in `/mnt/media-disks/{parity1,data1,data2,data3}` is mounted and its `.mergerfs.branch` sentinel reads cleanly (zero disk I/O errors in `dmesg`!).
3. Present the `summary:removed` / `summary:updated` counts to the user. **ONLY after the user confirms the deletions/updates were intentional** (e.g., Maintainerr cleanup or library reorg), clear the guard via:
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.10 'flock /run/homelab-snapraid.lock sh -c "snapraid touch && snapraid sync"'
   ```
   **NEVER run `snapraid sync` if a disk is missing or showing I/O errors** — that overwrites parity and destroys recovery!

### 2. Replacing a Failed ZFS Disk (`hdd-pool` or `ssd-pool`)
1. Identify the failed member's PARTUUID and serial: `ssh -i ~/.ssh/truenas root@192.168.99.10 'zpool status -v; lsblk -o NAME,SIZE,MODEL,SERIAL,PARTUUID'`.
2. After the user physically swaps the disk: partition GPT, find the new `/dev/disk/by-partuuid/<new-uuid>` (ZFS uses `devNodes = "/dev/disk/by-partuuid"`), and ONLY with user confirmation run `zpool replace <pool> <old-partuuid> /dev/disk/by-partuuid/<new-uuid>`.
3. Monitor resilver with `zpool status <pool>` and verify `zpool status -x` returns healthy.

### 3. Replacing a Failed SnapRAID Media Disk (`data1`–`data3` or `parity1`)
1. **Data disk (`media-dataN`, XFS):** Format replacement with exact label (`mkfs.xfs -L media-dataN /dev/sdX1`), mount at `/mnt/media-disks/dataN`, recreate `.mergerfs.branch`, verify `snapraid status`, then ONLY with user confirmation run `flock /run/homelab-snapraid.lock snapraid -d dN -l /tmp/snapraid-fix.log fix` (rebuilds files from `parity1` + surviving data disks). Follow with `snapraid check -d dN` before resuming `homelab-snapraid-sync`.
2. **Parity disk (`media-parity1`, ext4):** Format with `mkfs.ext4 -m 0 -T largefile4 -L media-parity1 /dev/sdX1`, mount at `/mnt/media-disks/parity1`, recreate `.mergerfs.branch`, verify all data disks are healthy, then rebuild parity via `flock /run/homelab-snapraid.lock snapraid sync`.

## 6. Procedure C — Granular File & Database Restore (TIER 3 — Confirm With User First!)

Full exact commands live in `docs/runbooks/restore.md`. Summary checklist:

1. **Extract SQL dump to `/tmp/` on `docker-01`:**
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec backrest restic -r /backups dump latest /source/db-dumps/<db>.sql > /tmp/<db>.sql'
   ```
   (Replace `latest` with a specific snapshot ID when rolling back past an upgrade.)
2. **Restore per database:**
   - **NetBox (`netbox-postgres`, PG 16):** `docker stop netbox-server` → `DROP/CREATE DATABASE netbox` → `sed '/^SET transaction_timeout = 0;/d' /tmp/netbox.sql | docker exec -i netbox-postgres psql -U netbox -d netbox --single-transaction -v ON_ERROR_STOP=1` → `docker start netbox-server`.
   - **Paperless (`paperless-db-1`, PG 17):** `docker stop paperless-webserver-1` → `DROP DATABASE` + `CREATE DATABASE paperless TEMPLATE template0` → `psql --single-transaction -v ON_ERROR_STOP=1 < /tmp/paperless.sql` → `docker start paperless-webserver-1`.
   - **Immich (`immich_postgres`, PG 16):** `docker stop immich_server` → `DROP/CREATE DATABASE immich` (using `$POSTGRES_USER`) → `sed '/^SET transaction_timeout = 0;/d' /tmp/immich.sql | psql --single-transaction -v ON_ERROR_STOP=1` → `docker start immich_server`. (NAS photos are untouched.)
   - **Grimmory (`grimmory-mariadb`, MariaDB 11.8):** `docker stop grimmory` → `DROP/CREATE DATABASE grimmory` (using `$MARIADB_ROOT_PASSWORD`) → `mariadb ... grimmory < /tmp/grimmory.sql` → `docker start grimmory`. (NAS ebooks are untouched.)
3. Remove `/tmp/<db>.sql` after verifying.

### A deleted file or folder on the NAS

Most datasets have snapshots you can read directly, so this needs no rollback. Section 2 lists which datasets have them and for how long.

1. List the snapshots and pick the newest one from before the deletion (read-only). **Their names are in UTC.** Convert the user's time first: Chicago is UTC−6 in winter and UTC−5 in summer, so 10:20 CST is 16:20 UTC and the one to use is `..._16:00:..`, not `..._10:00:..`, which would lose six hours of changes. `nas-data` is `/mnt/ssd-pool/nas-data`:
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.10 'ls /mnt/ssd-pool/nas-data/.zfs/snapshot/'
   ssh -i ~/.ssh/truenas root@192.168.99.10 'ls -la /mnt/ssd-pool/nas-data/.zfs/snapshot/<name>/<path>'
   ```
2. Hand the user the copy command. It writes, so they approve or run it. Copy to a new name first, so nothing newer is overwritten:
   ```bash
   cp -a /mnt/ssd-pool/nas-data/.zfs/snapshot/<name>/<path> /mnt/ssd-pool/nas-data/<path>.restored
   ```
   From Windows (right-click the parent folder → Properties → Previous Versions) only the daily snapshots show up, so that can't bring back something made today.
3. Hourly snapshots are kept for 24 h only, so say how long is left. No snapshot? Use the offsite copies (`docs/runbooks/restore.md`).

**Never offer `zfs rollback` for this, not even as an alternative.** It throws away everything written to the whole dataset since the snapshot, and with `-r` the newer snapshots too.

## 7. Verification Gate

```bash
# After storage changes on nas (works without `make` on gpu-host):
python3 scripts/ops/homelab-ops.py verify nas
# After any DB/service restore on docker-01:
python3 scripts/ops/homelab-ops.py triage --overview
```

## 8. Stop & Escalate Triggers

STOP and get explicit user approval before:
- Running `DROP DATABASE`, `zpool clear/replace/detach/import -f`, `snapraid fix/sync`, `mkfs.*`, or deleting any snapshot/backup.
- Restarting `nfs-server` or rebooting `nas` (90s client stall / downtime).
- Modifying `nix/modules/storage/backups.nix` rclone filters (risk of offsite deletion if wrong).
