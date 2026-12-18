# Rename `nas-home` -> `nas` (VM 105)

**Goal:** Rename the production NixOS storage VM from `nas-home` to `nas` everywhere: the NixOS hostname and flake attribute, the OpenTofu module and Proxmox VM name, the SOPS secrets file and Makefile targets. Storage, IPs, shares and clients keep working throughout.

The original name only existed to keep it apart from the offsite ChaMe NAS, the Tailscale peer `nas-01` (`100.126.242.19`). `nas` and `nas-01` are different Tailscale and DNS names, so `nas` doesn't collide with it.

---

## 1. What Changes in the Repo

| Area | Before | After |
| --- | --- | --- |
| NixOS host dir | `nix/hosts/nas-home/` | `nix/hosts/nas/` |
| Flake output | `nixosConfigurations.nas-home` | `nixosConfigurations.nas` |
| `networking.hostName` | `nas-home` | `nas` (FQDN `nas.calzone.zone`) |
| SOPS file | `secrets/nas-home.yaml` | `secrets/nas.yaml` (same ciphertext, renamed with `git mv`) |
| `.sops.yaml` | anchor `&nas_home`, `path_regex: secrets/nas-home\.yaml$` | anchor `&nas`, `path_regex: secrets/nas\.yaml$` (same age recipient) |
| OpenTofu file | `tofu/nas-home.tf` | `tofu/nas.tf` |
| OpenTofu module | `module.nas_home` | `module.nas` (+ `moved` block, so the VM isn't recreated) |
| Proxmox VM name | `nas-home` | `nas` (in-place update, no reboot) |
| OpenTofu variables | `enable_nas_home`, `nas_home_attach_iso`, `nas_home_attach_hba`, `nas_home_agent_enabled` | `enable_nas`, `nas_attach_iso`, `nas_attach_hba`, `nas_agent_enabled` |
| OpenTofu output | `nas_home_vm_id` | `nas_vm_id` |
| Make targets | `deploy-nas-home`, `deploy-nas-home-staging`, `sops-edit-nas-home` | `deploy-nas`, `deploy-nas-staging`, `sops-edit-nas` |
| Tests & scripts | `tests/verify_docker.sh` (`host="nas-home"`), `scripts/docker-01-cutover.sh` | `tests/verify_docker.sh` (`host="nas"`), `scripts/docker-01-cutover.sh` |

## 2. What Does NOT Change

- VMID `105`, IP `192.168.99.10`, VLAN 99 bridge, HBA passthrough, disks.
- `networking.hostId = "c4120a01"`, so ZFS pool import is unaffected.
- SSH host key, and therefore the sops-nix age identity (`age1ggcag4x6...`). No `sops updatekeys` needed.
- Samba NetBIOS name `TRUENAS`, server SID, NT hashes, share paths and NFS exports.
- The `truenas.calzone.zone` DNS alias and every client mount.

---

## 3. Live Rollout (after the PR merges)

Do these steps in order. Each one can be checked and rolled back on its own.

### Step 0: Pre-checks
- Tailscale admin console: make sure no other device is already called `nas`. If one is, the NAS would get `nas-1`.
- `ssh root@192.168.99.10 'systemctl --failed; zpool status -x'`: start from a clean host.

### Step 1: DNS (AdGuard Home, `192.168.99.5`)
Add `nas.calzone.zone` and point the legacy names at it. **Keep `nas-home.calzone.zone`** as an alias until every client has moved off it:
```yaml
- domain: nas.calzone.zone
  answer: 192.168.99.10
- domain: nas-home.calzone.zone   # legacy alias, remove after client migration
  answer: nas.calzone.zone
- domain: truenas.calzone.zone    # legacy alias
  answer: nas.calzone.zone
```
Verify: `dig +short nas.calzone.zone nas-home.calzone.zone truenas.calzone.zone @192.168.99.5` should return `192.168.99.10` for all three.

### Step 2: OpenTofu (Proxmox VM name + state move)
Production defaults for both `nas` and `docker-01` are already set in `tofu/variables.tf`, so no `-var` overrides are needed:
```bash
make tofu-init
make tofu-plan
```
**Expected plan:**
- `module.nas_home[0].proxmox_virtual_environment_vm.this has moved to module.nas[0]...`
- `~ name = "nas-home" -> "nas"` (update in-place)
- `Plan: 0 to add, 1 to change, 0 to destroy.` (with `docker-01` unchanged)

> [!CAUTION]
> If the plan shows **any destroy or replace** on VM 105 (or VM 106), stop. Don't apply.

Apply:
```bash
SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml 'tofu -chdir=tofu apply'
```
Renaming a running VM in Proxmox only changes its config, so the guest isn't restarted.

Rollback: revert the PR and apply again. The `moved` block only works in the forward direction, so a revert needs the reverse block (`from = module.nas`, `to = module.nas_home`).

### Step 3: NixOS (hostname)
```bash
# Optional: build first without activating
rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' ./ root@192.168.99.10:/etc/nixos-flake/
ssh root@192.168.99.10 'nixos-rebuild build --flake /etc/nixos-flake#nas'

make deploy-nas   # rsync + nixos-rebuild switch --flake /etc/nixos-flake#nas
```
- The flake attribute has to be given as `#nas`. The running hostname is still `nas-home` until the switch, so `nixos-rebuild` can't infer it. The Makefile target already passes it.
- Activation updates `/etc/hostname` and the transient hostname, and restarts any units whose config changed. ZFS, NFS and SMB configs don't use the hostname, so shares stay up.
- Rollback: `ssh root@192.168.99.10 'nixos-rebuild switch --rollback'`, or pick the previous generation in the boot menu.

### Step 4: Tailscale
The hostname isn't managed declaratively, so set it explicitly:
```bash
ssh root@192.168.99.10 'tailscale set --hostname=nas && tailscale status --self'
```
Confirm the MagicDNS name is now `nas`. The offsite rclone jobs use the IP `100.126.242.19`, so they're unaffected.

### Step 5: Monitoring (`homelab-docker`)
- **Loki:** rsyslog now sends `host="nas"`. Update any Grafana queries, dashboards or alerts that filter on `host="nas-home"`. Old log lines keep the old label.
- **Prometheus:** if the `nas-home-*` scrape jobs from `docs/cutover-plan.md` §4 were added, rename them to `nas-node`, `nas-zfs` and `nas-smartctl` with `host: nas`. Targets (`192.168.99.10:9100/9134/9633`) don't change.
- **Avahi/Bonjour:** the mDNS name becomes `nas.local`, and the SMB entry in the Finder sidebar appears as `nas`.
- **Discord alerts** will show `nas` as the host name from now on.

### Step 6: Client migration (at your own pace)
Replace `nas-home.calzone.zone` with `nas.calzone.zone` wherever it was adopted: `homelab-docker` compose NFS `addr=`, Home Assistant network storage, the `pve-01` storage server, Veeam repo paths and Finder/Explorer bookmarks. When nothing resolves `nas-home.calzone.zone` anymore (check the AdGuard query log), delete that DNS rewrite.

### Step 7: Cleanup
The `moved` block in `tofu/nas.tf` does no harm. It can be removed in a later PR once every state (including any scratch/test states) has been applied with this change.

---

## 4. Verification Checklist

- [ ] `ssh root@nas.calzone.zone hostnamectl` shows `Static hostname: nas`
- [ ] `systemctl --failed` shows `0` units; `zpool status -x` reports "all pools are healthy"
- [ ] `smbclient -L //nas.calzone.zone -U zbardwell` lists `nas-data`, `consume` and `veeam`; `\\truenas\veeam` still works
- [ ] NFS mounts from `pve-01` and `docker-01` still healthy (`df -h | grep 192.168.99.10`)
- [ ] `upsc rack-ups@192.168.99.204:3493 ups.status` returns `OL`
- [ ] `tailscale status` shows `nas`
- [ ] Grafana Explore `{job="syslog", host="nas"}` returns fresh lines
- [ ] `make test-docker-01` passes (verifies NFS mounts + Loki `{job="syslog", host="nas"}` from `docker-01`)
- [ ] `make tofu-plan` shows `No changes`
