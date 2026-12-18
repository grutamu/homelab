# Ubuntu `docker01` (VM 102) -> NixOS `docker-01` (VM 106) Cutover Plan

**Goal:** Rebuild the Docker host as declarative NixOS (`nix/hosts/docker-01`, `tofu/docker-01.tf`) with **~10–15 minutes of downtime** and a **2–3 minute rollback** to the untouched Ubuntu VM. This is the same staging → short cutover → instant rollback pattern used for nas-home.

| | Before | After |
| :--- | :--- | :--- |
| VM | 102 `docker-01`, i440fx, one 250 GiB disk | **106** `docker-01`, q35 + PCIe, `scsi0` 100 GiB (OS, Nix store, `/var/lib/docker`) + `scsi1` 150 GiB (`/docker-data`) |
| OS hostname | `docker01` | **`docker-01`** (Tailscale MagicDNS name follows; Loki `host` label changed by homelab-docker#379) |
| Unchanged | | IP `192.168.99.41`, DNS `docker-01.calzone.zone`, **SSH host keys** (carried over), **Tailscale node** (`100.79.25.97`, Tailscale SSH), Backrest instance `docker01`, runner name/label `docker01`, NFS export `backups/docker01`, every Compose stack and `op://` secret |
| GPU | raw `hostpci0: 0000:3f:00.0` on VM 102 | PCI mapping `intel-arc-a310` (`pcie=1`), i915 + GuC/HuC firmware, render GID pinned to **993** |
| Host services | none managed | native `node_exporter` (replaces the container), NUT client (new), nftables (Connect `:7070/:7071` no longer reachable from the LAN), Docker log rotation + weekly prune, zram + 8 GiB swapfile, Discord `OnFailure` alerts |
| Retired | `jobtracker` stack, `/root/push-to-3ds.sh`, `/root/intel-arc-monitor`, `/root/ARC-Firmware-Tool`, `/home/zach` | not migrated |

---

## 1. Rules that keep this safe

These services cannot run on two hosts at once. **Staging never starts a homelab-docker stack, and a rollback always stops docker-01's containers before Ubuntu starts its own.**

| Singleton | What breaks if two copies run |
| :--- | :--- |
| Syncthing | Same device ID on two hosts: handhelds flap between them, conflicting copies |
| cloudflared (`infra`) | Second connector on the same tunnel: public hostnames and MCP traffic split between hosts |
| github-runner | Same runner registration: jobs land on either host |
| Frigate | Both record the same cameras into `ssd-pool/frigate` |
| Backrest | Two schedulers on one restic repo and instance ID |
| Plex, *arr, SABnzbd, qBittorrent, recyclarr, maintainerr | Duplicate grabs, imports, deletes and API writes; same Plex server identity on plex.tv |
| Tailscale state | Same node key on two machines |
| alertmanager-discord, adguard-sync | Duplicate alerts / competing AdGuard rewrites |

Proxmox enforces one guard for you: VM 102 cannot start while VM 106 holds the GPU, and vice versa.

> [!CAUTION]
> **docker01 also carries the tools you operate it with.** While it is down (rehearsal, cutover, rollback):
> - **Claude sessions routed through `cliproxyapi` lose their model connection.** An agent driving the steps stops mid-command (this happened in the 2026-12-13 GPU rehearsal). Run downtime steps as one unattended script with its own automatic restore and log, or from a session that does not use cliproxy.
> - **The homelab-portal MCP tools** (Proxmox, Grafana, UniFi, AdGuard, …) go dark with `cf-tunnel` and `mcp-servers`.
> - **Pocket-ID SSO is down**, so the Proxmox UI needs `root@pam`. `ssh pve01` keeps working (file key).
> - Grafana, Alertmanager and Loki are down too, so expect a metrics/log gap and no alerts.

---

## 2. What moves and how

| Item | Size | Method | When |
| :--- | :--- | :--- | :--- |
| `/docker-data/*` | 22 GiB | `rsync -aHAX --numeric-ids` (online pre-seed, final delta with stacks stopped) | Phase 1C + Phase 2 |
| Named volumes `monitoring_prometheus-data`, `monitoring_loki-data`, `immich_model-cache`, `1password_data`, `portainer_data` (external) | 6.7 GiB / 851 MiB / 3.0 GiB / 6 MiB / 4 MiB | Pre-created with compose labels, then rsync of `_data` | Phase 1C + Phase 2 |
| `monitoring_alloy-data` | 1 MiB | **Not copied**: its journal cursor and container positions belong to the old machine | — |
| 10 NFS volumes | on nas-home | Recreated by compose from the same `driver_opts` | Phase 2 |
| `/root/homelab-docker` + gitignored runtime files (`traefik/config/acme.json`, `.deployed-sha`, `*/.env`, `frigate/config` runtime state) | 17 MiB | rsync, excluding `1password/1password-credentials.json` (sops) and `jobtracker/` | Phase 1C + Phase 2 |
| 1Password Connect credentials + `OP_CONNECT_TOKEN`, GitHub deploy key, Discord webhook, NUT password | | `secrets/docker-01.yaml` (sops, already populated) | Install |
| SSH host keys (ed25519 = sops age identity `&docker_01`, rsa, ecdsa) | | Copied into `/mnt/etc/ssh` before `nixos-install` | Install |
| `/var/lib/tailscale` | | rsync after `tailscaled` stops on Ubuntu | Phase 2 |
| `proxy` network | | Recreated **with `--subnet 172.19.0.0/16`**: cliproxyapi's `trusted-proxies` (in `/docker-data/cliproxyapi`) is that subnet | Phase 2 |
| `mcp-servers` network (`172.30.100.0/24`) | | Created by the `infra` stack as before (fixed subnet in compose) | Phase 2 |
| Images (~32 GiB in use) | | `docker pull` of every image Ubuntu runs; the 4 locally built images (`paperless`, `backup`, `adguard-sync`, `github-runner`) pre-built | Phase 1C |

---

## 3. Phase 0 — Prep (zero downtime)

- [x] **homelab-docker#379 merged** (2026-12-13): removes the `node-exporter` container, changes the Alloy `host` label to `docker-01`, and makes the `deploy.sh` shebang `#!/usr/bin/env bash`. Its deploy was verified as a no-op on Ubuntu. Compose left the orphaned `node-exporter` running and `up{job="node-exporter"}` stayed 1. On the new host, Prometheus scrapes the native exporter through the same `node-exporter:host-gateway:9100` alias, so labels and dashboards are unchanged.
- [x] `secrets/docker-01.yaml` populated (5 secrets, recipients: admin workstation + `&docker_01`).
- [x] **GPU mapping created** (2026-12-13; non-disruptive, VM 102 keeps its raw `hostpci0`). The `tofu@pve` role has `Mapping.Use` but not `Mapping.Modify`, so this is manual like `sas3416-hba`. `pvesh get /cluster/mapping/pci --check-node pve-01` reports no errors, and `tofu@pve!iac` holds `Mapping.Use` on `/mapping/pci/intel-arc-a310`.
  ```bash
  ssh pve01 'pvesh create /cluster/mapping/pci --id intel-arc-a310 \
      --description "Sparkle Intel Arc A310 for docker-01 (VM 106)" \
      --map node=pve-01,path=0000:3f:00.0,id=8086:56a6,subsystem-id=172f:4019,iommugroup=20 \
    && cat /etc/pve/mapping/pci.cfg'
  ```
- [x] **vzdump kept off the staging VM** (2026-12-13). The 21:00 job backs up every guest except those excluded; the pre-change copy is `pve01:/root/jobs.cfg.before-docker01-phase0`.
  ```bash
  ssh pve01 'pvesh set /cluster/backup/backup-c2a1f609-f386 --exclude 101,106'
  ```
- [x] **Baselines recorded** (2026-12-13T16:40Z) in `~/docker01-before.txt`: every container with its image ID, network subnets, NFS mounts and Prometheus targets. The values the cutover must preserve are now asserted by `make test-docker-01`:

  | Baseline | Value |
  | :--- | :--- |
  | Running containers | 62 (26 compose projects incl. `jobtracker`, `github-runner`) |
  | `proxy` / `mcp-servers` subnets | `172.19.0.0/16` / `172.30.100.0/24` |
  | Plex `machineIdentifier` | `ab89139b5031c29fa8676e95e53d77faae7d0014` (server 1.43.6) |
  | Syncthing device ID | `VRBCD3V-CMVEJG5-I2DTPVG-ECMBTU3-IRVDPO5-2C4JTPD-67TD3WD-CISBRQ2` |
  | Frigate OpenVINO detector (`ov`) | 9.21 ms inference (GPU); expect the same order after cutover |
  | Prometheus | 37 targets up; `gpu-host-llama` down by design (QEngine active) |
  | Tailscale | `docker01` / `100.79.25.97` (becomes `docker-01`, same IP) |

---

## 4. Phase 1 — Build and verify the staged VM (Ubuntu untouched)

### 1A. Provision and install

1. Create VM 106 in staging mode (6 GiB RAM, no GPU, `on_boot = false`, ISO attached). The plan must show exactly `1 to add`:
   ```bash
   cd ~/development/grutamu/homelab-iac
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=enable_docker_01=true'
   ```
2. Give the installer root SSH headlessly, the way nas-home and nas-test were installed: no console, no password. The script types `sudo su` plus a serial-port root shell over pve-01's QMP socket, then installs `~/.ssh/truenas.pub` over the serial socket. VLAN 99 hands the installer a DHCP lease (.200–.254):
   ```bash
   ./scripts/bootstrap-installer-ssh.sh 106         # prints INSTALLER_IP=192.168.99.2xx
   IP=192.168.99.2xx                                 # the address it printed
   ```
3. From the workstation, partition with the flake's pinned disko, carry over docker01's SSH host keys, and install. The installer uses a throwaway host key, so keep it out of `known_hosts`. The store remount and `TMPDIR` are what the nas installs needed to fit the build:
   ```bash
   SSHI="ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o IdentityAgent=none -i $HOME/.ssh/truenas"
   inst() { ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o IdentityAgent=none -i ~/.ssh/truenas "root@$IP" "$@"; }
   rsync -a --exclude=.terraform --exclude=.git -e "$SSHI" ./ "root@$IP:/tmp/homelab-iac/"
   inst 'mount -o remount,size=4G /nix/.rw-store'
   inst 'nix --extra-experimental-features "nix-command flakes" run --inputs-from /tmp/homelab-iac disko -- \
       --mode destroy,format,mount --yes-wipe-all-disks --flake /tmp/homelab-iac#docker-01'

   # Host keys = sops age identity &docker_01 (age1apdj27ud...). Streamed, never written locally.
   ssh docker01 'tar -C /etc/ssh -cf - ssh_host_ed25519_key ssh_host_ed25519_key.pub \
       ssh_host_rsa_key ssh_host_rsa_key.pub ssh_host_ecdsa_key ssh_host_ecdsa_key.pub' \
     | inst 'install -d -m 0755 /mnt/etc/ssh && tar -C /mnt/etc/ssh -xpf - \
         && ssh-keygen -lf /mnt/etc/ssh/ssh_host_ed25519_key.pub'
   # expect: SHA256:PncHwUfU6KVzrJQY/o4k9S8PBk2ygvTqQ4lOsdmUhEA

   inst 'mkdir -p /mnt/tmp && TMPDIR=/mnt/tmp nixos-install --no-root-passwd --flake /tmp/homelab-iac#docker-01 && poweroff'
   ```
4. Detach the ISO and enable the guest agent (tofu starts the VM again):
   ```bash
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=enable_docker_01=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true'
   ```
   > From here on, every tofu command for this VM carries those `-var`s (or put them in `tofu/terraform.tfvars`).

### 1B. Verify the host

```bash
make test-docker-01-staging                     # add SEND_TEST_ALERT=1 to also post a Discord test message
```
The suite uses only throwaway containers, networks and volumes, and cleans up after itself. It checks:
- Host basics: identity, carried-over host key, failed units, split disks, and that Docker requires `/docker-data`.
- Secrets: sops-nix secrets, credential file modes, and the `OP_CONNECT_*` login-shell env.
- GitHub: the deploy key works both on the host and inside a container with `/root/.ssh:ro` (the runner's view).
- Docker: overlay2 (no containerd snapshotter), json-file logs, live-restore, compose and buildx.
- Networking: networkd leaves veths alone; containers reach `host-gateway:9100`; host-network ports are blocked from the LAN.
- NFS: an NFSv4.2 `nconnect=4` volume from nas-home that `node_exporter` can `statfs()`.
- Other host services: NUT in dry-run, alert wiring, and `tailscaled` running.

Optional 1Password Connect smoke test, run after the repo is pre-seeded in 1C. Connect is stateless toward 1Password.com, so running a second instance briefly is fine:
```bash
ssh root@192.168.99.49 'cd /root/homelab-docker && docker compose -f 1password/docker-compose.yaml up -d \
  && sleep 5 && bash -lc "op run --env-file=/root/homelab-docker/backup/.env.tpl -- sh -c '\''test -n \"\$RESTIC_PASSWORD\" && echo op-run-ok'\''" && docker compose -f 1password/docker-compose.yaml down'
```

### 1C. Pre-seed data and images (online, repeatable)

1. A temporary migration key from docker-01 to Ubuntu root. Ubuntu's root `authorized_keys` is empty, and today's root access is Tailscale SSH. The key lives outside `/root/.ssh` because the github-runner container bind-mounts that directory:
   ```bash
   ssh root@192.168.99.49 'ssh-keygen -q -t ed25519 -N "" -C docker-01-migration -f /root/migration_ed25519'
   PUB=$(ssh root@192.168.99.49 cat /root/migration_ed25519.pub)
   ssh docker01 "echo 'from=\"192.168.99.49,192.168.99.41\",restrict $PUB' >> /root/.ssh/authorized_keys"
   ```
2. On docker-01, save the sync steps as a script so Phase 2 runs exactly the same thing:
   ```bash
   ssh root@192.168.99.49 'cat > /root/sync-from-docker01.sh' <<'SH'
   #!/usr/bin/env bash
   # Pull docker01 (Ubuntu, 192.168.99.41) state onto docker-01. Safe to re-run;
   # only the run with stacks stopped (Phase 2) yields consistent databases.
   # Pass ALLOW_VANISHED=1 for online pre-seeds so live WAL/temp churn (rsync exit 24)
   # does not abort the script; Phase 2 leaves it 0 to verify quiescence.
   set -euo pipefail
   RSH="ssh -i /root/migration_ed25519 -o StrictHostKeyChecking=accept-new"
   UB=root@192.168.99.41
   run_rsync() {
     local rc=0
     rsync "$@" || rc=$?
     [[ $rc -eq 24 && "${ALLOW_VANISHED:-0}" == "1" ]] && return 0
     return "$rc"
   }
   run_rsync -aHAX --numeric-ids --delete --info=stats1 -e "$RSH" $UB:/docker-data/ /docker-data/
   run_rsync -aHAX --numeric-ids --delete -e "$RSH" \
     --exclude=/1password/1password-credentials.json --exclude=/jobtracker/ \
     $UB:/root/homelab-docker/ /root/homelab-docker/
   for spec in monitoring/prometheus-data monitoring/loki-data immich/model-cache 1password/data; do
     p=${spec%%/*} v=${spec#*/}
     docker volume inspect "${p}_${v}" >/dev/null 2>&1 || docker volume create \
       --label "com.docker.compose.project=$p" --label "com.docker.compose.volume=$v" "${p}_${v}" >/dev/null
   done
   docker volume inspect portainer_data >/dev/null 2>&1 || docker volume create portainer_data >/dev/null
   for v in monitoring_prometheus-data monitoring_loki-data immich_model-cache 1password_data portainer_data; do
     run_rsync -aHAX --numeric-ids --delete -e "$RSH" $UB:/var/lib/docker/volumes/$v/_data/ /var/lib/docker/volumes/$v/_data/
   done
   SH
   ssh root@192.168.99.49 'chmod 700 /root/sync-from-docker01.sh && ALLOW_VANISHED=1 /root/sync-from-docker01.sh'
   ```
3. Pre-pull every image Ubuntu runs and pre-build the four local images, so the cutover doesn't wait on roughly 32 GiB of downloads:
   ```bash
   ssh root@192.168.99.49 'set -e
     ssh -i /root/migration_ed25519 root@192.168.99.41 "docker ps --format {{.Image}}" | sort -u | grep -v jobtracker \
       | while read -r img; do docker pull -q "$img" >/dev/null || echo "local build or archived: $img"; done
     # MinIO removed older community tags from quay.io; carry the image directly from Ubuntu
     ssh -i /root/migration_ed25519 root@192.168.99.41 "docker save quay.io/minio/minio:RELEASE.2025-04-22T22-12-26Z" | docker load
     for s in backup adguard-sync github-runner; do
       docker compose -f /root/homelab-docker/$s/docker-compose.yaml build -q
     done'
   ```

### 1D. Optional GPU rehearsal (~10 minutes of docker01 downtime)

**Result of the 2026-12-13 run (13:31–13:40).** The run was interrupted after VM 106 booted with the GPU, because the agent's model connection (cliproxyapi) went down with docker01; docker01 was restored by hand at 13:39 and VM 106 reverted to staging by OpenTofu at 13:43. VM 106's persistent journal (`journalctl -k -b -1` for that boot) still proves the kernel side:
- the A310 came up as a PCIe endpoint behind q35 (`0000:01:00.0`) and i915 bound it ("Found dg2/g11 (device ID 56a6)", DRM minor 1)
- firmware: DMC 2.8, GuC **70.83.0** (submission, SLPC and RC enabled), HuC 7.10.16 "authenticated for all workloads". Ubuntu runs GuC 70.36.0 and logs it as older than recommended.
- 256 MiB BAR ("Failed to resize BAR2 to 4096M"): identical on Ubuntu today, so not a regression
- render GID 993, no failed units

Not yet run: `vainfo`, OpenVINO device enumeration and the uid-1000/GID-993 open test inside containers. They are user-space only (the images bring their own drivers) and `make test-docker-01` covers them right after cutover, with fast rollback behind it. To run them beforehand, use an unattended script (see the caution in section 1).

This proves the q35/PCIe passthrough, i915 firmware and OpenVINO before cutover day. Ubuntu's containers restart by themselves when VM 102 boots again. **Do this before 1E.** Once the production generation is the default boot entry, every VM 106 restart lands on 192.168.99.41.
```bash
ssh pve01 'qm shutdown 102 --timeout 300 && qm shutdown 106 --timeout 120'
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
  'tofu -chdir=tofu apply -var=enable_docker_01=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true -var=docker_01_attach_gpu=true'
ssh root@192.168.99.49 'lspci -nnk -d 8086:56a6; dmesg | grep -iE "guc|huc"; vainfo --display drm --device /dev/dri/renderD128 | tail -n +4 | head; intel_gpu_top -L'
ssh root@192.168.99.49 'docker run --rm --device /dev/dri/renderD128 --entrypoint python3 \
  ghcr.io/blakeblackshear/frigate:0.18.4 -c "import openvino as ov; print(ov.Core().available_devices)"'   # expect GPU listed
# give the GPU back
ssh pve01 'qm shutdown 106 --timeout 120'
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
  'tofu -chdir=tofu apply -var=enable_docker_01=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true'
ssh pve01 'qm start 102'
```

### 1E. Pre-build the production generation

**The cutover script does this itself** (its prepare step, no downtime), verifies the build (address `.41`, UPS armed, hostname) and puts staging back as the next boot if it stops before the downtime. The steps below are only for a manual cutover.

1. The production config is the `docker-01` flake output (`docker-01-staging` is the same host with `homelab.docker01.staging = true`). Check both with `make eval-docker-01`.
2. Install it as the **next boot** entry. Use `boot`, not `switch`, so the VM stays on `.49` until the cutover reboot:
   ```bash
   rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
     ./ root@192.168.99.49:/etc/nixos-flake/
   ssh root@192.168.99.49 'nixos-rebuild boot --flake /etc/nixos-flake#docker-01'
   ```
   > After this step, any restart of VM 106 lands on 192.168.99.41 while Ubuntu still owns it. To undo it, switch to the newest staging generation (section 6E, step 2). Not `nixos-rebuild boot --rollback`: that picks the numerically previous generation, which is an older production build once prepare has run twice.

---

## 5. Phase 2 — Cutover (~10–15 minutes)

> [!WARNING]
> Pick a quiet window: not during Backrest (03:00 daily), vzdump (21:00), active Plex streams, or a large download or import. Run `/root/sync-from-docker01.sh` once more shortly beforehand to shrink the delta.

### Run it with the script

`scripts/docker-01-cutover.sh` runs this whole phase unattended, with gates and an automatic rollback. Start it from a plain terminal on the workstation (or tmux), **not from a Claude session**: cliproxyapi goes down with docker01. It uses file keys only (`~/.ssh/pve01`, `~/.ssh/truenas`, the sops age key), so there are no 1Password prompts. It runs under `caffeinate`.

```bash
make docker-01-preflight                        # read-only go/no-go checks
make docker-01-cutover DRY_RUN=1                # full rehearsal: real checks and remote scripts, no changes
make docker-01-cutover                          # the real thing; type 'cutover' when it asks
make docker-01-status                           # where things stand (read-only)
make docker-01-rollback                         # production back on VM 102 from any state; type 'rollback'
make docker-01-cutover ARGS=--allow-busy        # extra flags: --allow-busy, --force-window, --yes
```

- **Preflight** refuses to start:
  - inside the vzdump/Backrest windows or within 90 minutes of docker-01's weekly `docker system prune --all`, which would delete the pre-pulled images on an idle host. Override with `--force-window`.
  - while Plex is streaming or Backrest is running. Override with `--allow-busy`.
  - if a homelab-docker workflow is running, the OpenTofu state has drifted, or the cutover plan is anything other than one in-place update of VM 106.
- **Prepare** has no downtime:
  - installs a LAN rollback key on Ubuntu, so rollback doesn't depend on Tailscale.
  - syncs online and checks that every image is present.
  - installs and verifies the production generation as docker-01's next boot. If anything here fails, or you don't confirm, staging goes back as the next boot.
- **Cutover**: steps 1–6 below.
  - Every hard gate that fails rolls production back to VM 102 automatically: Ubuntu quiesced, a strict final sync, the plan re-checked before VM 102 goes off, docker-01 up on `.41` with the GPU, and the critical services healthy within 10 minutes.
  - Soft failures become warnings: a non-zero exit from deploy.sh, the runner, Tailscale, stragglers, NFS mounts, the verify suite. The hard gate covers only what you need to operate and fix the rest: 1Password Connect, Traefik/HTTPS, the tunnel, cliproxyapi, Pocket-ID.
- **Exit codes:** 0 done · 3 done with warnings · 1 stopped before any downtime · 4 failed during the downtime and rolled back · 5 needs attention · 130 interrupted. An interrupt rolls nothing back: run `status`, then `rollback`.
- **Logs** go to `~/docker01-cutover/<run>/output.log`, with plan and apply files next to them. Containers that were running on Ubuntu are recorded in `~/docker01-cutover/ubuntu-running.txt`.
- It reaches pve01 at `192.168.99.210`. From this workstation, `192.168.10.10` is reached across the UDM-Pro, whose IPS blocked a burst of SSH logins on 2026-12-13. Use `.210` for manual steps too.
- Tests:
  - `tests/cutover_sim.sh` drives the script through 46 fault-injection scenarios against a simulated pve01 and both hosts.
  - `tests/cutover_live.sh` runs its real functions and remote scripts against the real hosts without downtime. It reads production, and evaluates the downtime gates against production as it runs today. `--prepare` runs the real prepare steps on staging and reverts the boot entry. `--vm-cycle` power-cycles staging VM 106 and checks the OpenTofu plans in that state.

The manual sequence below is what the script does, kept as reference and for finishing by hand.

1. **Stop production on Ubuntu** (from docker-01 over the LAN, so stopping Ubuntu's `tailscaled` doesn't cut you off). Containers stopped by hand stay stopped if VM 102 ever boots again:
   ```bash
   ssh root@192.168.99.49
   RSH="ssh -i /root/migration_ed25519"; UB=root@192.168.99.41
   $RSH $UB 'set -e
     docker stop github_runner                      # no CI deploy can start mid-cutover
     cd /root/homelab-docker
     for s in $(./deploy.sh --list | tac); do docker compose -f "$s/docker-compose.yaml" stop; done
     docker ps -q | xargs -r docker stop            # orphans: node-exporter, jobtracker
     sleep 3; echo "NFS mounts left: $(mount -t nfs,nfs4 | wc -l)"   # expect 0
     systemctl stop tailscaled'
   ```
2. **Final delta and the Tailscale identity** (still on docker-01). Databases are quiescent now:
   ```bash
   systemctl stop tailscaled                        # staging copy is logged out anyway
   /root/sync-from-docker01.sh
   rsync -aHAX --numeric-ids --delete -e "$RSH" $UB:/var/lib/tailscale/ /var/lib/tailscale/
   exit
   ```
3. **Park Ubuntu, then promote docker-01.** It boots the pre-built production generation on `192.168.99.41`, with the GPU, 16 GiB, armed UPS, and Tailscale as `docker-01` at `100.79.25.97`:
   ```bash
   ssh pve01 'qm shutdown 102 --timeout 300 && qm set 102 --onboot 0 && qm shutdown 106 --timeout 120'
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=enable_docker_01=true -var=docker_01_attach_gpu=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true'
   ssh root@192.168.99.41 'hostname; tailscale ip -4; lspci -nnk -d 8086:56a6 | grep "in use"; systemctl --failed --no-legend'
   ```
4. **Bring the stacks up**, recreating `proxy` with its original subnet first:
   ```bash
   ssh root@192.168.99.41 'docker network inspect proxy >/dev/null 2>&1 || docker network create --subnet 172.19.0.0/16 proxy'
   ssh root@192.168.99.41 'bash -l -c "/root/homelab-docker/deploy.sh"'
   ssh root@192.168.99.41 'bash -l -c "cd /root/homelab-docker/github-runner && op run --env-file=.env.tpl -- docker compose up -d --build"'
   ```
5. **Verify:** run `make test-docker-01`, then work through the per-service checks in section 7. Keep VM 102 stopped (not deleted) for 1–2 weeks of burn-in.
6. **Same day:**
   - Move vzdump from the stopped VM 102 (250 GiB nightly for nothing) to docker-01: `ssh pve01 'pvesh set /cluster/backup/backup-c2a1f609-f386 --exclude 101,102'` *(done automatically by `docker-01-cutover.sh`)*.
   - Update `tofu/variables.tf` defaults for `docker-01` to match live production (`enable_docker_01 = true`, `docker_01_attach_iso = false`, `docker_01_attach_gpu = true`, `docker_01_agent_enabled = true`) and verify `make tofu-plan` reports `No changes` — matching `nas-home` so a bare `tofu apply` or `make tofu-apply-test` can never propose destroying VM 106. Merge `feat/docker-01` to `main` ahead of any other branch touching OpenTofu state.

---

## 6. Rollback

Rollback is cheap because VM 102's disk is never modified. Containers were stopped by hand, `tailscaled` was only stopped (not disabled), and the GPU is released as soon as VM 106 powers off.

**Use `make docker-01-rollback` first** (`DRY_RUN=1` to preview). It reads the live state instead of trusting a log, so it's safe from any point and safe to repeat. It does steps B.1–B.4, then:
- switches docker-01's next boot to the newest staging generation
- moves docker01's Tailscale state aside as `/var/lib/tailscale.parked-*`
- restores the vzdump exclusions

If it can't reach docker-01 (stopped mid-promotion, or hung), it parks VM 106 (off, onboot 0) and points you to 6E. The manual steps below do the same.

### A. During Phase 1 (zero impact)
Ubuntu is untouched. Destroy VM 106: `tofu ... apply -var=enable_docker_01=false`.

### B. Fast rollback (cutover window or early burn-in; discards docker-01's writes)
```bash
# 1. docker-01: stop everything and release the Tailscale identity
ssh root@192.168.99.41 'docker stop github_runner; docker ps -q | xargs -r docker stop; systemctl stop tailscaled'
# 2. Proxmox: park VM 106, give VM 102 back its GPU, address and autostart
ssh pve01 'qm shutdown 106 --timeout 120 && qm set 106 --onboot 0 && qm set 102 --onboot 1 && qm start 102'
# 3. Ubuntu (Tailscale SSH works again once tailscaled is up): redeploy, plus the two non-deploy.sh containers
ssh docker01 'bash -l -c "/root/homelab-docker/deploy.sh" && docker start node-exporter github_runner'
# 4. Reconcile OpenTofu so VM 106 stays parked (started=false keeps it off 192.168.99.41)
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
  'tofu -chdir=tofu apply -var=enable_docker_01=true -var=docker_01_attach_gpu=false -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true -var=docker_01_started=false'
ssh pve01 'pvesh set /cluster/backup/backup-c2a1f609-f386 --exclude 101,106'
```
- `node-exporter` survives as an orphan container on Ubuntu (#379 removed it from compose), hence the explicit `docker start`.
- If Ubuntu's `tailscaled` comes up `NeedsLogin` (docker-01 rotated the node key), run `tailscale up --ssh`.

### C. Rollback after burn-in, keeping docker-01's data
Everything after the cutover lives on docker-01's disks. Before step B, take a Backrest backup on docker-01 (backrest.calzone.zone → plan `backups` → Backup now). Its pre-backup hook dumps every Postgres DB. Wait for it to succeed.

After step B, restore from that snapshot on Ubuntu for the stacks whose changes matter: Postgres from `db-dumps`, everything else per stack from `/docker-data`. Follow homelab-docker `docs/restore.md`. Both hosts share the restic repo and the `docker01` instance ID, so Ubuntu's Backrest already sees the snapshot. Prometheus and Loki volumes aren't in Backrest; the metrics and logs written on docker-01 stay there.

### D. docker-01 won't boot or respond
`ssh pve01 'qm stop 106 && qm set 106 --onboot 0 && qm set 102 --onboot 1 && qm start 102'`, then steps B.3–B.4.

### E. Un-park VM 106 after a rollback that couldn't reach it
The rollback warns when VM 106 is off but may still boot the production generation (`192.168.99.41`) with docker01's Tailscale identity. Don't start it with its network up while Ubuntu runs. Fix it through the guest agent, with the NIC unplugged:
```bash
PVE="ssh -i ~/.ssh/pve01 root@192.168.99.210"
# 1. boot with the link down: no 192.168.99.41, no Tailscale
$PVE 'qm set 106 --net0 "$(qm config 106 | sed -n "s/^net0: //p"),link_down=1" && qm start 106'
sleep 60
# 2. newest staging generation as next boot; park the Tailscale state (tested 2026-12-13 on the staging VM, scan only)
$PVE "qm guest exec 106 --timeout 300 -- /run/current-system/sw/bin/bash -c 'export PATH=/run/current-system/sw/bin
  n=\$(for g in /nix/var/nix/profiles/system-*-link; do grep -q ^Address=192.168.99.49/ \$g/etc/systemd/network/10-vlan99.network && basename \$g | cut -d- -f2; done | sort -n | tail -1)
  nix-env -p /nix/var/nix/profiles/system --switch-generation \$n && /nix/var/nix/profiles/system/bin/switch-to-configuration boot
  systemctl stop tailscaled; mv /var/lib/tailscale /var/lib/tailscale.parked-manual; echo next-boot=\$n'"
# 3. shut down, plug the link back in, start as staging (192.168.99.49)
$PVE 'qm shutdown 106 && qm set 106 --net0 "$(qm config 106 | sed -n "s/^net0: //p" | sed "s/,link_down=1//")" && qm start 106'
```
Before retrying the cutover, apply the staging variables (`-var=enable_docker_01=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true`). The rollback left OpenTofu with VM 106 parked (`docker_01_started=false`), and preflight requires the staging plan to show no changes.

---

## 7. Per-service test and backout matrix

**Global backout** is section 6. The "Backout notes" column covers what each service loses or needs on a **fast rollback** (B) after it has run on docker-01. Anything a service writes to nas-home (NFS) survives a rollback; anything in its database or `/docker-data` on docker-01 does not.

### 7.1 Host-level services others depend on

| Service | Consumers | Post-cutover check | Backout notes |
| :--- | :--- | :--- | :--- |
| Tailscale node `100.79.25.97` + Tailscale SSH | You (`ssh docker01`), Prometheus scrapes of gpu-host and pikiosk | `tailscale status` shows `docker-01` with the same IP; `ssh root@100.79.25.97 hostname`; `gpu-host-*` and `pikiosk` targets up | MagicDNS `docker01` stops resolving once the node renames itself; `docker-01` replaces it. Never run `tailscaled` with this state on both VMs |
| NFS client (10 volume mounts) | 9 stacks | `findmnt -t nfs4` shows `vers=4.2,nconnect=4`; `node_filesystem_device_error` is 0 for all 10. `NFSMountError` can actually fire now; the old container only ever saw "permission denied" | Export `backups/docker01` stays restricted to `.41`, which both VMs use |
| Syslog intake `:1514` tcp/udp (Alloy) | nas-home, pve-01, UDM, pikiosk | Loki has recent `{job="syslog", host=…}` for each sender | Same IP, so no sender changes in either direction |
| Plex port forward (UDM → `.41:32400`) | Remote Plex clients | Plex → Settings → Remote Access is green | IP-based, unaffected. The new VM has a new MAC; neighbors re-ARP within about a minute |
| Scrutiny API `.41:8080` | nas-home collector (hourly) | `ssh root@192.168.99.10 systemctl start scrutiny-collector`, then fresh timestamps in the Scrutiny UI | — |
| SSH | You, scripts | `ssh root@192.168.99.41` works with no host-key warning (keys carried over) | Update `~/.ssh/config`: `Host docker01` uses MagicDNS `docker01`, and `Host docker-01` logs in as `zach`, which doesn't exist on NixOS |
| NUT (new) | — | `upsc rack-ups@192.168.99.204:3493`; `upsmon` armed (no `DRY-RUN` in `/etc/nut/upsmon.conf`) | — |
| vzdump 21:00 | — | Job includes 106 and excludes 102 | Swap back as in 6.B |

### 7.2 Stacks (deploy order)

| Stack (containers) | Depends on | Post-cutover check | Backout notes |
| :--- | :--- | :--- | :--- |
| **1password** (`onepassword-connect-api`, `-sync`) | Host network `:7070/:7071`; sops credentials (`0444` symlink); `OP_CONNECT_*` in root login shells | `curl localhost:7070/heartbeat`; `/v1/vaults` + `op run` check; `:7070` unreachable from pve-01 (test suite) | None (Ubuntu keeps its own credential file). If it fails, every `op run` deploy fails, but running containers are unaffected |
| **traefik** | `80/443`; `proxy` = `172.19.0.0/16`; `acme.json` (copied, `0600`); CF DNS token | Every route answers with a valid `*.calzone.zone` certificate (test suite); logs show no new ACME order; dashboard asks for Pocket-ID login | None; certificates are also still in Ubuntu's `acme.json` |
| **infra** (`cf-tunnel`) | Outbound only; owns `mcp-servers` `172.30.100.0/24` | `docker logs cf-tunnel` shows 4× "Registered tunnel connection"; Cloudflare Zero Trust lists one connector; a tunnel hostname (e.g. `requests`) loads off-LAN | **Singleton.** Stop docker-01's connector before Ubuntu's starts |
| **monitoring** (prometheus, grafana, loki, alloy, cadvisor, alertmanager, alertmanager-discord, blackbox_exporter) | Volumes `prometheus-data`, `loki-data` (copied); `/docker-data/grafana` (uid 472); native `node_exporter` via host-gateway | Test suite: all targets up, `node_uname_info{nodename="docker-01"}`, no failing probes, Loki has docker-01 journal + container logs and nas-home syslog. Manually: Grafana shows history from before the cutover; send a test alert to Discord (`amtool alert add test severity=warning` in `alertmanager`); `container_*` metrics exist (cadvisor works on NixOS cgroups) | Metrics and logs written on docker-01 are lost on fast rollback; Ubuntu's volumes are untouched |
| **pocket-id** (`pocket-id-pocket-id-1`) | `/docker-data/pocket-id` + `-cache` (uid 1000) | Passkey login at `auth.calzone.zone`; OIDC login to one app; one forward-auth route (`alertmanager`) prompts and admits you | Sessions and passkeys registered on docker-01 are lost |
| **mediaserver** (plex, sonarr, radarr, radarr-4k, prowlarr, bazarr, sabnzbd, tautulli, seerr, recyclarr, maintainerr, arr-tools) | NFS `hdd-pool/media`; Plex on `/dev/dri`; PUID/PGID 1000; recyclarr config from `op inject` | Plex: libraries load, remote access green, force a transcode → "(hw)" in the dashboard and `intel_gpu_top` shows Video busy. *arr: System → Status has no health errors, root folders OK, download client tests pass (SAB, qBittorrent). Prowlarr indexer test; Bazarr providers; Tautulli ↔ Plex; Seerr ↔ Plex/*arr; `docker logs recyclarr` shows a clean sync | **Singleton** (Plex identity, *arr writes). Files imported on docker-01 sit on NFS but are missing from Ubuntu's databases, so rescan libraries after rollback |
| **torrent** (gluetun, qbittorrent) | `/dev/net/tun` + `NET_ADMIN`; OpenVPN creds via `op run` | `docker logs gluetun` shows the VPN up with a Privado public IP; qBittorrent UI loads and torrents resume | Torrents added on docker-01 are lost (files on NFS stay) |
| **immich** (server, machine_learning, postgres, redis) | NFS `ssd-pool/photos`; `/dev/dri` + **render GID 993**; `model-cache` (copied); Postgres in `/docker-data/immich` | Login; timeline thumbnails; a phone backup upload; Admin → Jobs → Smart Search finishes with ML on GPU (OpenVINO in ML logs); a video transcode uses hardware (server logs); test suite proves uid 1000 can open `renderD128` | Uploads stay on NFS but their DB rows are lost: use Backrest (6.C) or re-upload from phones. Never run `chown` on photos |
| **paperless** (webserver [local build], db, broker) | NFS `ssd-pool/apps/paperless` + `consume` | Login; open an existing document; drop a PDF into the `consume` SMB share on nas-home and it is consumed; search works | Documents consumed on docker-01 land on NFS but not in Ubuntu's DB. Run `document_sanity_checker` and re-import, or use 6.C |
| **frigate** | `renderD128` (OpenVINO pinned to GPU); config from `op inject`; NFS `ssd-pool/frigate`; DB in `/docker-data/frigate` | All cameras live; System → Detectors shows GPU inference speed (test suite asserts the detector runs); new recordings land on NFS; Home Assistant's Frigate integration reconnects | **Singleton.** Recordings persist on NFS; events DB entries since cutover are lost |
| **netbox** (server, postgres, redis) | `/docker-data/netbox` | Login, data present; netbox-mcp answers | Edits since cutover are lost (or use 6.C) |
| **audiobookshelf** | NFS media; `/docker-data/audiobookshelf` | Libraries; playback; app progress syncs | Progress since cutover is lost |
| **mealie** | `/docker-data/mealie` (uid 911) | Login, recipes | Edits lost |
| **portainer** | `portainer_data` (external, pre-created + copied) | UI loads, `local` environment connected | — |
| **grimmory** (app, mariadb) | NFS `media/ebooks`; `/docker-data/grimmory` | Library loads, a book downloads | Edits lost |
| **wizarr** | `/docker-data/wizarr` | `invite.calzone.zone` loads; Plex connection OK | Invites created since cutover are lost |
| **shelfmark** | `/docker-data/shelfmark` | `bookrequests.calzone.zone` loads | — |
| **minio** | NFS `hdd-pool/apps/minio` | Console login; buckets list; S3 list via `s3.calzone.zone` | Objects live on NFS and survive |
| **syncthing** | Device ID in `/docker-data/syncthing`; published 22000 tcp/udp, 21027/udp, 20978/tcp, 20979/udp | Device ID matches the baseline; every handheld connects; folders "Up to Date" | **Singleton.** Changes synced to docker-01 since cutover live in its `/docker-data`. Let peers resync after rollback |
| **scrutiny** (web, influxdb) | Published on `192.168.99.41:8080` (so it cannot run in staging) | nas-home disks show fresh data after a manual collector run | — |
| **mcp-servers** (grafana, netbox, proxmox-ro, ha, unifi, adguard, pocket-id) | Fixed IPs `172.30.100.10–16` on `mcp-servers`; CF private route | Claude's homelab-portal tools answer (e.g. Proxmox `get_nodes`, Grafana `list_datasources`) | Tied to cf-tunnel (singleton) |
| **cliproxyapi** | `/docker-data/cliproxyapi` (0700, uid 1000); trusts `172.19.0.0/16` | Panel login; one API call works; its log shows your real client IP, not a `172.19.x` address. That proves `proxy` kept its subnet | — |
| **backup** (backrest) | NFS `backups/docker01` (export allows `.41` only); instance ID **`docker01` (kept on purpose)**; pre-backup pg dumps | UI shows the repo healthy; "Backup now" succeeds and writes `db-dumps`; `backrest` target up in Prometheus | **Singleton.** Snapshots taken on docker-01 stay in the shared repo and are visible to Ubuntu (enables 6.C) |
| **adguard-sync** | `docker.sock`; AdGuard API | Logs show a clean sync; rewrites still point at `docker-01.calzone.zone` | Delete the stale `jobtracker.calzone.zone` rewrite |
| **github-runner** (not in `deploy.sh`) | `/root/.ssh` (real files from activation); `docker.sock`; repo; `OP_CONNECT_*` passed through | GitHub → Settings → Actions → Runners shows `docker01` idle; `docker exec github_runner git -C /root/homelab-docker fetch --dry-run` (test suite); re-run the last Deploy workflow | **Singleton.** Stop docker-01's runner before Ubuntu's starts |
| **jobtracker** | — | Retired: not deployed, data copied to `/docker-data/jobtracker` for reference | Still on VM 102 if ever needed |

---

## 8. After burn-in (1–2 weeks)

- [ ] homelab-docker docs PR: `CLAUDE.md`, `README.md`, `docs/restore.md` and `frigate/readme.md` still mention the `docker01` hostname, `/etc/profile.d/1password.sh` (now a sops-rendered env file sourced by root login shells) and VM 102.
- [ ] Optional: rename the runner to `docker-01` in two steps. First add the label (`RUNNER_LABELS: self-hosted,docker01,docker-01`), then switch `runs-on` in `deploy.yml` and `validate.yml`, then drop `docker01`.
- [ ] Consider 20–24 GiB RAM for docker-01. Ubuntu sat ~3 GiB into swap, and pve-01 has headroom once VM 102 is gone.
- [ ] Remove the migration key: `rm /root/migration_ed25519* /root/sync-from-docker01.sh` on docker-01.
- [ ] Decommission VM 102 after a final vzdump: `qm destroy 102` (it also frees its 250 GiB on `local-lvm`).
