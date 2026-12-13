# TrueNAS (VM 101) -> NixOS `nas-home` (VM 105) Cutover Plan & Client Inventory

**Goal:** Migrate storage from TrueNAS SCALE (`VM 101`, `192.168.99.10`) to NixOS 26.11 (`VM 105`, `nas-home.calzone.zone`, `192.168.99.10`) with **~3–5 minutes total downtime**, **zero client path/config breakage** via AdGuard DNS alias (`truenas.calzone.zone -> nas-home.calzone.zone`), and **2-minute instant rollback** to TrueNAS VM 101.

---

## 1. Complete Discovered NAS Client Inventory

Every client discovered across TrueNAS live sockets, Samba/Syncthing logs, Proxmox `storage.cfg`, AdGuard Home DNS, and `~/development/github/homelab-docker`:

### A. NFS Clients (Server VLAN `192.168.99.0/24` + Proxmox Mgmt `192.168.10.0/24`)

| Client Host | IP | Current Target Used | Mounts / Stacks | Action at Cutover | Optional Later Cleanup |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`pve-01`** (Proxmox VE) | `192.168.99.210` (mgmt `192.168.10.10`) | `192.168.99.10` (`/etc/pve/storage.cfg`) | `/mnt/hdd-pool/backups/proxmox` (NFSv4, nightly `vzdump` 21:00) | Temporarily disable & unmount (`pvesm set truenas --disable 1 && umount /mnt/pve/truenas`), then re-enable after swap | Optionally rename storage/update server to `nas-home.calzone.zone` |
| **`docker-01`** (9 of 23 stacks) | `192.168.99.41` | `truenas.calzone.zone` (NFSv4.2, `nconnect=4`) | `audiobookshelf`, `mediaserver`, `torrent`, `grimmory` (`/mnt/hdd-pool/media` + `/media/ebooks`); `immich` (`/mnt/ssd-pool/photos`); `frigate` (`/mnt/ssd-pool/frigate`); `paperless` (`/mnt/ssd-pool/apps/paperless` + `consume`); `minio` (`/mnt/hdd-pool/apps/minio`); `backup`/Backrest (`/mnt/hdd-pool/backups/docker01`) | **Keep VM `102` and the other 14 non-NFS stacks online!** Gracefully stop (`docker compose down`) only these 9 stacks so Docker cleanly unmounts NFSv4.2, then `docker compose up -d` after swap | Gradually replace `addr=truenas.calzone.zone` → `addr=nas-home.calzone.zone` in `homelab-docker/*/docker-compose.yaml` |
| **`homeassistant`** | `192.168.99.204` | `192.168.99.10` or `truenas.calzone.zone` (NFS) | `/mnt/hdd-pool/backups/homeassistant` (+ hosts NUT UPS `rack-ups:3493`) | Reconnects via `.10` / DNS alias; verify HA Storage Network mount after cutover (reload mount in HA UI if stale) | Update HA Network Storage host to `nas-home.calzone.zone` |

### B. SMB Clients (Workstation LAN `192.168.1.0/24` + Tailscale)

| Client / Device | Subnet / Peer | Share(s) | User / UID | Action at Cutover | Optional Later Cleanup |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`LVanDinhPC` / `lananh-pc`** (Veeam) | `192.168.1.0/24` / Tailscale | `\\truenas\veeam` (nightly 00:30) | `veeam` (`3000:3000`) | **Zero changes required** (`192.168.99.10`, NetBIOS `TRUENAS`, DNS alias, same password in `secrets/nas-home.yaml`) | Point Veeam repo to `\\nas-home.calzone.zone\veeam` |
| **`zach-mbp` / `zach-pc`** (macOS / Windows) | `192.168.1.75` (`192.168.1.0/24`) / Tailscale | `nas-data`, `consume` | `zbardwell` (`3001:3001` / `1000:1000`) | **Zero changes required** (`vfs_fruit` macOS support + `192.168.1.0/24` allowed in nftables) | Update saved Finder/Explorer bookmarks to `smb://nas-home.calzone.zone` |

### C. Outbound / App Peers

| Peer / Target | Endpoint | Service | Action |
| :--- | :--- | :--- | :--- |
| **Offsite `nas-01` (ChaMe NAS)** | `http://100.126.242.19:9000/` (Tailscale) | Daily `rclone` S3 sync (`00:00` SSD, `02:00` HDD) | Handled natively by `rclone-sync-{ssd,hdd}-chame.timer` once Tailscale is up on `nas-home` |
| **Backblaze B2** | `truenas-backup-zb120523` | Weekly Sun `rclone` sync (`01:00` SSD, `03:00` HDD) | Handled natively by `rclone-sync-{ssd,hdd}-b2.timer` (**verify job #6 is not running before cutover!**) |
| **Handhelds (`Thor-droiddeck` `192.168.1.189`, `muos`, `RG CUBE`)** | Syncthing (`20910`/`20978`/`20979`) | Retro gaming saves (`ra-saves`, `ra-states`, `wenilla-rogue`, `droiddeck`) | **Move Syncthing to `docker-01` BEFORE cutover** (see Pre-Cutover Phase B below) |
| **Scrutiny Web UI** | Currently TrueNAS `:31054`/`:31055` | SMART disk dashboard | **Deploy `scrutiny-web` on `docker-01` BEFORE cutover**, then update `homelab.storage.scrutiny.apiEndpoint` on `nas-home` |
| **Grafana / Prometheus / Loki (`docker-01`)** | `192.168.99.41:1514` (Loki syslog), scrapes `:9100`, `:9134`, `:9633` | Logs & metrics | Syslog forwarding already enabled in `nas-home`; add Prometheus scrape jobs below |

---

## 2. DNS Cutover Design (AdGuard Home — LXC `100` at `192.168.99.5`)

Currently `/opt/AdGuardHome/AdGuardHome.yaml` has:
```yaml
- domain: truenas.calzone.zone
  answer: 192.168.99.10
  enabled: true
```

Update to (via AdGuard UI → **Filters → DNS rewrites** or API):
```yaml
- domain: nas-home.calzone.zone
  answer: 192.168.99.10
  enabled: true
- domain: truenas.calzone.zone
  answer: nas-home.calzone.zone
  enabled: true
```

> [!TIP]
> You can make this DNS change **even before Phase 2 cutover**! Because `nas-home.calzone.zone` points to `192.168.99.10` and `truenas.calzone.zone` aliases to `nas-home.calzone.zone`, both names resolve to `192.168.99.10` before, during, and after cutover—so every client continues working seamlessly while you migrate configs to `nas-home.calzone.zone` at your own pace.

---

## 3. Phased Minimal-Downtime Cutover Procedure

### Phase 1: Zero-Downtime Pre-Staging (Being Automated Now — TrueNAS Stays 100% Online)
1. Provision `nas-home` (`VM 105`) via OpenTofu with `enable_nas_home = true`, `nas_home_attach_hba = false` (**4 GiB RAM**, temporary IP **`192.168.99.19`**, **no HBA**, `on_boot = false`).
2. Partition `/dev/sda` (50G) with `disko` layout, install NixOS 26.11 (`flake#nas-home` with `isStaging = true`), generate `nas-home`'s persistent SSH/age host key, add `&nas_home` to `.sops.yaml`, and sync `secrets/nas-home.yaml`.
3. Detach ISO, enable QEMU guest agent, boot into staged `nas-home` (`192.168.99.19`), and verify OpenZFS 2.4.5, `mpt3sas`, SOPS decryption, `rclone.conf` rendering, NUT `upsc`, Prometheus `node_exporter`, and syslog forwarding to `192.168.99.41:1514`.

### Phase 1B: Your Pre-Cutover Prep (Still Zero Downtime!)
Complete these at your convenience while TrueNAS VM 101 stays live:

1. **Populate production secrets** (and back up `~/.config/sops/age/keys.txt` to 1Password!):
   ```bash
   cd ~/development/grutamu/homelab-iac
   make sops-edit-nas-home
   ```
   Fill in real values for: `discord_webhook_url`, `smb_veeam_password`, `smb_zbardwell_password`, `nut_observer_password`, `chame_s3_access_key`, `chame_s3_secret_key`, `b2_account`, `b2_key`.
   Deploy to staged `nas-home` and test Discord + `rclone lsd` dry-run:
   ```bash
   make deploy-nas-home-staging
   ssh admin@192.168.99.19 'sudo homelab-notify info "Staging Check" "nas-home Discord alerts live!"'
   ```
2. **Authenticate Tailscale on staged `nas-home`:**
   ```bash
   ssh admin@192.168.99.19 'sudo tailscale up --hostname=nas-home'
   ```
   Verify `rclone` can reach offsite `nas-01` (`100.126.242.19:9000`) and Backblaze B2 read-only:
   ```bash
   ssh admin@192.168.99.19 'sudo rclone --config /run/secrets/rendered/rclone.conf lsd chame:truenas && sudo rclone --config /run/secrets/rendered/rclone.conf lsd b2:truenas-backup-zb120523'
   ```
3. **Move `syncthing` & `scrutiny-web` to `docker-01` (`~/development/github/homelab-docker`):**
   - **Syncthing:** Stop `syncthing` app on TrueNAS, copy `/mnt/ssd-pool/apps/syncthing` (only 28 MiB!) to `/docker-data/syncthing` on `docker-01` (or mount `/mnt/ssd-pool/apps/syncthing` over NFS—we already added that export for `192.168.99.41` in `shares.nix`!), preserve the device ID (`config/cert.pem`, `key.pem`, `config.xml`), and bring up Syncthing on `docker-01` (`22000/tcp`, `22000/udp`, Traefik route `syncthing.calzone.zone`). Your handhelds reconnect automatically by Syncthing Device ID!
   - **Scrutiny Web:** Add a `scrutiny` stack (`ghcr.io/analogj/scrutiny:v0.8.1-web` + InfluxDB) on `docker-01` (e.g. port `8080` or Traefik `scrutiny.calzone.zone`), and update `homelab.storage.scrutiny.apiEndpoint` in `nix/hosts/nas-home/default.nix` if using a non-8080 port.
4. **Update AdGuard Home DNS** (`192.168.99.5`): add `nas-home.calzone.zone -> 192.168.99.10` and rewrite `truenas.calzone.zone -> nas-home.calzone.zone`.
5. **Pre-build production NixOS generation on `nas-home` BEFORE stopping TrueNAS (eliminates build wait during downtime!):**
   - Change `isStaging = false;` in `nix/hosts/nas-home/default.nix`.
   - Sync to staged `nas-home` (`192.168.99.19`) and run **`nixos-rebuild boot`** (NOT `switch`—so it stays on `.19` until reboot!):
     ```bash
     rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
       ./ root@192.168.99.19:/etc/nixos-flake/
     ssh root@192.168.99.19 'nixos-rebuild boot --flake /etc/nixos-flake#nas-home'
     ```

---

### Phase 2: Actual Cutover Window (~3–5 Minutes Downtime)

> [!WARNING]
> Before starting Phase 2, verify no Cloud Sync / Backblaze B2 job (`midclt call core.get_jobs '[["state","=","RUNNING"]]'`) or Proxmox `vzdump` (runs at `21:00`) or Veeam backup (runs at `00:30`) is active!

1. **Gracefully stop ONLY the 9 NFS-backed stacks on `docker-01` and unmount Proxmox NFS (~30s):**
   *(All other 14 stacks on `docker-01`—Traefik, Pocket-ID, Grafana/Prometheus/Loki, Mealie, NetBox, Portainer, etc.—stay online with zero downtime.)*
   ```bash
   # On docker-01: cleanly stop containers & release Docker NFSv4.2 volume mounts
   ssh docker01 '
     set -euo pipefail
     for stack in frigate torrent mediaserver audiobookshelf grimmory immich paperless minio backup; do
       (cd "/opt/homelab-docker/$stack" 2>/dev/null || cd "$HOME/homelab-docker/$stack") && docker compose down
     done
     # Confirm zero remaining NFS mounts on docker-01
     mount -t nfs,nfs4 || true
   '

   # On pve-01: cleanly disable & unmount Proxmox NFS backup storage
   ssh pve01 'pvesm set truenas --disable 1 && umount /mnt/pve/truenas'
   ```
2. **Gracefully shut down TrueNAS VM `101` and preserve for rollback (~30s):**
   ```bash
   ssh pve01 'qm shutdown 101 && qm set 101 --onboot 0'
   # Wait until `qm status 101` shows `status: stopped`
   ```
3. **Power off staged `nas-home` VM `105`, attach HBA + 16 GiB RAM via OpenTofu, and boot into production (~60s):**
   ```bash
   ssh pve01 'qm shutdown 105'
   # Wait until `qm status 105` shows `status: stopped`
   cd ~/development/grutamu/homelab-iac
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=enable_nas_home=true -var=nas_home_attach_hba=true -var=nas_home_attach_iso=false -var=nas_home_agent_enabled=true'
   ```
4. **First-boot ZFS import & ACL transition on `nas-home` (`192.168.99.10`) (~60s):**
   ```bash
   ssh root@192.168.99.10 '
     set -euo pipefail
     # Import existing pools WITHOUT running zpool upgrade (preserves TrueNAS rollback!)
     zpool import -f -d /dev/disk/by-partuuid hdd-pool || true
     zpool import -f -d /dev/disk/by-partuuid ssd-pool || true
     zpool status -x

     # Preserve TrueNAS altroot=/mnt paths permanently
     zfs set mountpoint=/mnt/hdd-pool hdd-pool
     zfs set mountpoint=/mnt/ssd-pool ssd-pool
     zfs mount -a

     # Transition the 2 NFSv4-ACL datasets to standard POSIX for upstream Samba
     zfs set acltype=posix aclmode=discard aclinherit=discard ssd-pool/nas-data
     zfs set acltype=posix aclmode=discard aclinherit=discard hdd-pool/backups/veeam

     # Restart shares cleanly now that pools are mounted
     systemctl restart nfs-server.service samba-sync-passwords.service samba-smbd.service
     exportfs -v
   '
   ```
5. **Bring NFS clients back online cleanly (~30s):**
   ```bash
   # Re-enable Proxmox NFS storage
   ssh pve01 'pvesm set truenas --disable 0 && pvesm status'

   # Start the 9 NFS-backed stacks on docker-01 (fresh NFSv4.2 nconnect=4 sessions)
   ssh docker01 '
     set -euo pipefail
     for stack in minio paperless immich mediaserver audiobookshelf grimmory torrent frigate backup; do
       (cd "/opt/homelab-docker/$stack" 2>/dev/null || cd "$HOME/homelab-docker/$stack") && docker compose up -d
     done
   '
   ```
6. **Post-cutover verification checklist:**
   - [ ] `pve01`: `pvesm status` shows `truenas` NFS `active`.
   - [ ] `docker-01`: all 9 NFS-backed stacks (`immich`, `frigate`, `paperless`, `mediaserver`, `audiobookshelf`, `minio`, `torrent`, `grimmory`, `backup`) healthy.
   - [ ] `homeassistant` (`192.168.99.204`): verify backup NFS mount in HA Settings → System → Storage (reload if needed).
   - [ ] SMB from macOS/Windows: test `nas-data` (`zbardwell`), `consume` (`zbardwell`), and `veeam` (`veeam` manual quick check).
   - [ ] `nas-home`: `systemctl --failed` shows `0`, `upsc rack-ups@192.168.99.204:3493` returns `OL`, `sanoid --cron --verbose` succeeds, `rclone sync --dry-run` against `chame:` and `b2:` shows expected minimal diff.
   - [ ] **Do NOT run `zpool upgrade`** for 1–2 weeks of burn-in.

---

### Instant 2-Minute Rollback (If Anything Goes Wrong)
As long as `zpool upgrade` has not been run:
1. Gracefully stop the 9 NFS stacks on `docker-01` (`docker compose down`) and disable Proxmox NFS (`pvesm set truenas --disable 1 && umount /mnt/pve/truenas`).
2. `ssh root@192.168.99.10 'zpool export hdd-pool ssd-pool && poweroff'`
3. Flip `nas_home_attach_hba = false` in OpenTofu (`tofu apply`), re-enable TrueNAS (`ssh pve01 'qm set 101 --onboot 1 && qm start 101'`), then re-enable `pvesm set truenas --disable 0` and bring the 9 stacks back up (`docker compose up -d`).

---

## 4. Monitoring & Logging Integration (`homelab-docker`)

### Loki Syslog (Already Enabled on `nas-home`)
`nas-home` forwards journal/syslog via `rsyslogd` UDP to `192.168.99.41:1514`. Verify in Grafana Explore:
```logql
{job="syslog", host="nas-home"}
```

### Prometheus Scrape Config (`~/development/github/homelab-docker/monitoring/prometheus/prometheus.yaml`)
Add these jobs after cutover (matching your `host:` label convention so `device` labels on disk/NIC metrics aren't shadowed):
```yaml
  - job_name: 'nas-home-node'
    scrape_interval: 15s
    static_configs:
      - targets: ['192.168.99.10:9100']
        labels:
          host: nas-home

  - job_name: 'nas-home-zfs'
    scrape_interval: 30s
    static_configs:
      - targets: ['192.168.99.10:9134']
        labels:
          host: nas-home

  - job_name: 'nas-home-smartctl'
    scrape_interval: 60s
    static_configs:
      - targets: ['192.168.99.10:9633']
        labels:
          host: nas-home
```
