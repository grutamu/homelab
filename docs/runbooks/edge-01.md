# edge-01: public-facing apps

VM 110 runs the apps people outside the house can reach: Plex, Seerr and
Wizarr. If one is broken into, the intruder should find nothing else to reach.

| What | Where |
|---|---|
| VM and Proxmox firewall | [`tofu/edge-01.tf`](../../tofu/edge-01.tf) |
| Host | [`nix/hosts/edge-01/`](../../nix/hosts/edge-01/) |
| Which apps are switched on | `services` in [`stack.nix`](../../nix/hosts/edge-01/stack.nix) |
| App definitions | [`docker/edge/docker-compose.yaml`](../../docker/edge/docker-compose.yaml) |

## Updates

- **Apps:** every night at 04:00, and 3 minutes after boot, `edge-stack.service`
  pulls `main` and applies the compose file. Plex is skipped while anyone is
  watching.
- **NixOS:** Wednesday 05:10, like the other hosts.
- **Now, by hand:** `systemctl start edge-stack`, or `edge-stack-apply --force`
  to update Plex even if someone is watching.
- **Logs:** `journalctl -u edge-stack`.

## Break-in alarm

Nothing on this VM needs a private address other than the three it is allowed, so
a blocked attempt is a sign of a break-in. `EdgeBlockedAttempt` goes to Discord
within about two minutes.

| Seen by | What it catches | How it gets to Loki |
|---|---|---|
| `edge-01` | A container | nftables log, then rsyslog |
| `pve-01` | The VM itself, even if someone has root on it | `/var/log/pve-firewall.log`, then `pve-firewall-loki.service` ([setup](logging.md#proxmox-19216801010)) |

**When it goes off:**

1. See what was tried, in Grafana under Explore, Loki:
   ```
   {job="syslog", host=~"pve-01|edge-01"} |~ `edge-blocked-out: |tap110i0-OUT .*DROP: `
   ```
   `SRC=` in an `edge-01` line is the container's address. Find it with
   `docker network inspect`.
2. `make test-edge-01` also sets it off. If that was not you, and it is not an
   app update looking for devices, treat it as real.
3. If it is real: switch off the router's port forward, then run
   `qm shutdown 110` on pve-01. Keep the disk.

Two kinds of blocked attempt are logged but do not alert, because Plex makes
them all the time:

- **Public addresses**, seen by Proxmox. Plex tries the house's own.
- **Port 32400 on `10.x` or `172.16-31.x`**, seen by `edge-01`. Every 12 hours
  Plex checks the servers other people share with us, including at their home
  LAN address. Our own networks are all `192.168.x`; if that changes, narrow
  the exception in the rule.

A shared server whose owner's LAN is `192.168.x` still sets off the alarm. The
signs are `SRC=` being Plex, only port 32400, and `Connection Tester: Error
testing media server <name>` in Plex's log at the same second.

**`EdgeAlarmSilent`** means the alarm itself is broken. edge-01 makes one
harmless attempt through each layer at 09:00 every day (to port 9 on Proxmox,
which the main alert ignores), and one of them has not arrived for 26 hours. The
alert says which layer. Try it by hand with `systemctl start edge-alarm-test`.

The rules are in
[`docker/monitoring/loki/rules/`](../../docker/monitoring/loki/rules/).

## Installing

Needs VLAN 30 on the router (with DHCP during the install) and the SDN VNet
`dmz30` on pve-01.

> **Connecting:** the router drops SSH after a few quick logins from one network
> to another. Reuse one connection (`ControlMaster auto` in `~/.ssh/config`)
> instead of opening new ones. With a VPN exit node on, reach this network
> through `tailscale-home`.

1. Create the VM with the installer attached. Read the plan first: it should
   only add things.
   ```bash
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops exec-env secrets/tofu.yaml \
     'tofu -chdir=tofu apply -var=edge_01_attach_iso=true'
   scripts/bootstrap-installer-ssh.sh 110
   ```
   Start the script once the installer has finished booting. If it types too
   early, the shell gets stuck on a `>` prompt: press Ctrl-C there
   (`qm sendkey 110 ctrl-c` on pve-01) and run it again.
2. On the installer, copy this repo to `/tmp/homelab`, partition, and create the
   host key:
   ```bash
   nix --extra-experimental-features 'nix-command flakes' run github:nix-community/disko -- \
     --mode disko /tmp/homelab/nix/hosts/edge-01/disko.nix
   install -d -m 0755 /mnt/etc/ssh
   ssh-keygen -t ed25519 -N "" -C root@edge-01 -f /mnt/etc/ssh/ssh_host_ed25519_key
   nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#ssh-to-age \
     -c ssh-to-age -i /mnt/etc/ssh/ssh_host_ed25519_key.pub
   ```
3. On the workstation, replace the `&edge_01` key in `.sops.yaml` with that
   `age1…` key (a reinstall makes a new one), then:
   ```bash
   sops updatekeys secrets/edge-01.yaml
   make sops-edit-edge-01   # real Discord webhook, not one another host uses
   ```
   Merge this to `main`, or the first Wednesday upgrade undoes it.
4. Copy the repo to the installer again, then install and detach the ISO. The
   second command also switches the Proxmox firewall on:
   ```bash
   nixos-install --no-root-passwd --flake /tmp/homelab#edge-01      # installer
   sops exec-env secrets/tofu.yaml 'tofu -chdir=tofu apply'         # workstation
   ```
5. Run `make test-edge-01`. No apps are switched on yet. **Do not move any until
   the isolation checks pass.**

## Media share

`edgeIp` in `nix/hosts/nas/default.nix` lets this VM mount the media libraries,
and nothing else on the NAS. Applying a change to it restarts the NFS server,
which stalls every client for up to 90 seconds. The share is read-only, so deleting media from inside Plex does not work here.
Use Radarr or Sonarr.

## Tunnel and the request gateway

- **Tunnel:** `edge-01` in Cloudflare serves `requests.calzone.zone` and
  `invite.calzone.zone`. It has no private network routes and must not get any.
  Its token is `tunnel_token` in `secrets/edge-01.yaml`.
- **Request gateway:** Seerr reaches Radarr and Sonarr only through port 8444 on
  docker-01, which passes on Seerr's own API calls and refuses the rest. Rules:
  [`request-gateway/default.conf`](../../docker/mediaserver/request-gateway/default.conf).
- **In Seerr's settings,** each Radarr and Sonarr server has hostname
  `192.168.99.41`, port `8444`, no SSL, and URL base `/radarr`, `/radarr-4k` or
  `/sonarr`.
- **Not available here:** Seerr's "remove from Radarr/Sonarr" button (the gateway
  refuses deletes) and its Tautulli link.

## Moving an app here

One at a time, Plex first, because the others talk to it.

1. Put the old service on docker-01 behind `profiles: ["rollback"]`, or the next
   deploy starts it again.
2. Copy `/docker-data/<app>` over while it runs. Then stop it and copy again.
   docker-01 may not SSH to this VM, but it may reach port 5055, so an rsync
   daemon in a container published there works until Seerr needs the port.
3. Add the app to `services` in `stack.nix`, then `make deploy-edge-01` and
   `systemctl start edge-stack` on the VM.
4. Move its public route: the router's port forward for Plex, or the hostname to
   edge-01's tunnel for Seerr and Wizarr (which also need `cloudflared` in
   `services`, and the real token in `secrets/edge-01.yaml`).
5. Merge the `services` change.

6. Once it has run well for a while, delete the old container, its
   `/docker-data/<app>` folder and its `rollback` entry. Done for Plex, Seerr and
   Wizarr on 2026-12-25; from then on, restore edge-01 from its Proxmox backup.

**Undo, until step 6:** point the route back, remove the app from `services`, and start the old
container. Never run both copies of Plex at once.
