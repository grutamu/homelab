"""Complete alert-to-runbook catalog for every Prometheus, Loki, and systemd Discord alert.

`ALERTS` is verified 1-to-1 (both names AND severities) by
`scripts/ops/tests/test_homelab_ops.py` against:
  - docker/monitoring/prometheus/rules/*.yml
  - docker/monitoring/loki/rules/fake/*.yml

`SYSTEMD_ALERTS` covers NixOS `OnFailure` (`homelab-notify-failure@<unit>`),
ZFS ZED (`zed-discord-notify`), and `smartd` (`smartd-discord-notify`) Discord
notifications so `alert-map` covers both Prometheus/Loki AND systemd alerts.
"""

from dataclasses import dataclass
import re

NAS_SSH = "ssh -i ~/.ssh/truenas root@192.168.99.10"
DOCKER_SSH = "ssh -i ~/.ssh/truenas root@192.168.99.41"
EDGE_SSH = "ssh -i ~/.ssh/truenas -o ControlMaster=auto -o ControlPersist=60 root@192.168.30.10"


@dataclass(frozen=True)
class AlertEntry:
    name: str
    source: str          # "prometheus", "loki", or "systemd"
    severity: str        # "critical", "warning", "info", "error"
    skill: str           # directory under .claude/skills/
    summary: str
    diagnose: tuple[str, ...]
    likely_causes: tuple[str, ...]
    remediation: tuple[str, ...]
    stop_trigger: str
    keywords: tuple[str, ...] = ()


ALERTS: dict[str, AlertEntry] = {
    # ── Loki: edge-01 break-in alarm ─────────────────────────────────────────
    "EdgeBlockedAttempt": AlertEntry(
        name="EdgeBlockedAttempt",
        source="loki",
        severity="critical",
        skill="networking-dns-and-edge",
        summary="edge-01 (container or VM) attempted to reach a private RFC1918/Tailscale address and was blocked.",
        diagnose=(
            "Run `python3 scripts/ops/homelab-ops.py triage --alert EdgeBlockedAttempt` (queries Alertmanager v2 + Loki via grafana container).",
            'Loki: {job="syslog", host=~"pve-01|edge-01"} |~ `edge-blocked-out: |tap110i0-OUT .*DROP: `',
            "Check if `make test-edge-01` / `verify edge-01` was just executed (expected test noise).",
            f"Identify container from SRC= via `{EDGE_SSH} 'docker network inspect ...'`.",
            "If SRC=Plex and DPT=32400 on 192.168.x, check Plex logs at that exact second for `Connection Tester: Error testing media server`.",
        ),
        likely_causes=(
            "Benign: `make test-edge-01` isolation check ran.",
            "Benign: Plex checking a friend's shared server on a 192.168.x LAN over port 32400.",
            "CRITICAL: Active compromise of Plex, Seerr, Wizarr, or edge-01 VM attempting lateral movement.",
        ),
        remediation=(
            "If benign (test or confirmed Plex Connection Tester on 32400): document evidence and clear.",
            "If unexplained or seen at pve-01 tap110i0-OUT: instruct user IMMEDIATELY to disable UDM Plex port forward, run `qm shutdown 110` on pve-01, and preserve the disk for forensics.",
        ),
        stop_trigger="ALWAYS escalate immediately if traffic is not proven to be `make test-edge-01` or Plex DPT=32400 Connection Tester.",
        keywords=("dmz", "break-in", "intrusion", "firewall", "drop", "plex", "edge-01", "security"),
    ),
    "EdgeAlarmSilent": AlertEntry(
        name="EdgeAlarmSilent",
        source="loki",
        severity="warning",
        skill="networking-dns-and-edge",
        summary="The daily 09:00 edge-01 break-in alarm self-test (DPT=9 to pve-01) did not arrive in Loki for >26h.",
        diagnose=(
            "Check the `host` label on the alert (`edge-01` vs `pve-01`).",
            f"If host=edge-01: `{EDGE_SSH} 'systemctl status edge-alarm-test.timer rsyslog; journalctl -u edge-alarm-test -n 30'`.",
            "If host=pve-01: check `systemctl status pve-firewall-loki.service` and `/var/log/pve-firewall.log` on pve-01.",
            f"Check Alloy syslog intake on docker-01 (`{DOCKER_SSH} 'docker logs --tail 50 alloy'`).",
        ),
        likely_causes=(
            "`pve-firewall-loki.service` stopped on pve-01, or rsyslog/nftables logging broken on edge-01.",
            "UDM firewall blocked UDP 1514 syslog from pve-01 or edge-01 to docker-01.",
            "Loki or Alloy was down during the 09:00 test.",
        ),
        remediation=(
            "Restore the broken forwarding unit (`pve-firewall-loki.service` or `rsyslog`) when requested.",
            f"Trigger a manual test (`{EDGE_SSH} 'systemctl start edge-alarm-test'`) and confirm both layers appear in Loki.",
        ),
        stop_trigger="Escalate if pve-01 host service changes or UDM firewall edits are needed.",
        keywords=("edge-01", "alarm", "syslog", "pve-firewall", "loki"),
    ),

    # ── Prometheus: api_key_alerts.yml ───────────────────────────────────────
    "AuthflairKeyExpiringSoon": AlertEntry(
        name="AuthflairKeyExpiringSoon",
        source="prometheus",
        severity="info",
        skill="secrets-and-auth",
        summary="An Authflair API key expires within 14 days (daily Discord reminder).",
        diagnose=(
            "Check key dates: `cd docker/mcp-servers/scripts && ./rotate-authflair-key.sh --status`.",
            "Verify whether the expiring key is the active `POCKET_ID_API_KEY` or an already-replaced key waiting for revocation.",
        ),
        likely_causes=(
            "Normal 90-day API key lifecycle approaching expiry.",
            "An old key was replaced in 1Password but not revoked in the Authflair UI.",
        ),
        remediation=(
            "If active: user runs `docker/mcp-servers/scripts/rotate-authflair-key.sh` from workstation (requires browser passkey to create/revoke key).",
            "If already replaced: user revokes the old key in Authflair UI.",
        ),
        stop_trigger="Always requires user passkey in browser — never attempt to bypass Authflair passkey auth.",
        keywords=("oidc", "sso", "pocket-id", "token", "expire", "rotation", "auth"),
    ),
    "AuthflairKeyRefused": AlertEntry(
        name="AuthflairKeyRefused",
        source="prometheus",
        severity="warning",
        skill="secrets-and-auth",
        summary="Authflair rejected `POCKET_ID_API_KEY` stored in 1Password; `pocket-id-mcp` cannot manage Authflair.",
        diagnose=(
            f"Check `{DOCKER_SSH} 'journalctl -u homelab-authflair-key-metrics -n 30 --no-pager'`.",
            "Confirm `https://auth.calzone.zone/.well-known/openid-configuration` is healthy.",
        ),
        likely_causes=(
            "`POCKET_ID_API_KEY` expired or was revoked in Authflair.",
            "Authflair Worker returned an auth error or 1Password Connect failed to supply the key.",
        ),
        remediation=(
            "User runs `docker/mcp-servers/scripts/rotate-authflair-key.sh` from workstation with passkey.",
        ),
        stop_trigger="Requires user browser passkey + workstation `op` session.",
        keywords=("oidc", "sso", "pocket-id", "token", "401", "auth"),
    ),
    "AuthflairKeyCheckStale": AlertEntry(
        name="AuthflairKeyCheckStale",
        source="prometheus",
        severity="info",
        skill="secrets-and-auth",
        summary="The hourly `homelab-authflair-key-metrics` textfile check on docker-01 has not updated in >24h.",
        diagnose=(
            f"`{DOCKER_SSH} 'systemctl status homelab-authflair-key-metrics.timer homelab-authflair-key-metrics.service --no-pager'`",
            f"`{DOCKER_SSH} 'journalctl -u homelab-authflair-key-metrics -n 50 --no-pager'`",
        ),
        likely_causes=(
            "1Password Connect unreachable when timer ran, or Authflair API unreachable.",
            "Timer failed or textfile collector path permissions changed (`nix/modules/docker/authflair-key.nix`).",
        ),
        remediation=(
            "Fix underlying Connect/network error, then test timer run (when asked) and confirm `authflair.prom` mtime updates.",
        ),
        stop_trigger="Escalate if `nix/modules/docker/authflair-key.nix` requires a host rebuild.",
        keywords=("authflair", "textfile", "timer", "stale"),
    ),

    # ── Prometheus: backup_alerts.yml ────────────────────────────────────────
    "BackupNeverRan": AlertEntry(
        name="BackupNeverRan",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="Backrest has recorded zero successful backups for >26h (classic lost config/plan failure).",
        diagnose=(
            f"`{DOCKER_SSH} 'ls -la /docker-data/backrest/config.json; docker logs --tail 80 backrest'`",
            f"`{DOCKER_SSH} 'docker exec backrest restic -r /backups --no-lock snapshots --latest 5 --compact'`",
            "Verify `BACKREST_CONFIG` env var and NFS `/backups` mount inside `backrest`.",
        ),
        likely_causes=(
            "`/docker-data/backrest/config.json` missing, unmounted, or reset (plans/repos lost).",
            "Backrest container stuck or NFS mount to `truenas.calzone.zone:/mnt/hdd-pool/backups/docker01` broken.",
        ),
        remediation=(
            "Restore `/docker-data/backrest/config.json` or repair NFS mount, trigger a backup in Backrest UI (`backrest.calzone.zone`), verify `backrest_tasks_run_total` increments.",
        ),
        stop_trigger="Escalate before modifying Backrest repo config or re-initializing any Restic repo.",
        keywords=("backrest", "restic", "backup", "plan"),
    ),
    "BackupStale": AlertEntry(
        name="BackupStale",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="Backrest plan existed continuously for 36h with zero successful backups.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker logs --tail 80 backrest'`",
            f"`{DOCKER_SSH} 'docker exec backrest restic -r /backups --no-lock snapshots --latest 5 --compact'`",
            "Check if `BackupFailed` or `NFSMountError` is also firing.",
        ),
        likely_causes=(
            "Scheduled backup is failing repeatedly (check `pre-backup.sh` DB dumps or Restic lock).",
            "Plan disabled/paused in Backrest UI or stuck lock on `/backups`.",
        ),
        remediation=(
            "Fix root cause (DB dump error, NFS mount, or stale restic lock after verifying no active backup), then run backup and verify success.",
        ),
        stop_trigger="Never run `restic unlock` blindly while another backup/prune job might be running.",
        keywords=("backrest", "restic", "backup", "stale"),
    ),
    "BackupFailed": AlertEntry(
        name="BackupFailed",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="Most recent Backrest backup run failed (includes `ON_ERROR_FATAL` `pre-backup.sh` DB dump failures).",
        diagnose=(
            f"`{DOCKER_SSH} 'docker logs --tail 100 backrest'`",
            "Check which step failed: `pre-backup.sh` (`immich_postgres`, `netbox-postgres`, `paperless-db-1`, `grimmory-mariadb`) vs `restic backup`.",
            f"Check NFS mount space and health on `nas` (`{NAS_SSH} 'df -h /mnt/hdd-pool/backups'`).",
        ),
        likely_causes=(
            "One of the 4 DB containers was down/restarting or credentials changed during `pre-backup.sh`.",
            "Stale Restic repo lock or NFS transient error to `nas`.",
            "Backup target disk full on `nas`.",
        ),
        remediation=(
            "Resolve the failing DB container, credential, or NFS issue; re-run backup plan to clear `backrest_last_task_status` gauge.",
        ),
        stop_trigger="Escalate if Restic reports repository corruption or credential mismatch.",
        keywords=("backrest", "restic", "pg_dump", "mariadb-dump", "pre-backup"),
    ),
    "RepoMaintenanceFailed": AlertEntry(
        name="RepoMaintenanceFailed",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="Monthly Backrest `check` or `prune` integrity task failed on its most recent run.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker logs --tail 120 backrest'`",
            "Inspect exact Restic check/prune error and verify `/backups` NFS health on `nas`.",
        ),
        likely_causes=(
            "Transient NFS/network interruption during long `prune` or `check`.",
            "Stale lock file or low disk space/RAM during Restic index rebuild.",
            "Actual pack/blob corruption in the Restic repository.",
        ),
        remediation=(
            "If transient/lock issue, re-run `check` after resolving; if Restic reports missing/corrupt packs, STOP and verify offsite ChaMe S3 / B2 copies immediately.",
        ),
        stop_trigger="ALWAYS escalate if Restic reports corrupt/missing packs or blobs — never prune a damaged repo!",
        keywords=("backrest", "restic", "prune", "check", "corruption"),
    ),
    "BackrestDown": AlertEntry(
        name="BackrestDown",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="Prometheus cannot scrape `backrest-metrics:9898`; all other backup alerts are blind while this fires.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker ps -a --filter name=backrest; docker logs --tail 50 backrest'`",
            "Verify `backrest` is attached to `proxy` network with alias `backrest-metrics`.",
        ),
        likely_causes=(
            "`backrest` container stopped, crash-looping, or OOM-killed.",
            "Network alias `backrest-metrics` missing or Prometheus scrape target misconfigured.",
        ),
        remediation=(
            "Inspect crash logs, fix config/resource issue, and bring `backup` stack back up (`deploy.sh backup` when asked).",
        ),
        stop_trigger="Escalate if `/docker-data/backrest/` permissions or data appear damaged.",
        keywords=("backrest", "backup", "scrape", "down"),
    ),

    # ── Prometheus: blackbox_alerts.yml ──────────────────────────────────────
    "ServiceProbeDown": AlertEntry(
        name="ServiceProbeDown",
        source="prometheus",
        severity="warning",
        skill="networking-dns-and-edge",
        summary="Blackbox HTTP/SSO/DNS probe to `instance` has failed for >=5m (front door unreachable).",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py inventory --service <host>`",
            "`dig @192.168.99.5 <host> +short`",
            f"`{DOCKER_SSH} 'docker logs --tail 50 traefik; docker logs --tail 40 adguard-sync'`",
            f"`{DOCKER_SSH} 'docker exec canary python -m canary verify --timeout 0'`",
        ),
        likely_causes=(
            "Backend container down, unhealthy, or missing `traefik.docker.network=proxy` (504).",
            "Missing AdGuard DNS rewrite (`adguard-sync` issue) or `adguard` VM (`192.168.99.5`) down.",
            "Traefik router error, TLS issue, or `auth.calzone.zone` (Authflair) outage for `blackbox_sso` targets.",
            "For `requests`/`invite`: `edge-01` or its Cloudflare tunnel is down.",
        ),
        remediation=(
            "Isolate DNS → Traefik → Authflair → Backend container; fix the broken layer and verify probe returns `probe_success == 1`.",
        ),
        stop_trigger="Escalate if `traefik`, `adguard`, or `auth.calzone.zone` is down globally.",
        keywords=("http", "dns", "502", "504", "unreachable", "down", "blackbox", "traefik", "adguard"),
    ),
    "ServiceProbeSlow": AlertEntry(
        name="ServiceProbeSlow",
        source="prometheus",
        severity="info",
        skill="performance-and-capacity",
        summary="Blackbox probe latency to `instance` exceeded 5 seconds for >=15m.",
        diagnose=(
            "Check host CPU/RAM/IOwait on `docker-01` (or `edge-01` for Plex/Seerr/Wizarr) and `nas` NFS latency.",
            "Check target container logs and `ContainerCPUThrottling` / `ContainerHighMemoryUsage`.",
        ),
        likely_causes=(
            "Heavy background job (backup, Frigate/Immich ML burst, ZFS scrub, rclone sync) saturating host CPU/disk.",
            "App DB lock contention or slow DNS/Authflair round-trip.",
        ),
        remediation=(
            "Confirm whether transient batch load or sustained bottleneck; tune resource limits/schedules via PR if recurring.",
        ),
        stop_trigger="Escalate if slowness correlates with NFS stalls or ZFS pool errors.",
        keywords=("slow", "latency", "timeout", "blackbox"),
    ),
    "TLSCertExpiringSoon": AlertEntry(
        name="TLSCertExpiringSoon",
        source="prometheus",
        severity="warning",
        skill="networking-dns-and-edge",
        summary="TLS/SSL certificate for `instance` expires in <14 days (ACME renewal failed).",
        diagnose=(
            f"`{DOCKER_SSH} 'docker logs traefik --since 24h | grep -iE \"acme|cert|error|cloudflare\" | tail -n 50'`",
            f"`{DOCKER_SSH} 'ls -la /docker-data/traefik/acme.json'` (must be file, mode 600).",
            "For `games.calzone.zone`: `ssh -i ~/.ssh/truenas root@192.168.99.30 'systemctl status acme-games.calzone.zone; journalctl -u acme-games.calzone.zone -n 40'`.",
        ),
        likely_causes=(
            "Cloudflare DNS-01 API token expired or lacks Zone:DNS:Edit permission.",
            "`acme.json` permissions wrong or Let's Encrypt rate limit / DNS propagation failure.",
        ),
        remediation=(
            "Fix Cloudflare DNS token (1Password `docker/traefik` or `secrets/games.yaml`) or `acme.json` permissions, then verify renewal.",
        ),
        stop_trigger="Escalate if Cloudflare API token rotation is required.",
        keywords=("ssl", "tls", "https", "certificate", "cert", "acme", "letsencrypt", "traefik"),
    ),
    "TLSCertExpired": AlertEntry(
        name="TLSCertExpired",
        source="prometheus",
        severity="critical",
        skill="networking-dns-and-edge",
        summary="TLS/SSL certificate for `instance` has EXPIRED; browsers and internal HTTPS clients will fail.",
        diagnose=(
            "Run the same Traefik / `acme-games` checks as `TLSCertExpiringSoon` immediately.",
            "Check `echo | openssl s_client -servername <host> -connect <ip>:443 2>/dev/null | openssl x509 -noout -dates`.",
        ),
        likely_causes=(
            "ACME DNS-01 renewal failed silently for >30 days (expired Cloudflare token or broken `acme.json`).",
            "Traefik/nginx did not reload renewed cert.",
        ),
        remediation=(
            "Fix ACME renewal error (token/permissions) and trigger cert issuance immediately (with user approval for live actions).",
        ),
        stop_trigger="Always notify user immediately — critical user-facing outage.",
        keywords=("ssl", "tls", "https", "certificate", "cert", "acme", "expired", "traefik"),
    ),

    # ── Prometheus: canary_alerts.yml ────────────────────────────────────────
    "ServiceBroken": AlertEntry(
        name="ServiceBroken",
        source="prometheus",
        severity="warning",
        skill="incident-triage",
        summary="Functional `canary` check failed for >=6m — the app cannot actually do its job even if its port answers.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker exec canary python -m canary verify --timeout 0'`",
            "`python3 scripts/ops/homelab-ops.py inventory --service <service>`",
            "`python3 scripts/ops/homelab-ops.py triage --service <service>`",
        ),
        likely_causes=(
            "App lost DB connection, NFS storage mount, downstream login (e.g., `*arr` → SABnzbd/qBittorrent, Maintainerr → Plex), or expired API key.",
            "For `qbittorrent/vpn`: `gluetun` VPN disconnected or leaking home IP!",
            "For `frigate/*`: camera offline, OpenVINO GPU detector wedged, or NFS recording stalled.",
            "For `cliproxyapi/models`: CLI subscription OAuth tokens expired.",
        ),
        remediation=(
            "Inspect exact failure `reason` from `canary_check_failure_info` + container logs; fix root cause or revert offending recent deploy.",
        ),
        stop_trigger="Escalate immediately if `qbittorrent/vpn` fails (IP leak risk) or a DB is corrupted.",
        keywords=("canary", "broken", "app", "vpn", "gluetun", "frigate", "immich", "radarr", "sonarr"),
    ),
    "CanaryDown": AlertEntry(
        name="CanaryDown",
        source="prometheus",
        severity="warning",
        skill="monitoring-and-aiops",
        summary="Prometheus cannot scrape `canary:9096` for >=10m; functional app monitoring is blind.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker ps -a --filter name=canary; docker logs --tail 60 canary'`",
        ),
        likely_causes=(
            "`canary` container crashed, OOM-killed, or failed a Python exception on startup after a deploy.",
            "Missing 1Password secret on deploy.",
        ),
        remediation=(
            "Fix `docker/canary/` error (run `cd docker/canary && python3 -m unittest discover -s tests`) and redeploy when asked.",
        ),
        stop_trigger="Escalate if live redeploy is needed.",
        keywords=("canary", "down", "scrape"),
    ),
    "CanaryStale": AlertEntry(
        name="CanaryStale",
        source="prometheus",
        severity="warning",
        skill="monitoring-and-aiops",
        summary="A specific `canary` check has not completed in >90 minutes (slowest DEEP checks run every 30m).",
        diagnose=(
            f"`{DOCKER_SSH} 'docker logs --tail 80 canary'`",
            "Check if one hanging HTTP call blocked the runner thread or a specific dependency is timing out.",
        ),
        likely_causes=(
            "Hung check timeout or deadlocked runner loop in `docker/canary/`.",
            "Target app hanging open TCP connections past expected timeout.",
        ),
        remediation=(
            "Identify hung check from canary logs, fix timeout/target issue, and restart `canary` when approved.",
        ),
        stop_trigger="Escalate before restarting containers on `docker-01`.",
        keywords=("canary", "stale", "hung"),
    ),

    # ── Prometheus: container_alerts.yml ─────────────────────────────────────
    "ContainerRestarting": AlertEntry(
        name="ContainerRestarting",
        source="prometheus",
        severity="warning",
        skill="docker-stack-lifecycle",
        summary="Container crashed/exited and was restarted by Docker's restart policy within the last 15m.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py triage --service <name>`",
            f"`{DOCKER_SSH} 'docker inspect <name> --format \"status={{{{.State.Status}}}} restarts={{{{.RestartCount}}}} oom={{{{.State.OOMKilled}}}} exit={{{{.State.ExitCode}}}}\"'`",
        ),
        likely_causes=(
            "OOM kill (`OOMKilled=true`, exit 137) — check `mem_limit`.",
            "Config/schema error after upgrade (e.g. Frigate `extra=forbid`, Immich migration mismatch).",
            "Missing dependency (DB, Redis, NFS mount, or 1Password env var).",
        ),
        remediation=(
            "Read exit code + logs: fix config/env/limit via PR, or revert breaking upgrade (check DB migration safety first!).",
        ),
        stop_trigger="Escalate if `immich_server` or a DB container is crash-looping after an upgrade.",
        keywords=("crash", "crashloop", "oom", "out of memory", "exit 137", "restart", "docker"),
    ),
    "CriticalContainerDown": AlertEntry(
        name="CriticalContainerDown",
        source="prometheus",
        severity="critical",
        skill="incident-triage",
        summary="One of the core containers (`traefik`, `prometheus`, `grafana`, `immich_server`, `paperless-webserver-1`, `netbox-server`, `frigate`, `immich_postgres`, `netbox-postgres`, `paperless-db-1`) disappeared from cAdvisor for >=2m.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py diagnose --service <name>` (the alert's `name` label says which container).",
            "Check container logs (`homelab-ops.py triage --service <name>`) and `dmesg -T | grep -i oom | tail -n 20`.",
        ),
        likely_causes=(
            "Container exited/stopped manually, OOM-killed, or failed during deploy/recreate.",
            "cAdvisor itself stopped reporting (check `docker ps --filter name=cadvisor`).",
        ),
        remediation=(
            "Inspect logs & exit reason immediately; confirm with user before restarting or rolling back.",
        ),
        stop_trigger="Critical service outage — always report immediately with exact container state and logs.",
        keywords=("down", "critical", "traefik", "prometheus", "grafana", "immich", "paperless", "netbox", "oom"),
    ),
    # ── Prometheus: exporter_alerts.yml ──────────────────────────────────────
    "ProxmoxMetricsMissing": AlertEntry(
        name="ProxmoxMetricsMissing",
        source="prometheus",
        severity="warning",
        skill="monitoring-and-aiops",
        summary="`pve-exporter` has returned nothing about the Proxmox host for >=10m. Dashboards are blank; the VMs themselves may be fine.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py diagnose --service pve-exporter`",
            "`python3 scripts/ops/homelab-ops.py mcp proxmox-ro get_nodes` (uses a different login, so it shows whether Proxmox itself answers).",
        ),
        likely_causes=(
            "`pve-exporter` is stopped, or Proxmox (`192.168.10.10:8006`) does not answer.",
            "The `prometheus@pve` API token was removed, expired, or lost its PVEAuditor role.",
        ),
        remediation=(
            "Proxmox down: treat that first. Token refused: the user makes a new one and updates `PVE_TOKEN_VALUE` in the 1Password item `monitoring` (`docs/runbooks/proxmox-unifi-metrics.md`).",
        ),
        stop_trigger="Escalate if Proxmox itself does not answer: every VM depends on it.",
        keywords=("proxmox", "pve", "pve-exporter", "metrics", "exporter", "token"),
    ),
    "UnifiMetricsMissing": AlertEntry(
        name="UnifiMetricsMissing",
        source="prometheus",
        severity="warning",
        skill="monitoring-and-aiops",
        summary="`unpoller` has returned nothing about the UniFi network for >=10m. Panels are blank; the network itself may be fine.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py diagnose --service unpoller`",
            "`python3 scripts/ops/homelab-ops.py mcp unifi unifi_get_network_health` (uses a different login, so it shows whether the gateway itself answers).",
        ),
        likely_causes=(
            "`unpoller` is stopped, or the gateway (`https://192.168.99.1`) does not answer.",
            "The gateway refuses the API key. `up{job=\"unifi\"}` stays 1 in that case, so don't conclude from `up` that the login works.",
        ),
        remediation=(
            "Key refused: the user makes a new one on the gateway and updates `UNIFI_API_KEY` in the 1Password item `monitoring` (`docs/runbooks/proxmox-unifi-metrics.md`).",
        ),
        stop_trigger="Escalate if the gateway itself does not answer.",
        keywords=("unifi", "unpoller", "metrics", "exporter", "gateway", "api key"),
    ),
    "ContainerHighMemoryUsage": AlertEntry(
        name="ContainerHighMemoryUsage",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Container memory (working set minus reclaimable active file cache) >85% of `mem_limit` for >=5m.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker stats --no-stream <name>'`",
            "Query 7-day trend of `(container_memory_working_set_bytes - container_memory_total_active_file_bytes) / container_spec_memory_limit_bytes` in Prometheus.",
            "Check container logs for memory leaks, stuck queues, or large scans/imports.",
        ),
        likely_causes=(
            "Legitimate workload growth exceeding `mem_limit` (needs right-sizing via PR).",
            "Memory leak in app or un-tuned `GOMEMLIMIT` / JVM / Python worker count.",
        ),
        remediation=(
            "Verify whether spike is transient or steady leak; raise `mem_limit` (or tune worker/cache settings) on a feature branch after confirming host RAM headroom.",
        ),
        stop_trigger="Escalate if container is approaching OOM kill on a database (`postgres`/`mariadb`) or `frigate`.",
        keywords=("oom", "out of memory", "ram", "memory", "mem_limit", "leak"),
    ),
    "ContainerCPUThrottling": AlertEntry(
        name="ContainerCPUThrottling",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Container hit CFS CPU throttling on >25% of periods for >=5m.",
        diagnose=(
            f"`{DOCKER_SSH} 'docker stats --no-stream <name>; docker inspect <name> --format \"cpus={{{{.HostConfig.NanoCpus}}}} quota={{{{.HostConfig.CpuQuota}}}}\"'`",
            "Check container logs for runaway loops, scanning, or FFmpeg/OpenCV software fallback.",
        ),
        likely_causes=(
            "Tight `cpus:` cap in compose file during legitimate burst (transcode, thumbnail gen, OCR).",
            "Frigate fell back to CPU or OpenCV spawned excessive threads (`OPENCV_FOR_THREADS_NUM`).",
        ),
        remediation=(
            "Eliminate root CPU waste first (load `performance-and-capacity`), or raise CPU quota via PR if workload is legitimate.",
        ),
        stop_trigger="Escalate if CPU spike indicates runaway/compromised process.",
        keywords=("cpu", "throttling", "cfs", "slow"),
    ),

    # ── Prometheus: node_alerts.yml ──────────────────────────────────────────
    "HighCPULoad": AlertEntry(
        name="HighCPULoad",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Host CPU utilization >80% for >=5m.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py triage --host <host>`",
            "`ssh -i ~/.ssh/truenas root@<host-ip> 'ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 15'`",
            f"On `docker-01`: `{DOCKER_SSH} 'docker stats --no-stream --format \"table {{{{.Name}}}}\\t{{{{.CPUPerc}}}}\\t{{{{.MemPerc}}}}\"'`.",
        ),
        likely_causes=(
            "Batch job: NixOS rebuild (`Wed` mornings or `pikiosk` ARM build on `gpu-host`), Immich ML, Paperless OCR, Backrest compression, ZFS scrub, or SnapRAID sync.",
            "Runaway container or Frigate GPU/VA-API regression.",
        ),
        remediation=(
            "Identify top process/container; if benign scheduled job, monitor until complete; if regression, fix via PR.",
        ),
        stop_trigger="Escalate if load causes SSH/service unresponsiveness.",
        keywords=("cpu", "load", "high cpu", "slow"),
    ),
    "HighMemoryLoad": AlertEntry(
        name="HighMemoryLoad",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Host memory usage >80% for >=5m (already subtracts ZFS ARC on `nas`; silenced on `pikiosk`).",
        diagnose=(
            "`ssh -i ~/.ssh/truenas root@<host-ip> 'free -h; swapon --show; ps -eo pid,pmem,rss,comm --sort=-rss | head -n 15'`",
            f"On `docker-01`: check `{DOCKER_SSH} 'docker stats --no-stream'` for containers without `mem_limit`.",
            f"On `nas`: verify ZFS ARC (`{NAS_SSH} 'cat /proc/spl/kstat/zfs/arcstats | grep -E \"^size |c_max \"'`) and `rclone`/SnapRAID processes.",
        ),
        likely_causes=(
            "Unbounded container or memory leak on `docker-01` / `games` / `gpu-host`.",
            "Simultaneous heavy jobs (e.g., `nixos-rebuild` on 1 GiB VM, or QEngine + browser/builds on `gpu-host`).",
        ),
        remediation=(
            "Identify top RSS consumer; add/adjust `mem_limit` or tune cache sizes via PR.",
        ),
        stop_trigger="Escalate if host is thrashing swap or kernel OOM killer is firing.",
        keywords=("oom", "out of memory", "ram", "memory", "swap"),
    ),
    "HighDiskUsage": AlertEntry(
        name="HighDiskUsage",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Non-media-branch ext4/xfs filesystem >85% full for >=5m.",
        diagnose=(
            "`ssh -i ~/.ssh/truenas root@<host-ip> 'df -h; du -xhd 2 / /var /docker-data 2>/dev/null | sort -hr | head -n 20'`",
            f"On `docker-01`: `{DOCKER_SSH} 'docker system df'`.",
            "Check Nix store size (`du -sh /nix/store`) and journal usage (`journalctl --disk-usage`).",
        ),
        likely_causes=(
            "Docker build cache / unused layers or large `/docker-data/` growth (Loki, Prometheus, archives, temp dumps).",
            "NixOS store awaiting weekly GC (`nix-collect-garbage --delete-older-than 14d`).",
            "Unrotated log file or leftover `/tmp/*.sql` restore file.",
        ),
        remediation=(
            "Identify largest directories first; clean verified temp files or run targeted GC ONLY with user approval. NEVER prune `quay.io/minio/minio` on `docker-01` or QEngine/llama.cpp on `gpu-host`!",
        ),
        stop_trigger="STOP before deleting any data under `/docker-data/`, `/home/amp/`, or running `docker system prune -a`.",
        keywords=("disk", "full", "storage", "space", "enospc"),
    ),
    "NFSMountError": AlertEntry(
        name="NFSMountError",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="An NFS Docker volume mount on `docker-01` reported a device error for >=1m (`nas` may be unreachable).",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py triage --host nas`",
            f"`{NAS_SSH} 'systemctl status nfs-server --no-pager; zpool status -x; mount | grep media'`",
            f"`{DOCKER_SSH} 'mount | grep nfs; dmesg -T | grep -i nfs | tail -n 30'`",
        ),
        likely_causes=(
            "`nas` VM (`192.168.99.10`) down, rebooted, or `nfs-server` restarted (90s grace stall).",
            "Underlying ZFS pool or mergerfs `/mnt/hdd-pool/media` unmounted on `nas`.",
            "VLAN 99 network interruption between `docker-01` and `nas`.",
        ),
        remediation=(
            "Restore `nas` / `nfs-server` / underlying mount first; many stale mounts then recover on their own.",
            "If `docker-01` still reports a stale handle: with user approval, stop EVERY container using the volume (`docker ps --filter volume=<volume>`), then start them again. Docker remounts on the first start. `deploy.sh` leaves unchanged containers running, so it does not help.",
        ),
        stop_trigger="Critical storage outage — escalate before rebooting `nas` or force-unmounting active DB/media mounts.",
        keywords=("nfs", "stale file handle", "estale", "nas down", "truenas", "mount"),
    ),
    "UnusualMemoryGrowth": AlertEntry(
        name="UnusualMemoryGrowth",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="Host available memory is dropping >10 MB/min for >=10m (ZFS ARC growth compensated; silenced on `pikiosk`).",
        diagnose=(
            "`ssh -i ~/.ssh/truenas root@<host-ip> 'free -h; ps -eo pid,pmem,rss,etime,comm --sort=-rss | head -n 15'`",
            "Inspect 1h memory slope per container in Prometheus (`deriv(container_memory_working_set_bytes[30m])`).",
        ),
        likely_causes=(
            "Active memory leak in a container or service.",
            "Large transient upload, model load (`gpu-host`), backup index, or Immich/Paperless batch import.",
        ),
        remediation=(
            "Confirm whether growth plateaus (batch job) or climbs linearly (leak); capture logs/metrics and fix or cap via PR.",
        ),
        stop_trigger="Escalate if available RAM drops below 10% and OOM kill is imminent.",
        keywords=("oom", "out of memory", "memory leak", "ram"),
    ),

    # ── Prometheus: storage_alerts.yml ───────────────────────────────────────
    "ZfsPoolUnhealthy": AlertEntry(
        name="ZfsPoolUnhealthy",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="A ZFS pool (`hdd-pool` or `ssd-pool`) on `nas` is not ONLINE (DEGRADED/FAULTED/SUSPENDED).",
        diagnose=(
            f"`{NAS_SSH} 'zpool status -v; zpool events -v | tail -n 30'`",
            f"Check SMART on any faulted/degraded member drive (`{NAS_SSH} 'smartctl -a /dev/<dev>'`).",
        ),
        likely_causes=(
            "Drive failure, HBA (`sas3416-hba`) link reset, or SATA/SAS cable error.",
            "Checksum errors during scrub or power interruption.",
        ),
        remediation=(
            "Capture full `zpool status -v` and `smartctl -a` output, verify latest offsite ChaMe S3 / B2 backups are intact, and coordinate drive/cable replacement with user.",
        ),
        stop_trigger="ALWAYS STOP & ESCALATE — never run `zpool clear`, `detach`, `replace`, or `import -f` without explicit user direction!",
        keywords=("zfs", "degraded", "faulted", "disk", "drive", "nas", "pool"),
    ),
    "ZfsPoolHighUsage": AlertEntry(
        name="ZfsPoolHighUsage",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="ZFS pool (`hdd-pool` or `ssd-pool`) on `nas` is >85% allocated (ZFS write performance degrades past ~85-90%).",
        diagnose=(
            f"`{NAS_SSH} 'zpool list; zfs list -o name,used,avail,refer,usedbysnapshots -s used'`",
            f"`{NAS_SSH} 'zfs list -t snapshot -o name,used -s used | tail -n 20'`",
        ),
        likely_causes=(
            "Sanoid snapshots pinning rotated backup churn (Proxmox/Veeam/Restic) or large deleted files.",
            "Growth in `ssd-pool/photos`, `ssd-pool/frigate`, or `hdd-pool/backups`.",
        ),
        remediation=(
            "Identify whether live data or snapshots consume space; adjust retention (`nix/modules/storage/snapshots.nix`) via PR or review cleanup with user.",
        ),
        stop_trigger="STOP before running `zfs destroy` on any dataset or snapshot.",
        keywords=("zfs", "full", "disk", "snapshot", "sanoid", "nas"),
    ),
    "SmartDriveUnhealthy": AlertEntry(
        name="SmartDriveUnhealthy",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="A physical drive on `nas` failed its SMART overall health self-assessment.",
        diagnose=(
            f"`{NAS_SSH} 'smartctl -a /dev/<dev>; zpool status -v; lsblk -o NAME,SERIAL,MODEL,SIZE,MOUNTPOINT'`",
        ),
        likely_causes=(
            "Imminent physical drive failure (attribute threshold exceeded).",
        ),
        remediation=(
            "Record drive serial number, pool role (ZFS vs SnapRAID data/parity), and latest backup status; escalate immediately for physical drive replacement.",
        ),
        stop_trigger="CRITICAL hardware failure — ALWAYS stop and escalate with drive serial, pool membership, and backup status.",
        keywords=("smart", "disk", "drive", "hdd", "ssd", "hardware", "replace", "nas"),
    ),
    "SmartDriveHighTemp": AlertEntry(
        name="SmartDriveHighTemp",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="A drive on `nas` exceeded 55C for >=10m.",
        diagnose=(
            f"`{NAS_SSH} 'smartctl -a /dev/<dev> | grep -i temp; sensors'`",
            "Check if a ZFS scrub, SnapRAID sync, or rclone backup is currently running.",
        ),
        likely_causes=(
            "Sustained heavy sequential I/O (scrub/SnapRAID) combined with poor chassis airflow or fan failure.",
        ),
        remediation=(
            "Report drive temperature, serial, active I/O workload, and fan/chassis status to user (physical airflow check).",
        ),
        stop_trigger="Escalate immediately if drive exceeds 60C (physical cooling issue).",
        keywords=("smart", "temp", "temperature", "overheat", "fan", "nas"),
    ),
    "SmartErrorLogGrew": AlertEntry(
        name="SmartErrorLogGrew",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="A drive on `nas` logged a NEW ATA error within the last 6h (historic entries are ignored).",
        diagnose=(
            f"`{NAS_SSH} 'smartctl -l error /dev/<dev> | head -n 45; smartctl -A /dev/<dev> | grep -iE \"Reallocated|Pending|Uncorrect|UDMA_CRC|Power_On_Hours\"'`",
            f"`{NAS_SSH} 'zpool status -v'`",
        ),
        likely_causes=(
            "New media read/write error on an aging drive (especially if Reallocated/Pending also moved).",
            "Transient SAS/SATA cable or HBA link glitch (check `UDMA_CRC_Error_Count`).",
        ),
        remediation=(
            "Compare newest error's power-on hour with current `Power_On_Hours`, correlate with `dmesg`/`zpool status`, and plan replacement if media errors exist.",
        ),
        stop_trigger="Escalate if paired with ZFS errors or rising Reallocated/Pending sectors.",
        keywords=("smart", "ata", "disk", "drive", "nas"),
    ),
    "SmartDiskErrorCountersIncreased": AlertEntry(
        name="SmartDiskErrorCountersIncreased",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="A critical SMART error counter (`Reallocated`, `Pending`, `Offline_Uncorrectable`, `Reported_Uncorrect`, or `UDMA_CRC`) increased within 6h.",
        diagnose=(
            f"`{NAS_SSH} 'smartctl -a /dev/<dev>; zpool status -v'`",
            "Check WHICH attribute increased (`attribute_name` label).",
        ),
        likely_causes=(
            "`Reallocated_Sector_Ct` / `Current_Pending_Sector` / `Offline_Uncorrectable` / `Reported_Uncorrect`: failing disk media.",
            "`UDMA_CRC_Error_Count`: loose/faulty SAS/SATA cable or backplane port (media may be fine).",
        ),
        remediation=(
            "Media counter growth: verify backups/SnapRAID parity and schedule drive replacement. UDMA_CRC growth: report cable/backplane inspection to user.",
        ),
        stop_trigger="Always escalate hardware replacement / cable reseating to user.",
        keywords=("smart", "udma", "crc", "cable", "reallocated", "pending", "disk", "drive", "nas"),
    ),
    "NasExporterDown": AlertEntry(
        name="NasExporterDown",
        source="prometheus",
        severity="warning",
        skill="storage-nas-and-backups",
        summary="Prometheus cannot scrape `nas-node` (:9100), `nas-zfs` (:9134), or `nas-smartctl` (:9633) for >=5m.",
        diagnose=(
            "`python3 scripts/ops/homelab-ops.py triage --host nas`",
            f"`{NAS_SSH} 'systemctl status prometheus-node-exporter prometheus-zfs-exporter prometheus-smartctl-exporter --no-pager'`",
            f"Test from `docker-01`: `{DOCKER_SSH} 'curl -fsS -o /dev/null -w \"%{{http_code}}\\n\" http://192.168.99.10:9100/metrics'`.",
        ),
        likely_causes=(
            "Specific exporter unit crashed or hung (e.g., `smartctl_exporter` blocked on a wedged drive!).",
            "`nas` unreachable on VLAN 99 or firewall rule changed.",
        ),
        remediation=(
            "Inspect failing exporter unit journal (`journalctl -u <exporter> -n 50`); check for hung disk I/O before restarting exporter.",
        ),
        stop_trigger="Escalate if `nas` itself is down or `smartctl` hangs on a failing physical disk.",
        keywords=("nas down", "truenas down", "exporter", "scrape", "nas"),
    ),
    "MediaPoolHighUsage": AlertEntry(
        name="MediaPoolHighUsage",
        source="prometheus",
        severity="warning",
        skill="performance-and-capacity",
        summary="SnapRAID/mergerfs pool `/mnt/hdd-pool/media` on `nas` is >90% full for >=15m.",
        diagnose=(
            f"`{NAS_SSH} 'df -h /mnt/hdd-pool/media /mnt/media-disks/*'`",
            "Check Maintainerr / Radarr / Sonarr cleanup rules and recent large downloads.",
        ),
        likely_causes=(
            "Normal media library growth approaching disk pool capacity.",
            "Maintainerr cleanup stopped or stuck large imports in download folders.",
        ),
        remediation=(
            "Report per-disk usage and largest subfolders; clean up via Maintainerr/Radarr/Sonarr or plan disk expansion. Never `rm` media files by hand.",
        ),
        stop_trigger="STOP before deleting any files under `/mnt/hdd-pool/media`.",
        keywords=("media", "mergerfs", "snapraid", "full", "disk", "nas"),
    ),
    "MediaPoolUnmounted": AlertEntry(
        name="MediaPoolUnmounted",
        source="prometheus",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="`fuse.mergerfs` is NOT mounted at `/mnt/hdd-pool/media` while `nas` is up (breaks Plex, `*arr`, ebooks, and pauses guarded offsite media syncs).",
        diagnose=(
            f"`{NAS_SSH} 'systemctl status mnt-hdd\\\\x2dpool-media.mount --no-pager; mount | grep -E \"media|mergerfs\"; dmesg -T | grep -iE \"xfs|mergerfs|i/o error\" | tail -n 30'`",
            "Check every individual `/mnt/media-disks/*` mount and `.mergerfs.branch` sentinel file.",
        ),
        likely_causes=(
            "One underlying XFS data disk failed to mount or shut down on I/O error.",
            "`mergerfs` crashed or mount unit failed after boot/switch.",
        ),
        remediation=(
            "Check individual XFS disks and `dmesg` first (do NOT blindly remount a corrupted XFS disk); escalate if disk I/O errors appear.",
        ),
        stop_trigger="CRITICAL — STOP & ESCALATE if `dmesg` shows XFS shutdown/corruption or physical disk I/O errors.",
        keywords=("media", "mergerfs", "snapraid", "xfs", "unmounted", "nas down"),
    ),
}


# ── Systemd OnFailure / ZFS ZED / smartd Discord Alerts ──────────────────────
# Sent directly by NixOS hosts via `homelab-notify` (nix/modules/common/alerts.nix).

SYSTEMD_ALERTS: dict[str, AlertEntry] = {
    "homelab-snapraid-sync": AlertEntry(
        name="homelab-snapraid-sync",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Daily 04:00 guarded SnapRAID parity sync failed on `nas` (often the 250-file deletion/update safety guard or a missing disk sentinel).",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u homelab-snapraid-sync -n 80 --no-pager'`",
            f"`{NAS_SSH} 'snapraid status; snapraid diff | tail -n 40'`",
            "Verify every `/mnt/media-disks/{parity1,data1,data2,data3}` is mounted and `.mergerfs.branch` is readable.",
        ),
        likely_causes=(
            "More than 250 files were removed or updated since last sync (`deleteThreshold=250` / `updateThreshold=250` guard tripped intentionally!).",
            "An underlying XFS/ext4 disk failed to mount or returned EIO on `.mergerfs.branch`.",
            "Another SnapRAID process held `/run/homelab-snapraid.lock` or parity disk ran out of space (`minFreeSpace=250G`).",
        ),
        remediation=(
            "If the 250-file guard tripped: inspect `snapraid diff` with the user to confirm deletions/updates were intentional (e.g. Maintainerr cleanup or library reorg), then ONLY with user approval run `flock /run/homelab-snapraid.lock snapraid sync` on `nas`.",
            "If disk I/O error or missing disk: DO NOT run `snapraid sync` (would overwrite parity with missing data!) — escalate for disk replacement & `snapraid fix`.",
        ),
        stop_trigger="NEVER run `snapraid sync` to clear a 250-file guard until the user confirms deletions were intentional and all disks are healthy!",
        keywords=("snapraid", "250", "parity", "media-pool", "systemd", "nas"),
    ),
    "homelab-snapraid-scrub": AlertEntry(
        name="homelab-snapraid-scrub",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Weekly Sunday 05:00 SnapRAID bitrot scrub failed on `nas`.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u homelab-snapraid-scrub -n 80 --no-pager'`",
            f"`{NAS_SSH} 'snapraid status'`",
        ),
        likely_causes=(
            "Silent data corruption / bad blocks detected on a data or parity disk.",
            "Disk mount or sentinel failure, or un-synced array changes.",
        ),
        remediation=(
            "Check `snapraid status` and SMART on all media disks; escalate to user for `snapraid -e fix` or disk replacement if bad blocks exist.",
        ),
        stop_trigger="STOP & ESCALATE if scrub reports silent data errors (`bad blocks`) or SMART errors.",
        keywords=("snapraid", "scrub", "bitrot", "systemd", "nas"),
    ),
    "rclone-sync-ssd-chame": AlertEntry(
        name="rclone-sync-ssd-chame",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Daily 00:00 offsite rclone sync of `ssd-pool` (`apps`, `nas-data`, `photos`) to ChaMe S3 (`nas-01` `100.126.242.19:9000`) failed.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u rclone-sync-ssd-chame -n 80 --no-pager'`",
            f"`{NAS_SSH} 'tailscale status | grep nas-01'`",
        ),
        likely_causes=(
            "Offsite peer `nas-01` (`100.126.242.19:9000`) offline, unreachable over Tailscale, or out of disk space.",
            "S3 credentials in `secrets/nas.yaml` rejected or transient network reset.",
        ),
        remediation=(
            "Confirm `nas-01` Tailscale reachability and exact rclone error; re-run or wait for next daily timer once remote is back.",
        ),
        stop_trigger="Escalate before modifying rclone filters or running manual sync without `--dry-run`.",
        keywords=("rclone", "offsite", "chame", "s3", "backup", "systemd", "nas"),
    ),
    "rclone-sync-hdd-chame": AlertEntry(
        name="rclone-sync-hdd-chame",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Daily 02:00 offsite rclone sync of `hdd-pool/backups` & personal videos to ChaMe S3 failed.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u rclone-sync-hdd-chame -n 80 --no-pager'`",
            "Check whether the failure occurred in the backups sync OR the media-pool sentinel guard / `--max-delete 25` check.",
        ),
        likely_causes=(
            "`nas-01` (`100.126.242.19:9000`) unreachable or out of space.",
            "Media-pool guard aborted because a mergerfs branch was unmounted or >25 personal video files changed (`--max-delete 25`).",
        ),
        remediation=(
            "Verify `nas-01` and `/mnt/hdd-pool/media` branch health before retrying.",
        ),
        stop_trigger="NEVER bypass the media-pool guard or `--max-delete 25` without verifying the source files first.",
        keywords=("rclone", "offsite", "chame", "s3", "backup", "systemd", "nas"),
    ),
    "rclone-sync-ssd-b2": AlertEntry(
        name="rclone-sync-ssd-b2",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Weekly Sunday 01:00 offsite rclone sync of `ssd-pool` to Backblaze B2 failed.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u rclone-sync-ssd-b2 -n 80 --no-pager'`",
        ),
        likely_causes=(
            "Backblaze B2 API error, key/bucket cap exceeded, or WAN outage.",
        ),
        remediation=(
            "Inspect exact B2 error code in journal; verify B2 key/caps if 401/403.",
        ),
        stop_trigger="Escalate if B2 billing cap or credential rotation is needed.",
        keywords=("rclone", "offsite", "b2", "backblaze", "backup", "systemd", "nas"),
    ),
    "rclone-sync-hdd-b2": AlertEntry(
        name="rclone-sync-hdd-b2",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Weekly Sunday 03:00 offsite rclone sync of `hdd-pool` backups & personal videos to Backblaze B2 failed.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u rclone-sync-hdd-b2 -n 80 --no-pager'`",
        ),
        likely_causes=(
            "Backblaze B2 API/cap/network error, or media-pool sentinel / `--max-delete 25` guard tripped.",
        ),
        remediation=(
            "Inspect journal to distinguish B2 error vs media-pool guard; fix root cause before re-running.",
        ),
        stop_trigger="NEVER bypass the media-pool guard or `--max-delete 25`.",
        keywords=("rclone", "offsite", "b2", "backblaze", "backup", "systemd", "nas"),
    ),
    "nixos-upgrade": AlertEntry(
        name="nixos-upgrade",
        source="systemd",
        severity="error",
        skill="nixos-host-ops",
        summary="Scheduled Wednesday `nixos-upgrade.service` failed on a NixOS host.",
        diagnose=(
            "`ssh -i ~/.ssh/truenas root@<host-ip> 'journalctl -u nixos-upgrade -n 80 --no-pager'`",
            "Check `df -h / /boot` and `free -h` on the host (small 1 GiB VMs need swap active).",
        ),
        likely_causes=(
            "Transient GitHub / cache.nixos.org fetch failure during rebuild.",
            "Insufficient disk/RAM/swap or broken module evaluation on `main`.",
            "Service failed to restart cleanly during `nixos-rebuild switch`.",
        ),
        remediation=(
            "Evaluate the host locally (`nix eval --raw .#nixosConfigurations.<host>.config.system.build.toplevel.drvPath`) and fix broken config via PR, or re-run `make deploy-<host>` when asked.",
        ),
        stop_trigger="Escalate if the host is left in a degraded state or requires a manual reboot on `nas`/`gpu-host`.",
        keywords=("nixos", "autoupgrade", "upgrade", "rebuild", "systemd", "wednesday"),
    ),
    "edge-stack": AlertEntry(
        name="edge-stack",
        source="systemd",
        severity="error",
        skill="networking-dns-and-edge",
        summary="Nightly 04:00 `edge-stack.service` (pulling `docker/edge/` on `edge-01`) failed.",
        diagnose=(
            f"`{EDGE_SSH} 'journalctl -u edge-stack -n 80 --no-pager; docker ps -a'`",
        ),
        likely_causes=(
            "Plex was unreachable when checking active streams (`Cannot tell whether anyone is watching Plex`).",
            "Image pull failed, NFS mount from `nas` stalled, or one container in `docker/edge/` failed to start.",
        ),
        remediation=(
            "Check exact failing service in `journalctl -u edge-stack`; fix compose/NFS issue and test with `systemctl start edge-stack` (or `edge-stack-apply --force` ONLY with user approval).",
        ),
        stop_trigger="Escalate before running `edge-stack-apply --force` (interrupts active Plex streams).",
        keywords=("edge-01", "plex", "seerr", "wizarr", "cloudflared", "systemd"),
    ),
    "pikiosk-update": AlertEntry(
        name="pikiosk-update",
        source="systemd",
        severity="error",
        skill="edge-devices-and-home",
        summary="Weekly Wednesday 05:45 `pikiosk-update.service` on `gpu-host` failed to build or push to `pikiosk`.",
        diagnose=(
            "`journalctl -u pikiosk-update -n 80 --no-pager` (on `gpu-host`)",
            "`python3 scripts/ops/homelab-ops.py triage --host pikiosk`",
        ),
        likely_causes=(
            "`pikiosk` Wi-Fi was wedged or unreachable over Tailscale (`100.86.212.93`).",
            "Binary cache (`nixos-raspberrypi.cachix.org` or GitHub `nix-cache` release) missed and ARM build timed out.",
            "Kernel reboot check timed out waiting for Pi to return.",
        ),
        remediation=(
            "Check `pikiosk` reachability and `nix-cache.yml` CI status; prefer wired USB Ethernet for large manual `make deploy-pikiosk` pushes.",
        ),
        stop_trigger="STOP before flashing or forcing a reboot on `pikiosk` if Wi-Fi is unstable.",
        keywords=("pikiosk", "pi", "raspberry", "update", "systemd", "gpu-host"),
    ),
    "sanoid": AlertEntry(
        name="sanoid",
        source="systemd",
        severity="error",
        skill="storage-nas-and-backups",
        summary="Hourly `sanoid.service` ZFS snapshot/prune run failed on `nas`.",
        diagnose=(
            f"`{NAS_SSH} 'journalctl -u sanoid -n 60 --no-pager; zpool status -x; zfs list -t snapshot | tail -n 20'`",
        ),
        likely_causes=(
            "A dataset in `nix/modules/storage/snapshots.nix` is missing/unmounted, or ZFS pool is degraded/full.",
        ),
        remediation=(
            "Inspect exact Sanoid error and dataset state on `nas`.",
        ),
        stop_trigger="STOP before destroying ZFS snapshots or modifying pools.",
        keywords=("sanoid", "zfs", "snapshot", "systemd", "nas"),
    ),
    "tailscaled": AlertEntry(
        name="tailscaled",
        source="systemd",
        severity="error",
        skill="networking-dns-and-edge",
        summary="Tailscale daemon failed on a NixOS host (subnet routing / Tailscale SSH / remote access affected).",
        diagnose=(
            "`ssh -i ~/.ssh/truenas root@<host-lan-ip> 'systemctl status tailscaled --no-pager; journalctl -u tailscaled -n 60 --no-pager; tailscale status'`",
        ),
        likely_causes=(
            "Node key expired (`Disable key expiry` not enabled in Tailscale admin console!), DNS failure, or daemon crash.",
        ),
        remediation=(
            "If key expired: user re-authenticates via Tailscale admin / `tailscale up` and ensures key expiry is disabled on server nodes.",
        ),
        stop_trigger="Escalate if `tailscale-home` (`192.168.99.20`) is down (breaks remote subnet routing to VLANs 10/30/99).",
        keywords=("tailscale", "vpn", "subnet", "key expiry", "systemd"),
    ),
    "zed-discord-notify": AlertEntry(
        name="zed-discord-notify",
        source="systemd",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="ZFS Event Daemon (ZED) posted a critical ZFS pool/vdev event from `nas` to Discord.",
        diagnose=(
            f"`{NAS_SSH} 'zpool status -v; zpool events -v | tail -n 40'`",
        ),
        likely_causes=(
            "ZFS checksum/read/write error, vdev fault/degrade, or scrub completion with errors.",
        ),
        remediation=(
            "Capture `zpool status -v` and SMART stats on affected disk(s); escalate to user for physical disk/cable action.",
        ),
        stop_trigger="ALWAYS STOP & ESCALATE before any mutating `zpool` command.",
        keywords=("zfs", "zed", "checksum", "degraded", "nas"),
    ),
    "smartd-discord-notify": AlertEntry(
        name="smartd-discord-notify",
        source="systemd",
        severity="critical",
        skill="storage-nas-and-backups",
        summary="`smartd` on `nas` posted a SMART disk alert directly to Discord.",
        diagnose=(
            f"`{NAS_SSH} 'smartctl -a /dev/<dev>; zpool status -v; lsblk -o NAME,SERIAL,MODEL,SIZE'`",
        ),
        likely_causes=(
            "Failing SMART self-test, temperature spike, or rising pending/reallocated/offline sectors.",
        ),
        remediation=(
            "Capture drive serial, SMART attributes, and pool membership (ZFS vs SnapRAID); escalate to user.",
        ),
        stop_trigger="ALWAYS STOP & ESCALATE — hardware disk failure.",
        keywords=("smart", "smartd", "disk", "drive", "nas"),
    ),
}

ALL_ALERTS: dict[str, AlertEntry] = {**ALERTS, **SYSTEMD_ALERTS}


def lookup(name: str) -> AlertEntry | None:
    """Case-insensitive exact lookup across Prometheus, Loki, and systemd alerts."""
    if name in ALL_ALERTS:
        return ALL_ALERTS[name]
    low = name.lower().removesuffix(".service")
    for key, entry in ALL_ALERTS.items():
        if key.lower() == low:
            return entry
    return None


def search(keyword: str) -> list[AlertEntry]:
    """Multi-term search across alert names, summaries, causes, skills, and aliases."""
    q = keyword.lower().strip()
    if not q:
        return list(ALL_ALERTS.values())
    tokens = [t for t in re.split(r"[\s/_-]+", q) if t]
    scored: list[tuple[int, AlertEntry]] = []
    for entry in ALL_ALERTS.values():
        blob = " ".join([
            entry.name,
            entry.source,
            entry.severity,
            entry.skill,
            entry.summary,
            *entry.keywords,
            *entry.likely_causes,
        ]).lower()
        if q in blob:
            scored.append((100, entry))
        elif tokens and all(tok in blob for tok in tokens):
            scored.append((50, entry))
    scored.sort(key=lambda x: (-x[0], x[1].name))
    return [e for _, e in scored]
