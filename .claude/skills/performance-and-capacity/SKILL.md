---
name: performance-and-capacity
description: Audit and optimize CPU, memory, disk, NFS, ZFS ARC, Docker container, Frigate NVR, and GPU efficiency across the homelab without breaking reliability or monitoring.
---

# Performance, Efficiency & Capacity Operations

Use this skill for high CPU/RAM/disk/throttling alerts (`HighCPULoad`, `HighMemoryLoad`, `UnusualMemoryGrowth`, `ContainerHighMemoryUsage`, `ContainerCPUThrottling`, `HighDiskUsage`, `ZfsPoolHighUsage`, `MediaPoolHighUsage`), idle power/CPU audits, or storage cleanup & sizing.

## 1. Pre-Flight Ground Truth (Measure First — Never Tune Blind)

Use Grafana/Prometheus MCP (`grafana_query_prometheus`) or `homelab-ops.py triage`:

```promql
# Top 10 CPU-consuming containers on docker-01 (5m avg cores)
topk(10, sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[5m])))

# Top 10 containers by real memory pressure (% of mem_limit, minus active file cache)
topk(10, (container_memory_working_set_bytes{name!=""} - container_memory_total_active_file_bytes{name!=""}) / (container_spec_memory_limit_bytes{name!=""} > 0) * 100)

# Containers hitting CFS CPU throttling
topk(10, rate(container_cpu_cfs_throttled_periods_total{name!=""}[5m]) / rate(container_cpu_cfs_periods_total{name!=""}[5m]) > 0.05)

# Disk usage across all monitored non-media-branch ext4/xfs filesystems
(1 - node_filesystem_avail_bytes{fstype=~"ext4|xfs",mountpoint!~"/mnt/media-disks/.*"} / node_filesystem_size_bytes{fstype=~"ext4|xfs",mountpoint!~"/mnt/media-disks/.*"}) * 100

# ZFS pool fill % and ARC size vs hit ratio on nas
(zfs_pool_allocated_bytes / zfs_pool_size_bytes) * 100
node_zfs_arc_size / 1024 / 1024 / 1024
```

Read-only disk/Docker inspection on `docker-01` or `nas`:
```bash
ssh -i ~/.ssh/truenas root@192.168.99.41 'df -h / /docker-data; docker system df'
ssh -i ~/.ssh/truenas root@192.168.99.10 'zpool list; zfs list -o name,used,avail,refer,usedbysnapshots -s used | tail -n 20; df -h /mnt/hdd-pool/media'
```

## 2. Proven Efficiency Patterns in This Homelab

Before inventing changes, know the optimizations already in place so you don't undo them or repeat them:

1. **Frigate NVR (`docker/frigate/`):**
   - `OPENCV_FOR_THREADS_NUM=1` (prevents thread explosion per camera).
   - `preset-vaapi` + `device: GPU` on Intel Arc A310 (direct VA-API, ~43% less FFmpeg CPU than QSV).
   - `preset-record-generic-audio-copy` (stream-copies Protect AAC-LC, ~70% less recording CPU).
   - Low-res `detect` at 3 fps (`packagecam` detect disabled, 640×480 @ 1 fps thumbnail pipe, `shm_size: 200mb`).
2. **Docker Idle CPU & Memory (`docker/*`):**
   - Healthcheck intervals shouldn't spam heavy forks every 5s; match realistic intervals (30s–60s).
   - Go containers use `GOMEMLIMIT` (~75% of `mem_limit`) so GC stays smooth under `ContainerHighMemoryUsage` (>85%).
   - Avoid aggressive NFS directory polling scanners.
   - `docker-01` runs weekly Docker auto-prune (`nix/modules/docker/engine.nix`), while `gpu-host` deliberately disables auto-prune (multi-GB inference engine images).
3. **`nas` Storage & Memory (`nix/hosts/nas/` + `nix/modules/storage/`):**
   - 16 GiB VM: ZFS ARC pinned `arcMinBytes = 4 GiB`, `arcMaxBytes = 10 GiB` (leaves 6 GiB for mergerfs/XFS/SnapRAID/rclone/nfsd).
   - `nfsd` raised to 256 threads for concurrent media/backup I/O.
   - Sanoid `hdd-pool/backups/{proxmox,veeam}` capped at 3 daily snapshots (prevents rotated archive churn from pinning terabytes in ZFS snapshots!).
   - Offsite rclone uses `--fast-list` + `--transfers 16` + `Nice=10` + `IOSchedulingClass=best-effort`.
4. **NFSv4.2 (`docker/*/docker-compose.yaml`):**
   - Volumes use `nfsvers=4.2,nconnect=4,noatime`. Remember Linux shares one NFS client per `(server, minor_version)` — an `nconnect`-only change needs all mounts of that minor version unmounted to take effect.
5. **`gpu-host` Memory & Power:**
   - RTX 3090 power-capped at `290 W` (`gpu-power-limit.service`).
   - 32 GiB host RAM + 25% zram + 8 GiB swapfile; QEngine launched with `FLASH_NGRAM_PIN=0 FLASH_KV_ARCHIVE_GB=0 FLASH_PREFIX_GB=0`.

## 3. Procedure A — Investigating & Fixing High Disk Usage

1. Identify whether disk fill is on OS/Docker (`scsi0`), `/docker-data` (`scsi1`), ZFS dataset/snapshots (`nas`), or media pool:
   - **`docker-01` `/` full:** Check `docker system df` (dangling build cache/layers — **NEVER prune MinIO's cached image** `quay.io/minio/minio:RELEASE.2025-04-22T22-12-26Z`!), `/var/lib/docker/containers/*/*-json.log`, and Nix store (`nix-collect-garbage --delete-older-than 14d` runs weekly).
   - **`docker-01` `/docker-data` full:** `ssh -i ~/.ssh/truenas root@192.168.99.41 'du -xhd 2 /docker-data | sort -hr | head -n 20'` (check Loki chunks, Prometheus 30d TSDB, `/docker-data/archive/`, DB dumps).
   - **`nas` ZFS pool >85%:** Check `zfs list -t snapshot -o name,used -s used | tail -n 20` — oversized snapshots on high-churn backup datasets are the #1 cause!
   - **`nas` media pool >90%:** Media capacity is managed via Maintainerr / Radarr / Sonarr / adding disks; do NOT delete media files directly by hand.

## 4. Procedure B — Right-Sizing Container Limits (`mem_limit` / CPU)

1. Check 7-day p99 memory (`container_memory_working_set_bytes - container_memory_total_active_file_bytes`) and OOM kill history before raising or lowering `mem_limit`.
2. Leave ≥25% headroom above 7-day peak (and keep `mem_limit` high enough that normal operation stays <75% so `ContainerHighMemoryUsage` at 85% stays quiet).
3. Edit `docker/<stack>/docker-compose.yaml` on a feature branch, test with `homelab-ops.py preflight`, and hand back with before/after metrics (or open a PR when asked).

## 5. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
# After live deploy (when requested):
ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec canary python -m canary verify --timeout 0'
```
Compare Prometheus CPU/RAM/disk metrics 15–30 minutes after deploy against the pre-change baseline.

## 6. Stop & Escalate Triggers

STOP and confirm with the user before:
- Running `docker system prune -a` on `docker-01` (risk of deleting locally cached archived MinIO image) or `gpu-host` (deletes 11 GB QEngine / 7 GB llama.cpp images).
- Deleting any ZFS snapshot, Backrest snapshot, `/docker-data/archive/*`, or media files.
- Lowering `mem_limit` on DB containers (`immich_postgres`, `netbox-postgres`, `paperless-db-1`, `grimmory-mariadb`) or `frigate` below observed peak + 25%.
