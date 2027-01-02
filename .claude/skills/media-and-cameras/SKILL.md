---
name: media-and-cameras
description: Operate and troubleshoot the media pipeline (Plex, Seerr, Wizarr on edge-01; Radarr, Sonarr, Prowlarr, SABnzbd, Bazarr, Recyclarr, Maintainerr, Tautulli, request-gateway, gluetun/qBittorrent, Grimmory, Shelfmark, Audiobookshelf) and Frigate NVR cameras.
---

# Media Pipeline & Frigate NVR Operations

Use this skill for issues or changes in `docker/mediaserver/`, `docker/torrent/`, `docker/edge/`, `docker/grimmory/`, `docker/shelfmark/`, `docker/audiobookshelf/`, or `docker/frigate/`.

## 1. Pre-Flight Ground Truth

```bash
python3 scripts/ops/homelab-ops.py inventory --service <app>
python3 scripts/ops/homelab-ops.py triage --service <app>
# Check all media & camera canary checks right now:
ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec canary python -m canary verify --timeout 0'
```

## 2. Architecture & Data Flow

- **Media Request & Automation Flow:**
  `Users (requests.calzone.zone)` → `edge-01` Cloudflare Tunnel → `seerr` (`192.168.30.10:5055`) → `request-gateway` (`192.168.99.41:8444` nginx allowlist) → `radarr` / `radarr-4k` / `sonarr` → `prowlarr` (indexers) → `sabnzbd` (Usenet) or `qbittorrent` (inside `gluetun` VPN) → NFS `/mnt/hdd-pool/media` (`nas`) → `plex` (`edge-01`, read-only NFS!).
  - **`arr-tools` (`docker/mediaserver/`):** Hardened (`read_only: true`, `cap_drop: ALL`, `mem_limit: 128m`) LLM-assisted `*arr` queue bot (`ghcr.io/grutamu/arr-tools`, digest-pinned). Runs every 30m (`INTERVAL_SECONDS=1800`, `MODE=act`, `CONFIDENCE_MIN=0.85`), queries `gpu-host` via Tailscale (`LLM_URL=http://100.123.167.70:8090/v1`; rules still run if `gpu-host` is in Windows), posts flagged items to Discord (only `DISCORD_OWNER_ID` clicks act), and writes audit logs to `/docker-data/arr-tools/audit.jsonl` (uid `1000:1000`). No Traefik route.
  - **`wizarr` (`invite.calzone.zone` on `edge-01`):** Generates invite links to onboard friends into Plex & Seerr (`TRUST_PROXY_HEADERS=true`, SQLite in `/docker-data/wizarr`).
- **Books & Audio:**
  - **`shelfmark` (`bookrequests.calzone.zone`):** Uses standard image (bundles Chromium Cloudflare bypasser → `mem_limit: 2g`, healthcheck disabled), `AUTH_METHOD=none` behind `pocket-id-auth@file`, `PUID/PGID=1000`, drops downloads directly into `/docker-data/grimmory/bookdrop`.
  - **`grimmory` (`books.calzone.zone`):** MariaDB 11.8 (`grimmory-mariadb`), enriches BookDrop imports and moves them to NFS `/mnt/hdd-pool/media/media/ebooks`.
  - **`audiobookshelf` (`audiobookshelf.calzone.zone`):** Port `80`, `mem_limit: 384m`, NFS `/mnt/hdd-pool/media`, native auth (`blackbox_http` `/healthcheck`, no Traefik SSO), config/metadata in `/docker-data/audiobookshelf/`.
- **Cameras (`docker/frigate/`):** UniFi Protect cameras → go2rtc (`rtspx://`) → Frigate NVR (`0.18.x`) → Intel Arc A310 (OpenVINO `device: GPU` + VA-API decode) → recordings on NFS `/mnt/ssd-pool/frigate` (3d continuous + 30d motion/alerts).

## 3. Hard Footguns & Invariants

### Request Gateway (`docker/mediaserver/request-gateway/default.conf`)
1. **Refusals MUST return `405`, NEVER `403`.** UDM Pro IPS flags `403` (`GPL WEB_SERVER 403 Forbidden`) and cuts `docker-01` off from `edge-01` for 5 minutes!
2. **Edits to `default.conf` do NOT auto-reload on deploy!** After merging, run (when asked):
   `ssh -i ~/.ssh/truenas root@192.168.99.41 "docker exec request-gateway sh -c 'nginx -t && nginx -s reload'"`
3. **Intentionally blocked:** `DELETE` (Seerr's delete button does not work by design), bulk editors, settings endpoints, and `moveFiles` query args.
4. **Seerr settings:** Each Radarr/Sonarr server points to `192.168.99.41:8444`, no SSL, URL base `/radarr`, `/radarr-4k`, `/sonarr`.

### Torrents & VPN (`docker/torrent/`)
1. **`qbittorrent` shares `gluetun`'s network namespace.** They are grouped in Renovate and recreated together.
2. **VPN leak check:** `canary` verifies `gluetun`'s public IP != home IP (`1.1.1.1/cdn-cgi/trace`). If `qbittorrent/vpn` fails, **NEVER bypass `gluetun`** or expose qBittorrent directly to the home WAN!
3. **`firewalled` connection status is normal** in qBittorrent (VPN has no port forwarding).
4. **qBittorrent tags:** Stay on real `5.x.x` tags (`renovate.json` blocks legacy `20.04.1` and `14.x` fake majors).

### Plex (`docker/edge/`)
1. **Plex NFS mount is read-only (`ro`).** Deleting media inside Plex will always fail — delete via Radarr/Sonarr instead.
2. **Never run two copies of Plex at once** (Plex moved permanently from `docker-01` to `edge-01`).

### Frigate NVR (`docker/frigate/`)
1. **NEVER commit real RTSP/RTSPS stream codes!** Codes live in 1Password `docker/frigate` (`FRIGATE_STREAM_*`) and are injected as `"{FRIGATE_STREAM_*}"`. CI rejects hardcoded codes.
2. **Image tag + `version:` in `config/frigate.yml` MUST move together**, and defaults like `detect.enabled: true` must be explicit (migrations are skipped when `version:` matches!).
3. **Keep performance/GPU invariants:**
   - `device: GPU` (never `AUTO`, which silently falls back to CPU)
   - Explicit `labelmap_path` (without it classes shift by 1 and people detect as "bicycle")
   - `preset-vaapi` + `preset-record-generic-audio-copy` + `OPENCV_FOR_THREADS_NUM=1`
   - `live.streams` lists `_hq` first on multi-stream cameras (else blurry live view)
   - `shm_size: 200mb` (check `docker exec frigate df -m /dev/shm` when adding a camera)
   - Keep `config` mounted as directory `./config:/config-src` (never single-file bind).
4. **Offline cameras:** Give explicit `detect` width/height (e.g., `frigate_indoor`), or set `enabled: false` while offline for long periods so Frigate stops error-spamming and `canary` ignores it.

## 4. Common Procedures

### A. Diagnosing "Seerr Requests Aren't Reaching Radarr/Sonarr"
1. Check `request-gateway` logs on `docker-01` for `405` refusals:
   `ssh -i ~/.ssh/truenas root@192.168.99.41 'docker logs --tail 60 request-gateway'`
2. Verify `seerr` and `radarr`/`sonarr` canary checks pass (`docker exec canary python -m canary verify --timeout 0`).
3. Verify `edge-01` can reach `192.168.99.41:8444` (check UniFi IPS events if recently blocked).

### B. Diagnosing "Downloads Stuck / `*arr` Can't Reach Download Client"
1. Check `canary` checks `sonarr/download clients`, `radarr/download clients`, `qbittorrent/vpn`, `qbittorrent/peers`, `sabnzbd/api`.
2. Check `gluetun` logs on `docker-01`: `ssh -i ~/.ssh/truenas root@192.168.99.41 'docker logs --tail 60 gluetun'`.
3. Check NFS mount `/mnt/hdd-pool/media` on `nas` and `docker-01` (`arr_storage` fails if root folders are unreachable).

### C. Adding, Disabling, or Fixing a Frigate Camera
1. Store new stream codes in 1Password `docker/frigate` (only when user asks), add `FRIGATE_STREAM_<NAME>=op://docker/frigate/FRIGATE_STREAM_<NAME>` to `docker/frigate/.env.tpl`, pass through in `docker/frigate/docker-compose.yaml` `environment:`.
2. Add go2rtc `rtspx://` streams + camera block in `docker/frigate/config/frigate.yml` with explicit `detect` size (3 fps), `live.streams` (`_hq` first), and verify `/dev/shm` budget.
3. Validate with `--validate-config` (see `renovate-and-upgrades` Section 3) before opening PR.
4. For a camera going offline temporarily: set `enabled: false` on that camera in `config/frigate.yml` (CI and `canary` respect `enabled: false`).

## 5. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
# After live deploy (when requested):
ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec canary python -m canary verify --timeout 0'
ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec frigate df -m /dev/shm'   # when changing Frigate cameras
```

## 6. Stop & Escalate Triggers

STOP and escalate if:
- `qbittorrent/vpn` fails (potential home-IP leak — stop qBittorrent / fix `gluetun` before downloading anything).
- A Frigate config edit fails `--validate-config` or `device: GPU` stops detecting OpenVINO GPU (check Intel Arc A310 `/dev/dri` on `docker-01`).
- `request-gateway` changes would allow `DELETE`, bulk edits, or arbitrary query parameters from `edge-01`.
