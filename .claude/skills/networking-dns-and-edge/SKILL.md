---
name: networking-dns-and-edge
description: Troubleshoot and configure Traefik TLS/routing, AdGuard Home and adguard-sync DNS rewrites, Tailscale subnet routing, UniFi/IPS blocks, Cloudflare tunnels/DNS, and edge-01 DMZ isolation and break-in alarms.
---

# Networking, DNS, Ingress & `edge-01` DMZ

Use this skill for DNS resolution issues, Traefik routing/TLS/SSO issues, Tailscale connectivity, UniFi network/IPS issues, Cloudflare tunnels/DNS, or ANY `edge-01` operation or break-in alarm (`EdgeBlockedAttempt` / `EdgeAlarmSilent`).

## 1. Pre-Flight Ground Truth

```bash
# Resolve DNS via internal AdGuard vs public Cloudflare
dig @192.168.99.5 <host>.calzone.zone +short
dig @1.1.1.1 <host>.calzone.zone +short

# Look up service routing & blackbox target in repo
python3 scripts/ops/homelab-ops.py inventory --service <name>

# Read-only MCP queries (when homelab-portal MCP is available):
# - adguard_rewrites_list / adguard_querylog_get / adguard_dns_get_info
# - unifi-network_unifi_get_network_health / unifi-network_unifi_list_clients / unifi-network_unifi_get_ips_events
# - cloudflare-api_dns_records
```

## 2. Network & Traffic Topology

- **VLANs:** Home LAN `192.168.1.0/24` (`gpu-host` DHCP) | Proxmox Mgmt `192.168.10.0/24` (`pve-01` `.10`) | DMZ `192.168.30.0/24` (`edge-01` `.10`, VLAN 30, SDN `dmz30`) | Homelab VLAN 99 `192.168.99.0/24` (`adguard` `.5`, `nas` `.10`, `tailscale-home` `.20`, `games` `.30`, `docker-01` `.41`, `home-assistant` `.204`).
- **Internal DNS:** `adguard` (`192.168.99.5` / `100.95.31.52`). `adguard-sync` on `docker-01` auto-creates `service.calzone.zone → docker-01.calzone.zone` for every running container with Traefik `Host()` labels, and waits **10 minutes** (`REMOVE_AFTER=600`) after container destroy before removing it.
- **`SKIP_HOSTS` in `adguard-sync`:** `requests`, `invite`, `auth` are intentionally skipped so they resolve to Cloudflare public edge at home too!
- **Reverse Proxy:** Traefik (`docker/traefik/`) terminates TLS via Let's Encrypt Cloudflare DNS-01 (`acme.json`, mode `600`). Static file routes (`adguard.calzone.zone`, `proxmox.calzone.zone`) and middlewares (`pocket-id-auth`, `default-whitelist`, `secured`) live in `docker/traefik/config/config.yml`.
- **Two Separate Cloudflare Tunnels:**
  1. `docker-01` tunnel (`docker/infra/cf-tunnel`): carries private CIDR `172.30.100.0/24` for the Cloudflare MCP Portal ONLY. **Never add `cliproxyapi` to it.**
  2. `edge-01` tunnel (`docker/edge/cloudflared`): carries ONLY public `requests.calzone.zone` and `invite.calzone.zone` — NO private routes ever!
- **Tailscale:** `tailscale-home` (`192.168.99.20` / `100.83.201.23`) advertises `192.168.10.0/24`, `192.168.30.0/24`, `192.168.99.0/24` and exit node, with UDP GRO forwarding.

## 3. Hard Footguns & Invariants

1. **Router IPS (UDM Pro) drops cross-VLAN SSH bursts and `HTTP 403`s!**
   - Always reuse one SSH connection (`ControlMaster auto`) when talking to `edge-01`.
   - `request-gateway` (`docker/mediaserver/request-gateway/default.conf`) MUST return `405`, NEVER `403`, or IPS cuts `docker-01` off from `edge-01` for 5 minutes.
2. **Traefik `proxy` network subnet is `172.19.0.0/16`** (trusted by `cliproxyapi` and `default-whitelist`). Always include `traefik.docker.network=proxy` on multi-network containers.
3. **`adguard` NixOS keeps `mutableSettings = true`** and omits `users` & `filtering.rewrites` — never add `filtering.rewrites` to `nix/hosts/adguard/default.nix` or you will clobber `adguard-sync`.
4. **`auth.calzone.zone` is Authflair (Cloudflare Worker), NOT a container on `docker-01`.** Never remove `auth` from `SKIP_HOSTS` or point it at `docker-01` unless intentionally restoring the retired Pocket ID archive.
5. **`edge-01` isolation is sacred:** `docker/edge/docker-compose.yaml` enforces `cap_drop: ALL`, `no-new-privileges:true`, NO Docker socket, NO `privileged`, NO host networking, separate per-link networks (`seerr-plex`, `wizarr-plex`, `tunnel-seerr`, `tunnel-wizarr`), and read-only NFS media mount.
6. **`make test-edge-01` triggers `EdgeBlockedAttempt` on Discord on purpose.** Tell the user before/after running it.

## 4. Procedure A — Diagnosing `ServiceProbeDown` / `TLSCert*` / Routing Failures

1. Check DNS: `dig @192.168.99.5 <fqdn> +short`
   - Missing? Check `adguard-sync`: `ssh -i ~/.ssh/truenas root@192.168.99.41 'docker logs --tail 50 adguard-sync'`.
2. Check Traefik route & certificate:
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.41 'docker logs --tail 80 traefik | grep -iE "error|acme|cert|<service>"'
   ```
   - `acme.json` permissions MUST be `600` (and a file, not a directory!).
   - Cert renewal uses Cloudflare DNS-01 (`CF_DNS_API_TOKEN` in 1Password `docker/traefik`).
3. Check backend reachability from Traefik (`502`/`504`):
   - Confirm container is on `proxy` network and has `traefik.docker.network=proxy` + matching `loadbalancer.server.port`.
   - Confirm `canary` status (`docker exec canary python -m canary verify --timeout 0`).

## 5. Procedure B — `edge-01` Break-In Alarm Response (`EdgeBlockedAttempt` — CRITICAL!)

Follow `docs/runbooks/edge-01.md` **immediately and in exact order**:

1. **Pull live Alertmanager v2 + Loki drops (read-only):**
   ```bash
   python3 scripts/ops/homelab-ops.py diagnose --alert EdgeBlockedAttempt
   ```
   (Queries Alertmanager `/api/v2/alerts` and Loki via `docker exec grafana wget ... http://loki:3100/...` — `loki` has no `wget` and Loki alerts never appear in Prometheus `/api/v1/alerts`!)
   Or in Grafana Explore:
   ```logql
   {job="syslog", host=~"pve-01|edge-01"} |~ `edge-blocked-out: |tap110i0-OUT .*DROP: `
   ```
   Note: `192.168.30.10` (`edge-01`) may not be directly SSH-reachable from `gpu-host` if VLAN 1 → VLAN 30 routing is restricted — if SSH times out, report `COULD NOT CHECK` for direct `edge-01` commands and rely on Loki/Alertmanager from `docker-01`.
2. **Classify the traffic:**
   - Was `make test-edge-01` just run? → Expected test noise.
   - Is it `DST=192.168.10.10 ... DPT=9`, around 09:00? → `edge-01`'s own daily test of this alarm. Expected, and the alert ignores it. If it is *missing*, `EdgeAlarmSilent` fires.
   - Is `SRC=` Plex's container IP, ONLY `PROTO=TCP DPT=32400` to a `192.168.x` IP, AND Plex's log shows `Connection Tester: Error testing media server <name>` at the exact same second? → Known benign Plex shared-server check (not a break-in).
   - **ANYTHING ELSE** (SSH/HTTP/SMB/DNS/port scan/unknown port/seen by `pve-01` `tap110i0-OUT` from the VM itself): **TREAT AS ACTIVE BREAK-IN!**
3. **Containment (STOP & Escalate immediately with these exact user commands):**
   - Step 1: User disables the UDM router's Plex port forward (`32400`).
   - Step 2: Run `qm shutdown 110` on `pve-01`.
   - Step 3: **Keep the VM disk intact** for forensic review; do NOT wipe or auto-reinstall first.

### Handling `EdgeAlarmSilent` (Warning)
- `edge-01` runs `edge-alarm-test` daily at `09:00` sending one harmless packet to `192.168.10.10:9` through both layers (`edge-01` nftables + `pve-01` firewall).
- The alert's `host` label says which layer went silent (`edge-01` → check rsyslog/nftables on `edge-01`; `pve-01` → check `systemctl status pve-firewall-loki.service` on `pve-01`).
- Manual test (when asked): `ssh -i ~/.ssh/truenas -o ControlMaster=auto -o ControlPersist=60 root@192.168.30.10 'systemctl start edge-alarm-test'`.

## 6. Procedure C — Updating `docker/edge/` Apps

- `docker/edge/` is NEVER deployed by `docker/deploy.sh`.
- Normal flow: PR → merge to `main` → `edge-01` pulls at `04:00` (`edge-stack.service`, skips Plex if anyone is watching).
- Manual trigger (only when user asks):
  ```bash
  EDGE="ssh -i ~/.ssh/truenas -o ControlMaster=auto -o ControlPersist=60 root@192.168.30.10"
  $EDGE 'systemctl start edge-stack'          # skips active Plex streams
  $EDGE 'edge-stack-apply --force'            # updates Plex even if watching
  $EDGE 'journalctl -u edge-stack -n 50'
  ```

## 7. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
# Live read-only checks (works without `make` on gpu-host):
python3 scripts/ops/homelab-ops.py verify adguard
python3 scripts/ops/homelab-ops.py verify tailscale-home
# python3 scripts/ops/homelab-ops.py verify edge-01   # warn user: fires EdgeBlockedAttempt on Discord!
```

## 8. Stop & Escalate Triggers

STOP immediately if:
- `EdgeBlockedAttempt` is unexplained (potential active compromise — instruct containment immediately).
- Any UniFi firewall / port-forward / VLAN / Cloudflare Tunnel change is requested without explicit user confirmation (high risk of lockout or unintended internet exposure).
- `TLSCertExpired` or `acme.json` corruption occurs (check Cloudflare API token before touching Traefik).
