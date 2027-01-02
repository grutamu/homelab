"""Deterministic, strictly read-only live troubleshooting probes for ai-ops.

When an alert fires, Python (NEVER the LLM) picks the matching read-only probes
for every real alert rule in docker/monitoring/{prometheus,loki}/rules/ and runs:
  1. Local MCP servers on `172.30.100.0/24` (`proxmox-ro`, `unifi`, `adguard`,
     `netbox`, `grafana`) via `mcp_client.call_tool()` (hard-coded read-only allowlist).
  2. Dedicated forced-command read-only SSH (`homelab-ro`, key mounted at
     `/run/secrets/aiops/id_ed25519` from stable `/var/lib/aiops-ro`), sending
     ONLY named RPC requests (`ro-probe <probe_name> [validated-args...]`) to
     `homelab-ro-ssh-wrapper` (ZERO shell parsing, ZERO bash on target hosts!).
     Direct SSH to DMZ `edge-01` is deliberately omitted.

Every dynamic label interpolated into a probe argument is strictly regex-validated,
and all probe outputs are comprehensively secret-redacted before leaving this module.
"""

from __future__ import annotations

import datetime as dt
import re
import shlex
import shutil
import subprocess
from pathlib import Path

from . import mcp_client
from .common import STATE_DIR, clip, env, log

HOSTS: dict[str, str] = {
    "nas": "192.168.99.10",
    "docker-01": "192.168.99.41",
    "tailscale-home": "192.168.99.20",
    "adguard": "192.168.99.5",
    "games": "192.168.99.30",
}
# No login on purpose. gpu-host and pikiosk use Tailscale SSH, which ignores the
# forced-command key, so access would mean a full root shell. edge-01 is the DMZ.
# Their metrics and logs still reach ai-ops.
NO_SSH_HOSTS: dict[str, str] = {
    "gpu-host": "100.123.167.70",
    "pikiosk": "100.86.212.93",
    "edge-01": "192.168.30.10",
}

# Exact routing sets matching every real alert name in docker/monitoring/ rules!
NFS_ALERTS = frozenset({"NFSMountError"})
CONTAINER_ALERTS = frozenset({
    "ServiceBroken",
    "CanaryDown",
    "CanaryStale",
    "ContainerRestarting",
    "CriticalContainerDown",
    "ContainerHighMemoryUsage",
    "ContainerCPUThrottling",
})
NAS_STORAGE_ALERTS = frozenset({
    "ZfsPoolUnhealthy",
    "ZfsPoolHighUsage",
    "SmartDriveUnhealthy",
    "SmartDriveHighTemp",
    "SmartErrorLogGrew",
    "SmartDiskErrorCountersIncreased",
    "NasExporterDown",
    "MediaPoolHighUsage",
    "MediaPoolUnmounted",
})
BACKUP_ALERTS = frozenset({
    "BackupNeverRan",
    "BackupStale",
    "BackupFailed",
    "RepoMaintenanceFailed",
    "BackrestDown",
})
NETWORK_TLS_ALERTS = frozenset({
    "ServiceProbeDown",
    "ServiceProbeSlow",
    "TLSCertExpiringSoon",
    "TLSCertExpired",
})
AUTHFLAIR_ALERTS = frozenset({
    "AuthflairKeyExpiringSoon",
    "AuthflairKeyRefused",
    "AuthflairKeyCheckStale",
})
# alert -> (its exporter, a question to the same system through another login)
EXPORTER_ALERTS = {
    "ProxmoxMetricsMissing": ("pve-exporter", ("proxmox-ro", "get_nodes")),
    "UnifiMetricsMissing": ("unpoller", ("unifi", "unifi_get_network_health")),
}
EDGE_ALERTS = frozenset({"EdgeBlockedAttempt", "EdgeAlarmSilent"})
# canary's `stack` label -> where it runs, for apps that aren't on docker-01
OTHER_HOST_STACKS = {"edge": "edge-01", "home-assistant": "the Home Assistant appliance"}
HOST_RESOURCE_ALERTS = frozenset({
    "HighCPULoad",
    "HighMemoryLoad",
    "HighDiskUsage",
    "UnusualMemoryGrowth",
})

ALL_ROUTED_ALERTS = (
    NFS_ALERTS
    | CONTAINER_ALERTS
    | NAS_STORAGE_ALERTS
    | BACKUP_ALERTS
    | NETWORK_TLS_ALERTS
    | AUTHFLAIR_ALERTS
    | EDGE_ALERTS
    | EXPORTER_ALERTS.keys()
    | HOST_RESOURCE_ALERTS
)

SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.@-]{0,80}$")
SAFE_EXPORT_PATH_RE = re.compile(r"^/mnt/(?:hdd-pool|ssd-pool|media-disks)(?:/[A-Za-z0-9_.-]+)*$")
SAFE_DEV_RE = re.compile(r"^/dev/(?:sd[a-z]{1,2}|nvme\d+n\d+)$")
DOCKER_VOL_RE = re.compile(r"^/var/lib/docker/volumes/([A-Za-z0-9][A-Za-z0-9_.-]{0,80})/_data/?$")


def _ssh_key_path() -> Path | None:
    if env("AI_OPS_PROBES_ENABLED", "true").lower() in ("0", "false", "no", "off"):
        return None
    raw = env("AI_OPS_RO_SSH_KEY", "/run/secrets/aiops/id_ed25519")
    p = Path(raw)
    return p if p.is_file() else None


_UTC_STAMP_RE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?Z(?=\s|$)", re.M)


def _local_times(text: str) -> str:
    """Docker's UTC stamp at the start of a log line → local time and age.

    The logs, alerts and digests are in local time. Given a bare UTC stamp, the
    model took errors from six hours ago for current ones.
    """
    now = dt.datetime.now(dt.timezone.utc)

    def local(m: re.Match[str]) -> str:
        try:
            when = dt.datetime.fromisoformat(m.group(1)).replace(tzinfo=dt.timezone.utc)
        except ValueError:
            return m.group(0)
        minutes = max(0, (now - when).total_seconds() / 60)
        age = f"{minutes:.0f} min" if minutes < 120 else f"{minutes / 60:.0f} h" if minutes < 2880 else f"{minutes / 1440:.0f} days"
        return f"{when.astimezone():%Y-%m-%d %H:%M:%S} ({age} ago)"

    return _UTC_STAMP_RE.sub(local, text)


def build_ro_probe_command(probe_name: str, *args: str) -> str:
    """Build a shell-free `ro-probe <name> [args...]` RPC string for homelab-ro-ssh-wrapper."""
    tokens = ["ro-probe", probe_name, *[a for a in args if a]]
    return " ".join(shlex.quote(t) for t in tokens)


def _run_ssh_ro_probe(host: str, probe_name: str, *args: str, timeout: int = 14) -> dict:
    """Invoke one named read-only probe via the dedicated homelab-ro forced-command key."""
    if host in NO_SSH_HOSTS:
        return {"ok": False, "source": f"ssh:{host}", "output": "", "error": "ai-ops has no SSH access to this host, on purpose"}
    if host not in HOSTS:
        return {"ok": False, "source": f"ssh:{host}", "output": "", "error": f"host `{host}` not in allowed SSH targets"}
    key = _ssh_key_path()
    if key is None:
        return {"ok": False, "source": f"ssh:{host}", "output": "", "error": "read-only SSH key not mounted"}
    if not shutil.which("ssh"):
        return {"ok": False, "source": f"ssh:{host}", "output": "", "error": "ssh client binary missing"}

    known_hosts = STATE_DIR / "known_hosts"
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
    except OSError:
        known_hosts = Path("/tmp/aiops_known_hosts")

    rpc_cmd = build_ro_probe_command(probe_name, *args)
    ip = HOSTS[host]
    argv = [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=6",
        "-o", "IdentityAgent=none",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", f"UserKnownHostsFile={known_hosts}",
        "-i", str(key),
        f"root@{ip}",
        rpc_cmd,
    ]
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        stdout = _local_times(mcp_client.redact_secrets((proc.stdout or "").strip()))
        stderr = mcp_client.redact_secrets((proc.stderr or "").strip())
        # `canary verify` exits 1 when a check fails. That is the answer, not a failed probe.
        reported = probe_name == "docker-canary" and proc.returncode == 1 and re.search(r"\b\d+ of \d+ checks pass\b", stdout)
        if proc.returncode == 0 or reported:
            return {"ok": True, "source": f"ssh:{host}/{probe_name}", "output": clip(stdout, 2600), "error": ""}
        return {
            "ok": False,
            "source": f"ssh:{host}/{probe_name}",
            "output": clip(stdout, 800),
            "error": clip(stderr or f"exit {proc.returncode}", 240),
        }
    except subprocess.TimeoutExpired:
        return {"ok": False, "source": f"ssh:{host}/{probe_name}", "output": "", "error": f"ssh timed out after {timeout}s"}
    except OSError as exc:
        return {"ok": False, "source": f"ssh:{host}/{probe_name}", "output": "", "error": str(exc)}


def _one_line_per_item(text: str) -> str:
    """Join "nas (ID: 105)" with its indented "- Status: RUNNING" lines, so each line makes sense alone."""
    out: list[str] = []
    for raw in str(text or "").splitlines():
        detail = re.match(r"^\s+[-•*]\s+(.*\S)", raw)
        if detail and out and not out[-1].endswith(":"):
            out[-1] += f"; {detail.group(1)}"
        elif raw.strip():
            out.append(raw.rstrip())
    return "\n".join(out)


def _run_mcp_probe(server: str, tool: str, arguments: dict | None = None) -> dict:
    if env("AI_OPS_MCP_PROBES_ENABLED", "true").lower() in ("0", "false", "no", "off"):
        return {"ok": False, "source": f"mcp:{server}/{tool}", "output": "", "error": "MCP probes disabled"}
    res = mcp_client.call_tool(server, tool, arguments or {}, timeout=12, max_chars=1600)
    return {
        "ok": res["ok"],
        "source": f"mcp:{server}/{tool}",
        "output": _one_line_per_item(res["output"]),
        "error": res["error"],
    }


def _safe_name(val: str) -> str:
    val = (val or "").strip()
    return val if SAFE_NAME_RE.match(val) else ""


def _extract_nas_export_path(device_label: str) -> str:
    raw = (device_label or "").strip()
    if ":" in raw:
        raw = raw.split(":", 1)[1]
    raw = raw.rstrip("/")
    if ".." in raw:
        return ""
    return raw if SAFE_EXPORT_PATH_RE.match(raw) else ""


def _extract_docker_volume(mountpoint_label: str) -> str:
    m = DOCKER_VOL_RE.match((mountpoint_label or "").strip())
    return m.group(1) if m else ""


def _resolve_target_host(labels: dict) -> str:
    host = (labels.get("host") or labels.get("device") or "").strip()
    if host in HOSTS or host in NO_SSH_HOSTS:
        return host
    job = (labels.get("job") or "").strip()
    if job in ("node-exporter", "cadvisor", "prometheus", "traefik", "backrest", "canary"):
        return "docker-01"
    for name in (*HOSTS, *NO_SSH_HOSTS):
        if job.startswith(name):
            return name
    # HighCPULoad averages over the CPUs, which leaves only `instance`
    address = (labels.get("instance") or "").strip().rsplit(":", 1)[0]
    if address in ("node-exporter", "cadvisor"):
        return "docker-01"
    return next((name for name, ip in {**HOSTS, **NO_SSH_HOSTS}.items() if ip == address), "")


def _add_restart_timing(probe: dict, starts_at: str) -> dict:
    """Say how long before the alert nfs-server last started. The model should not have to do time-zone arithmetic."""
    m = re.search(r"^nfs-server is \w+, last started .*\(unix (\d+)\)$", probe["output"], re.M)
    try:
        alert_ts = dt.datetime.fromisoformat(starts_at.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return probe
    if not (probe["ok"] and m):
        return probe
    gap = alert_ts - int(m.group(1))
    span = f"{abs(gap):.0f} seconds" if abs(gap) < 120 else f"{abs(gap) / 60:.0f} minutes" if abs(gap) < 7200 else f"{abs(gap) / 3600:.0f} hours"
    if gap < 0:
        note = f"nfs-server started again {span} AFTER this alert began"
    elif gap <= 900:
        note = f"nfs-server restarted {span} BEFORE this alert began, which by itself explains a stale NFS mount"
    else:
        note = f"nfs-server had been running for {span} when this alert began, so a restart is not the cause"
    return {**probe, "output": f"{note}\n{probe['output']}"}


def _probe_nfs_mount_error(labels: dict, starts_at: str = "") -> list[dict]:
    export_path = _extract_nas_export_path(labels.get("device", ""))
    vol_name = _extract_docker_volume(labels.get("mountpoint", ""))
    return [
        {
            "label": "nas: NFS server, target path, mergerfs & journal",
            **_add_restart_timing(_run_ssh_ro_probe("nas", "nas-nfs", export_path), starts_at),
        },
        {
            "label": f"docker-01: volume `{vol_name or 'nfs'}`, the containers using it & dmesg",
            **_run_ssh_ro_probe("docker-01", "docker-nfs-volume", vol_name or "nfs"),
        },
        {
            "label": "proxmox-ro: VM statuses (nas / docker-01)",
            **_run_mcp_probe("proxmox-ro", "get_vms"),
        },
    ]


def _probe_container_or_service(alertname: str, labels: dict) -> list[dict]:
    findings: list[dict] = []
    container = _safe_name(labels.get("name") or labels.get("container") or labels.get("service") or "")
    elsewhere = OTHER_HOST_STACKS.get(labels.get("stack") or "")
    if alertname in ("CanaryDown", "CanaryStale"):
        container, elsewhere = "canary", None  # the checker itself is the problem
    if elsewhere:
        findings.append({
            "label": f"container `{container}`", "ok": False, "source": "ai-ops", "output": "",
            "error": f"it runs on {elsewhere}, not docker-01, and ai-ops has no login there on purpose",
        })
        if elsewhere == "edge-01":
            findings.append({"label": "proxmox-ro: VM statuses (edge-01)", **_run_mcp_probe("proxmox-ro", "get_vms")})
    elif container:
        findings.append({
            "label": f"docker-01: container `{container}` state, stats & error logs",
            **_run_ssh_ro_probe("docker-01", "docker-container-diag", container),
        })
    if alertname in ("ServiceBroken", "CanaryDown", "CanaryStale", "CriticalContainerDown"):
        findings.append({
            "label": "docker-01: canary live verification",
            **_run_ssh_ro_probe("docker-01", "docker-canary", timeout=25),
        })
    return findings


def _probe_nas_storage(alertname: str, labels: dict) -> list[dict]:
    dev = (labels.get("device") or "").strip()
    if dev and not dev.startswith("/dev/"):
        dev = f"/dev/{dev}"
    safe_dev = dev if SAFE_DEV_RE.match(dev) else ""
    findings = [{
        "label": "nas: ZFS, mergerfs, timers & SMART status",
        **_run_ssh_ro_probe("nas", "nas-storage", safe_dev),
    }]
    if alertname == "NasExporterDown":
        findings.append({
            "label": "proxmox-ro: VM 105 nas status",
            **_run_mcp_probe("proxmox-ro", "get_vms"),
        })
    return findings


def _probe_backup() -> list[dict]:
    return [{
        "label": "docker-01: backrest container, /backups space & latest snapshots",
        **_run_ssh_ro_probe("docker-01", "docker-backrest", timeout=25),
    }]


def _probe_network_or_tls(alertname: str) -> list[dict]:
    findings = [
        {
            "label": "adguard MCP: DNS status",
            **_run_mcp_probe("adguard", "global_get_status"),
        },
        {
            "label": "unifi MCP: recent IPS events",
            **_run_mcp_probe("unifi", "unifi_get_ips_events", {"limit": 20}),
        },
    ]
    if alertname in ("TLSCertExpiringSoon", "TLSCertExpired", "ServiceProbeDown", "ServiceProbeSlow"):
        findings.append({
            "label": "docker-01: traefik TLS & adguard-sync logs",
            **_run_ssh_ro_probe("docker-01", "docker-traefik-tls"),
        })
    return findings


def _probe_authflair() -> list[dict]:
    return [{
        "label": "docker-01: authflair key metrics journal",
        **_run_ssh_ro_probe("docker-01", "host-resources", "homelab-authflair-key-metrics"),
    }]


def _probe_exporter(alertname: str) -> list[dict]:
    container, (server, tool) = EXPORTER_ALERTS[alertname]
    return [
        {
            "label": f"docker-01: container `{container}` state, stats & error logs",
            **_run_ssh_ro_probe("docker-01", "docker-container-diag", container),
        },
        {
            "label": f"{server} MCP: does the system itself answer (other login)?",
            **_run_mcp_probe(server, tool),
        },
    ]


# Leaves out the same expected traffic as the alert rule (docker/monitoring/loki/rules/fake/edge-01.yml).
EDGE_DROPS_QUERY = (
    r'{job="syslog",host=~"pve-01|edge-01"} |~ "edge-blocked-out: |tap110i0-OUT .*DROP: "'
    r' |~ ` DST=(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.)`'
    r' !~ `edge-blocked-out: .* DST=(10\.|172\.(1[6-9]|2[0-9]|3[01])\.).* PROTO=TCP .*DPT=32400 `'
)
# For EdgeAlarmSilent the daily test is exactly what to look for
EDGE_NOT_SELF_TEST = r' !~ ` DST=192\.168\.10\.10 .* DPT=9 `'


def _probe_edge_alarm(alertname: str) -> list[dict]:
    """Never SSH directly into DMZ edge-01 from ai-ops; use proxmox-ro + grafana Loki + unifi MCP."""
    return [
        {
            "label": "proxmox-ro MCP: VM 110 status",
            **_run_mcp_probe("proxmox-ro", "get_vms"),
        },
        {
            "label": "grafana MCP: recent edge-01 / pve-01 firewall drops in Loki",
            **_run_mcp_probe(
                "grafana",
                "query_loki_logs",
                {
                    "logql": EDGE_DROPS_QUERY + (EDGE_NOT_SELF_TEST if alertname == "EdgeBlockedAttempt" else ""),
                    "limit": 40,
                    "format": "compact",
                    # The default is 1 hour. EdgeAlarmSilent fires hours after the daily test it is about.
                    "startRfc3339": "now-26h" if alertname == "EdgeAlarmSilent" else "now-2h",
                },
            ),
        },
        {
            "label": "unifi MCP: IPS events",
            **_run_mcp_probe("unifi", "unifi_get_ips_events", {"limit": 20}),
        },
        {
            "label": "unifi MCP: active alarms",
            **_run_mcp_probe("unifi", "unifi_list_alarms"),
        },
    ]


def _probe_host_generic(alertname: str, labels: dict) -> list[dict]:
    findings: list[dict] = []
    target_host = _resolve_target_host(labels)
    if target_host:
        unit = _safe_name(labels.get("unit") or labels.get("name") or "")
        findings.append({
            "label": f"{target_host}: host resources, top processes & failed units",
            **_run_ssh_ro_probe(target_host, "host-resources", unit),
        })
    if alertname in HOST_RESOURCE_ALERTS:
        findings.append({
            "label": "proxmox-ro MCP: cluster VM states",
            **_run_mcp_probe("proxmox-ro", "get_vms"),
        })
    return findings


def investigate(alert: dict) -> list[dict]:
    """Run deterministic read-only live probes (named SSH RPC + local MCP) for a firing alert."""
    labels = alert.get("labels") or {}
    alertname = str(labels.get("alertname") or "")

    try:
        if alertname in NFS_ALERTS:
            return _probe_nfs_mount_error(labels, str(alert.get("startsAt") or ""))
        if alertname in CONTAINER_ALERTS:
            return _probe_container_or_service(alertname, labels)
        if alertname in NAS_STORAGE_ALERTS:
            return _probe_nas_storage(alertname, labels)
        if alertname in BACKUP_ALERTS:
            return _probe_backup()
        if alertname in NETWORK_TLS_ALERTS:
            return _probe_network_or_tls(alertname)
        if alertname in AUTHFLAIR_ALERTS:
            return _probe_authflair()
        if alertname in EXPORTER_ALERTS:
            return _probe_exporter(alertname)
        if alertname in EDGE_ALERTS:
            return _probe_edge_alarm(alertname)
        return _probe_host_generic(alertname, labels)
    except Exception as exc:
        log.warning("live probes for %s raised unexpected error: %s", alertname, exc)
        return [{
            "label": "live checks", "ok": False, "source": "ai-ops", "output": "",
            "error": f"the checks for this alert crashed ({type(exc).__name__})",
        }]


def format_probes_for_prompt(probes: list[dict]) -> tuple[str, list[str]]:
    """Format probe findings for the LLM prompt and return flat evidence lines."""
    if not probes:
        return "(no live probes configured for this alert)", []
    blocks: list[str] = []
    evidence_lines: list[str] = []
    for p in probes:
        header = f"[{p['label']}] ({p['source']})"
        if p.get("ok") and p.get("output"):
            blocks.append(f"{header}\n{p['output']}")
            for ln in p["output"].splitlines():
                s = ln.strip()
                if s:
                    evidence_lines.append(s)
        elif p.get("ok"):
            blocks.append(f"{header}\n(empty output)")
        else:
            err = p.get("error") or "unavailable"
            blocks.append(f"{header} [COULD NOT CHECK: {err}]")
            if p.get("output"):
                blocks.append(p["output"])
                for ln in p["output"].splitlines():
                    if ln.strip():
                        evidence_lines.append(ln.strip())
    return "\n\n".join(blocks), evidence_lines
