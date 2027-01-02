#!/usr/bin/env bash
# Zero-shell forced-command read-only SSH RPC dispatcher for `homelab-ro`.
#
# Installed on NixOS hosts via `nix/modules/common/ro-ssh.nix`:
#   command="/run/current-system/sw/bin/homelab-ro-ssh-wrapper",restrict ssh-ed25519 ...
#
# Security model (ZERO shell parsing, ZERO bash execution, ZERO arbitrary paths):
#   - Accepts ONLY `ro-probe <probe_name> [validated-args...]`.
#   - Rejects newlines, control chars, shell pipelines, redirections, flags, and
#     any command outside the closed probe registry.
#   - Every probe executes fixed argv lists with `subprocess.run(..., shell=False)`.
#   - Secrets in logs are redacted here, before anything leaves the host.
#   - Set HOMELAB_RO_CHECK_ONLY=1 to validate SSH_ORIGINAL_COMMAND without running it.

set -euo pipefail

CMD="${SSH_ORIGINAL_COMMAND:-}"
if [ -z "$CMD" ]; then
    echo "ERROR: interactive shells are disabled for homelab-ro" >&2
    exit 126
fi

exec python3 -I - "$CMD" <<'PY'
import base64
import contextlib
import io
import json
import os
import re
import shlex
import subprocess
import sys
import time
import urllib.parse

SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,80}$")
SAFE_UNIT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.@-]{0,80}$")
SAFE_EXPORT_PATH_RE = re.compile(r"^/mnt/(?:hdd-pool|ssd-pool|media-disks)(?:/[A-Za-z0-9_.-]+)*$")
SAFE_DEV_RE = re.compile(r"^/dev/(?:sd[a-z]{1,2}|nvme\d+n\d+)$")
SAFE_MCP_ALLOWED_TOOLS: dict[str, frozenset[str]] = {
    "proxmox-ro": frozenset({
        "get_cluster_status", "get_nodes", "get_node_status", "get_node_diagnostics",
        "get_node_storage", "get_node_firewall_log", "get_cluster_log", "get_vms",
        "get_vm_config", "get_vm_ip_addresses", "get_storage", "list_backups", "list_snapshots",
    }),
    "unifi": frozenset({
        "unifi_get_network_health", "unifi_get_ips_events", "unifi_list_alarms",
        "unifi_get_alerts", "unifi_get_gateway_stats", "unifi_list_devices",
        "unifi_list_clients", "unifi_recent_events", "unifi_get_threat_posture",
        "unifi_lookup_by_ip", "unifi_get_client_details", "unifi_get_device_details",
    }),
    "adguard": frozenset({
        "global_get_status", "dns_get_info", "rewrites_list", "filtering_get_status",
        "stats_get", "querylog_get", "clients_get",
    }),
    "netbox": frozenset({
        "netbox_get_objects", "netbox_search_objects", "netbox_get_object_by_id",
        "netbox_get_changelogs", "netbox_get_available_prefixes",
    }),
    "grafana": frozenset({
        "alerting_rules_read", "alerting_silences_read", "check_datasources_health",
        "list_datasources", "query_prometheus", "query_loki_logs",
    }),
}

ERROR_FILTER_RE = re.compile(
    r"error|\berr\b|warn|wrn|fatal|panic|crit|severe|fail|exception|traceback|oom|out of memory|killed process|stale|enoent"
    r"|refused|denied|\bi/o\b|no space|enospc|locked|malformed|read-only file|cannot|could not|unable to",
    re.I,
)


# Same list as in scripts/ops/core.py and docker/ai-ops/aiops/mcp_client.py (a test compares them).
LOG_REDACT_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"), "[REDACTED_PRIVATE_KEY]"),
    # JSON list under a sensitive key, as Go prints HTTP headers: "X-Api-Key": ["a", "b"]
    (re.compile(r"""(\\*["'][^"'\\]*(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|access[_-]?key|credential|cookie|authorization|session_?id)\\*["']\s*:\s*\[\s*)(\\*["'])(?:(?!\2\s*\])[^\r\n])*\2\s*\]""", re.I), r"\1\2[REDACTED]\2]"),
    (re.compile(r"""((?:\\?["'])?(?:Proxy-)?Authorization(?:\\?["'])?\s*:\s*(?:\\?["'])?(?:Bearer|Basic|Token|Digest)\s+)[^\s"',;\\]+""", re.I), r"\1[REDACTED]"),
    (re.compile(r"""((?:\\?["'])?(?:X-Api-Key|X-Auth-Token|X-Plex-Token|CF-Access-Client-Secret|Api-Key)(?:\\*["'])?\s*:\s*(?:\\*["'])?\[?)(?![\[{]|REDACTED|(?:null|true|false|-?\d+)\s*(?:[,}\]]|$))[^\s"',;}\]\\]+""", re.I), r"\1[REDACTED]"),
    (re.compile(r"((?:Set-)?Cookie\s*:\s*)(?:(?!\\*[\"']\s*(?:,\s*(?:\\*[\"']|[\[{\d-]|null|true|false)|[}\]]|$))[^\r\n])+", re.I), r"\1[REDACTED_COOKIE]"),
    # URL embedded credentials (postgres://user:pass@host, redis://:pass@host, https://user:pass@host)
    (re.compile(r"([a-z][a-z0-9+.-]*://[^/\s:@\"']*:)([^/\s@\"']+)(@)", re.I), r"\1[REDACTED]\3"),
    # A token alone in the userinfo part (https://token@host); short names like root@ and git@ stay readable
    (re.compile(r"([a-z][a-z0-9+.-]*://)([^/\s:@\"']{12,})(@)", re.I), r"\1[REDACTED]\3"),
    # Command-line flags (--password X, --token=X)
    (re.compile(r"(--?(?:password|passwd|pass|token|secret|api-?key|access-?key)(?:\s+|=)(?:\\*[\"'])?)(?![,}\]]|\[REDACTED)([^\s\"'\\]+)", re.I), r"\1[REDACTED]"),
    (re.compile(r"\b(bearer\s+)(?!\[REDACTED|token\b|auth)[A-Za-z0-9._~+/=-]{12,}", re.I), r"\1[REDACTED]"),
    (re.compile(r"(<(password|passwd|token|secret|api_?key)>)[^<]+(</\2>)", re.I), r"\1[REDACTED]\3"),
    (re.compile(r"(\bsession_?id(?:\\*[\"'])?\s*[=:]\s*(?:\\*[\"'])?\[?)(?![\[{]|REDACTED|(?:null|true|false|-?\d+)\s*(?:[,}\]]|$))[^\s\"';&,}\]\\]+", re.I), r"\1[REDACTED]"),
    # Any other Authorization value (raw token, or `authorization=Bearer x` in logfmt)
    (re.compile(r"""(\bauthorization(?:\\*["'])?\s*[:=]\s*(?:\\*["'])?\[?(?:(?:Bearer|Basic|Token|Digest)\s+)?)(?![\[{]|REDACTED|(?:null|true|false|-?\d+)\s*(?:[,}\]]|$)|Bearer\b|Basic\b|Token\b|Digest\b)[^\s"',;}\]\\]+""", re.I), r"\1[REDACTED]"),
    # curl -u user:password, and AWS presigned URLs
    (re.compile(r"(\s(?:-u|--user)[\s=]+(?:\\*[\"'])?[^\s:\"'\\]+:)[^\s\"'\\]+"), r"\1[REDACTED]"),
    (re.compile(r"([?&]X-Amz-(?:Signature|Credential|Security-Token)=)[^&\s\"'<>\\]+", re.I), r"\1[REDACTED]"),
    # Query string secrets (?token=..., &api_key=..., &password=...)
    (re.compile(r"([?&](?:api_?key|apikey|token|access_token|password|passwd|passphrase|secret|auth|key)=)[^&\s\"'<>\\]+", re.I), r"\1[REDACTED]"),
    # Escaped JSON quoted key/value pairs: \"password\":\"val\", \"clientSecret\":\"val\"
    (re.compile(r"""(\\+"(?:[^"\\]*(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|access[_-]?key|credential|cookie|session_?id)|[^"\\]*[_-](?:pass|pwd))\\+"\s*:\s*(?:\[\s*)?\\+")([^"\\]+)(\\+")""", re.I), r"\1[REDACTED]\3"),
    # JSON quoted key/value pairs: "password": "val", "api_key": "val", "clientSecret": "val", "DB_PASS": "val"
    (re.compile(r"""(["'](?:[^"']*(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|access[_-]?key|credential|cookie|session_?id)|[^"']*[_-](?:pass|pwd))["']\s*:\s*(?:\[\s*)?["'])([^"']+)(["'])""", re.I), r"\1[REDACTED]\3"),
    # Unquoted/logfmt/env/YAML key=value or key: value (PGPASSWORD=, DB_PASS=, x_passphrase=, clientSecret=)
    (
        re.compile(
            r"""(?i)\b((?:[a-z0-9_-]+[_-])?(?:apikey|api_key|access_token|refresh_token|auth_token|token|password|passwd|passphrase|pass|pwd|secret|client_secret|private_key|access_key|secret_key|encryption_key|signing_key|webhook_url|x-plex-token|secret_path|settings_url_hint|mcp_path)|(?:pg|db|mysql|redis|smtp|ldap|oidc|auth|secret|client|app|user|admin|master|root|api|jwt|session|access|refresh|private|encryption|signing|bearer|basic|webhook)(?:password|passwd|passphrase|pass|pwd|secret|token|key|cookie|credential))(\s*[=:]\s*(?:\\*["'])?\[?)(?!\]|REDACTED)([^\s"'&;,}\\[]+)((?:\\*["'])?)"""
        ),
        r"\1\2[REDACTED]\4",
    ),
    # Known token prefixes & JWTs
    (re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"), "[REDACTED_JWT]"),
    (re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b|\bgithub_pat_[A-Za-z0-9_]{30,}\b"), "[REDACTED_GITHUB_TOKEN]"),
    (re.compile(r"\bops_[A-Za-z0-9_-]{30,}\b"), "[REDACTED_OP_TOKEN]"),
    (re.compile(r"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}\b"), "[REDACTED_API_KEY]"),
    (re.compile(r"\bAGE-SECRET-KEY-1[0-9A-Z]{40,}\b"), "[REDACTED_AGE_KEY]"),
    # UniFi Protect RTSP stream links, ha-mcp secret URL paths, Discord webhooks
    (re.compile(r"(rtsp[sx]?://[^/\s\"']+:744[17]/)([A-Za-z0-9_-]{8,})"), r"\1[REDACTED]"),
    (re.compile(r"(https?://[^/\s\"']*:8086/)(?!health|metrics|ready)([A-Za-z0-9_-]{12,})"), r"\1[REDACTED_HA_SECRET_PATH]"),
    (re.compile(r"/private_[A-Za-z0-9_-]{12,}"), "/[REDACTED_HA_SECRET_PATH]"),
    (re.compile(r"(PVEAPIToken=[^\s=\"']+=)[^\s\"',;\\]+"), r"\1[REDACTED]"),
    (re.compile(r"https://(?:canary\.|ptb\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_-]+"), "[REDACTED_DISCORD_WEBHOOK]"),
)


def redact(text: str) -> str:
    for pat, repl in LOG_REDACT_PATTERNS:
        text = pat.sub(repl, text)
    return text


def fail(msg: str, code: int = 126) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


# The level rules are the same as in scripts/ops/verdict.py (a test compares them).
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_TS_RE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?Z\s?")
_LEVEL_RES: tuple[re.Pattern[str], ...] = (
    re.compile(r"""\b(?:level|lvl|severity)["']?\s*[=:]\s*["']?([A-Za-z]+|\d{2})\b""", re.I),
    re.compile(r"\[\s*(trace|debug|info|information|notice|warn|warning|error|err|critical|crit|fatal|panic|emerg|trc|dbg|inf|wrn|ftl)\s*\]", re.I),
    re.compile(r"(?:^|[\s|(:-])(TRACE|TRC|DEBUG|DBG|INFO|INF|NOTICE|LOG|WARN|WARNING|WRN|ERROR|ERR|SEVERE|CRITICAL|CRIT|FATAL|FTL|PANIC|EMERG)(?=[\s|):\-]|$)"),
    re.compile(r"^([IWEF])\d{4} \d\d:\d\d:\d\d"),  # glog (cadvisor)
    re.compile(r"^\d+:[XCSM] \d\d \w{3} \d{4} [\d:.]+ ([.*#-])\s"),  # redis: . debug, - verbose, * notice, # warning
)
_LEVELS = {
    "ok": {"trace", "trc", "debug", "dbg", "info", "information", "inf", "notice", "log", "i", "10", "20", "30", ".", "-", "*"},
    "warn": {"warn", "warning", "wrn", "w", "40", "#"},
    "error": {"error", "err", "severe", "critical", "crit", "fatal", "ftl", "panic", "emerg", "e", "f", "50", "60"},
}
_HTTP_5XX_RE = re.compile(r'"(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS) [^"]*"\s+5\d\d\b')
_HARD_FAULT_RE = re.compile(
    r"no space left on device|\bENOSPC\b|out of memory: killed process|\boom-kill\b|cannot allocate memory"
    r"|database is locked|database disk image is malformed|disk I/O error"
    r"|read-only file system|\bEROFS\b|stale (?:nfs )?file handle|\bESTALE\b",
    re.I,
)


def _explicit_level(msg: str) -> str | None:
    """`ok`, `warn` or `error` from the first level marker near the start of a line."""
    best: tuple[int, str] | None = None
    for pat in _LEVEL_RES:
        for m in pat.finditer(msg[:200]):
            word = m.group(1).lower()
            level = next((name for name, words in _LEVELS.items() if word in words), None)
            if level:
                if best is None or m.start() < best[0]:
                    best = (m.start(), level)
                break
    return best[1] if best else None


def compact_log(lines: list[str]) -> list[str]:
    """Storage faults, errors, a few warnings, then the last 15 lines. Each has its own quota."""
    faults: list[int] = []
    errs: list[int] = []
    warn: list[int] = []
    for i, raw in enumerate(lines):
        msg = _TS_RE.sub("", _ANSI_RE.sub("", raw).strip())
        level = _explicit_level(msg)
        if level != "ok" and _HARD_FAULT_RE.search(msg):
            faults.append(i)
        elif _HTTP_5XX_RE.search(msg) or (level is None and ERROR_FILTER_RE.search(msg)):
            level = "error"
        if level == "error":
            errs.append(i)
        elif level == "warn":
            warn.append(i)
    return [*(lines[i] for i in sorted({*faults[-5:], *errs[-20:], *warn[-5:]})), "--- last 15 lines ---", *lines[-15:]]


def run_argv(argv: list[str], *, timeout: int = 15, merge: bool = False) -> subprocess.CompletedProcess[str]:
    """merge=True puts stderr into stdout in the order it was written."""
    try:
        return subprocess.run(
            argv, shell=False, stdout=subprocess.PIPE, text=True, errors="replace", timeout=timeout,
            stderr=subprocess.STDOUT if merge else subprocess.PIPE,
        )
    except FileNotFoundError:
        return subprocess.CompletedProcess(argv, 127, "", f"{argv[0]}: not found")
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(argv, 124, "", f"{argv[0]}: timed out after {timeout}s")


def show(argv: list[str], *, prefix: str = "") -> int:
    """Print a command's output, or say on stderr that it failed."""
    p = run_argv(argv)
    if p.stdout.strip():
        print(prefix + p.stdout.strip())
    if p.returncode != 0:
        print(f"ERROR: `{' '.join(argv[:3])}` exited {p.returncode}: {p.stderr.strip()[:200]}", file=sys.stderr)
    return p.returncode


def show_zfs() -> int:
    """`-x` is what says "all pools are healthy"; `-v` adds the detail when it doesn't."""
    p = run_argv(["zpool", "status", "-x"])
    if p.returncode != 0:
        print(f"ERROR: `zpool status -x` exited {p.returncode}: {p.stderr.strip()[:200]}", file=sys.stderr)
        return p.returncode
    if "all pools are healthy" in p.stdout:
        print("zpool status -x: all pools are healthy")
        return 0
    return show(["zpool", "status", "-v"])


def require_name(val: str, label: str) -> str:
    if not SAFE_NAME_RE.match(val):
        fail(f"invalid {label}")
    return val


def require_unit(val: str) -> str:
    if not SAFE_UNIT_RE.match(val):
        fail("invalid systemd unit name")
    return val


def require_export_path(val: str) -> str:
    if ".." in val or not SAFE_EXPORT_PATH_RE.match(val):
        fail("invalid NAS export path (must stay under /mnt/hdd-pool, /mnt/ssd-pool, or /mnt/media-disks)")
    return val


def require_dev(val: str) -> str:
    if not SAFE_DEV_RE.match(val):
        fail("invalid block device path")
    return val


def require_int(val: str, lo: int, hi: int, label: str) -> int:
    if not re.match(r"^\d+$", val):
        fail(f"invalid {label}")
    n = int(val)
    if not (lo <= n <= hi):
        fail(f"{label} out of range ({lo}..{hi})")
    return n


def parse_request(raw: str) -> tuple[str, list[str]]:
    if any(ch in raw for ch in ("\n", "\r", "\x00", "`", "$", "|", ";", "&", ">", "<")):
        fail("shell metacharacters and newlines are forbidden")
    try:
        tokens = shlex.split(raw)
    except ValueError as exc:
        fail(f"unparseable request: {exc}")
    if len(tokens) < 2 or tokens[0] != "ro-probe":
        fail("command must be `ro-probe <probe_name> [args...]`")
    return tokens[1], tokens[2:]


def validate_probe(name: str, args: list[str]) -> tuple[str, tuple]:
    if name == "hostname":
        if args:
            fail("hostname takes no arguments")
        return name, ()

    if name == "docker-overview":
        if args:
            fail("docker-overview takes no arguments")
        return name, ()

    if name == "alertmanager-alerts":
        if len(args) > 1:
            fail("alertmanager-alerts takes at most 1 argument")
        alert = require_name(args[0], "alertname") if args else ""
        return name, (alert,)

    if name == "loki-edge-drops":
        if len(args) > 1:
            fail("loki-edge-drops takes at most 1 argument")
        hours = require_int(args[0], 1, 24, "hours") if args else 2
        return name, (hours,)

    if name == "docker-inspect":
        if not (1 <= len(args) <= 30):
            fail("docker-inspect expects 1..30 container names")
        return name, tuple(require_name(c, "container") for c in args)

    if name == "docker-logs":
        if not (1 <= len(args) <= 2):
            fail("docker-logs expects <container> [tail]")
        c = require_name(args[0], "container")
        tail = require_int(args[1], 1, 5000, "tail") if len(args) == 2 else 120
        return name, (c, tail)

    if name == "docker-container-diag":
        if len(args) != 1:
            fail("docker-container-diag expects <container>")
        return name, (require_name(args[0], "container"),)

    if name == "docker-canary":
        if args:
            fail("docker-canary takes no arguments")
        return name, ()

    if name == "docker-aiops-history":
        if len(args) > 1:
            fail("docker-aiops-history takes at most 1 argument")
        days = require_int(args[0], 1, 14, "days") if args else 2
        return name, (days,)

    if name == "docker-aiops-mcp":
        if args == ["--list"]:
            return name, ("--list", "", "{}")
        if not (2 <= len(args) <= 4):
            fail("docker-aiops-mcp expects `--list` or `<server> <tool> [json_args | --b64 <b64_json>]`")
        srv, tool = args[0], args[1]
        if srv not in SAFE_MCP_ALLOWED_TOOLS:
            fail("MCP server not in allowlist")
        if tool not in SAFE_MCP_ALLOWED_TOOLS[srv]:
            fail("MCP tool not in read-only allowlist")
        if len(args) == 4 and args[2] == "--b64":
            if len(args[3]) > 768 or not re.match(r"^[A-Za-z0-9+/=]+$", args[3]):
                fail("invalid base64 MCP arguments")
            try:
                raw_json = base64.b64decode(args[3], validate=True).decode("utf-8")
            except Exception:
                fail("undecodable base64 MCP arguments")
        elif len(args) <= 3:
            raw_json = args[2] if len(args) == 3 else "{}"
        else:
            fail("docker-aiops-mcp expects `<server> <tool> [json_args | --b64 <b64_json>]`")
        if len(raw_json) > 512:
            fail("MCP arguments JSON too large")
        try:
            parsed = json.loads(raw_json)
            if not isinstance(parsed, dict):
                fail("MCP arguments must be a JSON object")
        except json.JSONDecodeError:
            fail("invalid MCP arguments JSON")
        return name, (srv, tool, json.dumps(parsed, separators=(",", ":")))

    if name == "docker-nfs-volume":
        if not (1 <= len(args) <= 2):
            fail("docker-nfs-volume expects <volume> [container]")
        vol = require_name(args[0], "volume")
        cont = require_name(args[1], "container") if len(args) == 2 else ""
        return name, (vol, cont)

    if name == "docker-backrest":
        if args:
            fail("docker-backrest takes no arguments")
        return name, ()

    if name == "docker-traefik-tls":
        if args:
            fail("docker-traefik-tls takes no arguments")
        return name, ()

    if name == "nas-nfs":
        if len(args) > 1:
            fail("nas-nfs takes at most 1 argument")
        ep = require_export_path(args[0]) if args else ""
        return name, (ep,)

    if name == "nas-storage":
        if len(args) > 1:
            fail("nas-storage takes at most 1 argument")
        dev = require_dev(args[0]) if args else ""
        return name, (dev,)

    if name == "host-overview":
        if len(args) > 1:
            fail("host-overview takes at most 1 argument")
        role = args[0] if args else ""
        if role and role not in ("nas", "docker-01", "gpu-host", "pikiosk", "adguard", "games", "tailscale-home"):
            fail("invalid host role")
        return name, (role,)

    if name == "host-resources":
        if len(args) > 1:
            fail("host-resources takes at most 1 argument")
        unit = require_unit(args[0]) if args else ""
        return name, (unit,)

    fail(f"unknown probe `{name}`")


def _print_failed_units() -> int:
    p = run_argv(["systemctl", "--failed", "--no-legend", "--no-pager"])
    if p.returncode != 0:
        sys.stderr.write(f"ERROR: systemctl --failed exited {p.returncode}: {p.stderr.strip()}\n")
        return p.returncode
    lines = [ln for ln in p.stdout.splitlines() if ln.strip() and not re.search(r"session-.*\.scope", ln)]
    print("\n".join(lines) if lines else "(0 failed units)")
    return 0


def execute_probe(name: str, parsed_args: tuple) -> int:
    if name == "hostname":
        p = run_argv(["hostname"])
        sys.stdout.write(p.stdout)
        return p.returncode

    if name == "alertmanager-alerts":
        (alert_filter,) = parsed_args
        p = run_argv(["docker", "exec", "alertmanager", "wget", "-qO-", "http://localhost:9093/api/v2/alerts"])
        if p.returncode != 0:
            sys.stderr.write(p.stderr or "alertmanager query failed\n")
            return p.returncode
        alerts = json.loads(p.stdout or "[]")
        if alert_filter:
            matched = [
                {"state": (a.get("status") or {}).get("state"), "labels": a.get("labels"),
                 "annotations": a.get("annotations"), "startsAt": a.get("startsAt")}
                for a in alerts if (a.get("labels") or {}).get("alertname") == alert_filter
            ]
            print(json.dumps(matched))
        else:
            active = [a for a in alerts if (a.get("status") or {}).get("state") == "active"]
            if not active:
                print("(no active alerts)")
            for a in active:
                lb = a.get("labels") or {}
                ann = a.get("annotations") or {}
                who = lb.get("instance") or lb.get("name") or lb.get("host") or lb.get("service") or "-"
                print(f"[{lb.get('severity', '?')}] {lb.get('alertname', '?')} ({who}): {ann.get('summary', '')}")
        return 0

    if name == "loki-edge-drops":
        (hours,) = parsed_args
        now_ns = int(time.time() * 1_000_000_000)
        start_ns = now_ns - hours * 3600 * 1_000_000_000
        qs = urllib.parse.urlencode({
            # Same filters as the alert rule, or Plex's normal traffic would fill the 40 lines
            "query": r'{job="syslog",host=~"pve-01|edge-01"} |~ "edge-blocked-out: |tap110i0-OUT .*DROP: "'
                     r' |~ ` DST=(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.)`'
                     r' !~ `edge-blocked-out: .* DST=(10\.|172\.(1[6-9]|2[0-9]|3[01])\.).* PROTO=TCP .*DPT=32400 `',
            "start": str(start_ns),
            "end": str(now_ns),
            "limit": "40",
        })
        p = run_argv(["docker", "exec", "grafana", "wget", "-qO-", f"http://loki:3100/loki/api/v1/query_range?{qs}"])
        if p.returncode != 0:
            sys.stderr.write(p.stderr or "loki query failed\n")
            return p.returncode
        data = json.loads(p.stdout or "{}")
        lines = [v[1] for r in (data.get("data") or {}).get("result", []) for v in r.get("values", [])]
        print("\n".join(lines[-40:]) if lines else f"(no matching Loki lines in last {hours}h)")
        return 0

    if name == "docker-overview":
        ps = run_argv(["docker", "ps", "-a", "--format", "{{.Names}}\t{{.Status}}"])
        if ps.returncode != 0:
            sys.stderr.write(ps.stderr or "docker ps failed\n")
            return ps.returncode
        bad = [ln for ln in ps.stdout.splitlines() if re.search(r"unhealthy|health: starting|exited|restarting|dead|created|paused", ln, re.I)]
        print("\n".join(bad) if bad else "(all containers up/healthy)")
        return 0

    if name == "docker-inspect":
        rc = 0
        fmt = "{{.Name}} status={{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} restarts={{.RestartCount}} oom={{.State.OOMKilled}} exit={{.State.ExitCode}}"
        for c in parsed_args:
            p = run_argv(["docker", "inspect", "--format", fmt, "--", c])
            if p.returncode == 0:
                print(p.stdout.strip())
            else:
                print(f"{c} MISSING")
                rc = 1
        return rc

    if name == "docker-logs":
        # Raw lines: homelab-ops.py classifies them itself.
        c, tail = parsed_args
        p = run_argv(["docker", "logs", "--timestamps", "--tail", str(tail), "--", c], merge=True, timeout=40)
        if p.returncode != 0:
            sys.stderr.write(p.stdout[-400:] or f"docker logs failed for {c}\n")
            return p.returncode
        print("\n".join(ln[:500] for ln in p.stdout.splitlines()))
        return 0

    if name == "docker-log-summary":  # internal, used by the probes below
        c, tail = parsed_args
        p = run_argv(["docker", "logs", "--timestamps", "--tail", str(tail), "--", c], merge=True)
        if p.returncode != 0:
            sys.stderr.write(p.stdout[-400:] or f"docker logs failed for {c}\n")
            return p.returncode
        print("\n".join(compact_log([ln[:300] for ln in p.stdout.splitlines()])))
        return 0

    if name == "docker-container-diag":
        (c,) = parsed_args
        rc = execute_probe("docker-inspect", (c,))
        st = run_argv(["docker", "stats", "--no-stream", "--format", "{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}} ({{.MemPerc}})", "--", c])
        if st.stdout.strip():
            print(st.stdout.strip())
        return execute_probe("docker-log-summary", (c, 1000)) or rc

    if name == "docker-canary":
        p = run_argv(["docker", "exec", "canary", "python", "-m", "canary", "verify", "--timeout", "0"], timeout=45)
        sys.stdout.write(p.stdout)
        if p.stderr:
            sys.stderr.write(p.stderr)
        return p.returncode

    if name == "docker-aiops-history":
        (days,) = parsed_args
        p = run_argv(["docker", "exec", "ai-ops", "python", "-m", "aiops", "history", "--days", str(days)])
        sys.stdout.write(p.stdout)
        return p.returncode

    if name == "docker-aiops-mcp":
        srv, tool, raw_json = parsed_args
        if srv == "--list":
            p = run_argv(["docker", "exec", "ai-ops", "python", "-m", "aiops", "mcp", "--list"])
        else:
            p = run_argv(["docker", "exec", "ai-ops", "python", "-m", "aiops", "mcp", srv, tool, raw_json], timeout=25)
        sys.stdout.write(p.stdout)
        if p.stderr:
            sys.stderr.write(p.stderr)
        return p.returncode

    if name == "docker-nfs-volume":
        vol, cont = parsed_args
        show_logs = [cont] if cont else []
        if vol != "nfs":
            print(f"--- docker volume {vol} ---")
            vi = run_argv(["docker", "volume", "inspect", "--format", "{{.Driver}} {{json .Options}}", "--", vol])
            print((vi.stdout or vi.stderr).strip())
            print(f"--- consumers of {vol} ---")
            cp = run_argv(["docker", "ps", "-a", "--filter", f"volume={vol}", "--format", "{{.Names}} status={{.Status}}"])
            print(cp.stdout.strip() or "(none)")
            users = [ln.split()[0] for ln in cp.stdout.splitlines() if ln.strip()]
            if cont not in users:
                show_logs = users[:2]
            print(f"--- mount for {vol} ---")
            mt = run_argv(["mount"])
            matched_mt = [ln for ln in mt.stdout.splitlines() if vol in ln][:3]
            print("\n".join(matched_mt) or "(not mounted)")
            # Mounted is not the same as working. `timeout` because a dead NFS server makes stat hang.
            rd = run_argv(["timeout", "-k", "1", "6", "stat", "-c", "%F", f"/var/lib/docker/volumes/{vol}/_data"], timeout=9)
            if rd.returncode == 0:
                print(f"volume {vol} is readable right now")
            else:
                why = "no answer within 6 s" if rd.returncode in (124, 137) else rd.stderr.strip().rsplit(": ", 1)[-1]
                print(f"volume {vol} is NOT readable right now: {why}")
        print("--- dmesg nfs ---")
        dm = run_argv(["dmesg", "-T"])
        nfs_dm = [ln for ln in dm.stdout.splitlines() if re.search(r"nfs|stale|estale", ln, re.I)][-10:]
        print("\n".join(nfs_dm) or ("(no nfs lines in dmesg)" if dm.returncode == 0 else "(could not read dmesg)"))
        mt_all = run_argv(["mount"])
        nfs_count = sum(1 for ln in mt_all.stdout.splitlines() if "type nfs" in ln)
        print(f"--- active nfs mounts count: {nfs_count} ---")
        for c in show_logs:  # last, because ai-ops cuts long output at the end
            print(f"--- container {c} recent errors ---")
            execute_probe("docker-log-summary", (c, 500))
        return 0

    if name == "docker-backrest":
        rc = execute_probe("docker-inspect", ("backrest",))
        df = run_argv(["docker", "exec", "backrest", "df", "-h", "/backups"])
        sys.stdout.write(df.stdout)
        # --no-lock guarantees strictly read-only inspection (never writes a repo lock file!)
        sn = run_argv(["docker", "exec", "backrest", "restic", "-r", "/backups", "--no-lock", "snapshots", "--latest", "5", "--compact"], timeout=15)
        sys.stdout.write(sn.stdout)
        if sn.stderr:
            sys.stderr.write(sn.stderr)
        return sn.returncode if sn.returncode != 0 else rc

    if name == "docker-traefik-tls":
        rc = show(["stat", "-c", "%A %U:%G size=%s mtime=%y %n", "/docker-data/traefik/acme.json"])
        tl = run_argv(["docker", "logs", "--tail", "80", "traefik"])
        tl_lines = [ln for ln in (tl.stdout + "\n" + tl.stderr).splitlines() if re.search(r"acme|cert|error|tls", ln, re.I)][-15:]
        print("\n".join(tl_lines) or "(no recent traefik acme/cert/error lines)")
        ag = run_argv(["docker", "logs", "--tail", "25", "adguard-sync"])
        print("--- adguard-sync ---")
        print("\n".join((ag.stdout + "\n" + ag.stderr).splitlines()[-12:]))
        return tl.returncode or ag.returncode or rc

    if name == "nas-nfs":
        (ep,) = parsed_args
        rc = 0
        print("--- nfs-server ---")
        state = run_argv(["systemctl", "is-active", "nfs-server"]).stdout.strip() or "unknown"
        since = run_argv(["systemctl", "show", "-p", "ActiveEnterTimestamp", "nfs-server", "--value"]).stdout.strip()
        unix = run_argv(["systemctl", "show", "-p", "ActiveEnterTimestamp", "--timestamp=unix", "--value", "nfs-server"]).stdout.strip()
        print(f"nfs-server is {state}, last started {since or 'unknown'}" + (f" (unix {unix[1:]})" if re.fullmatch(r"@\d+", unix) else ""))
        if ep:
            print(f"--- export path {ep} ---")
            st = run_argv(["stat", "-c", "%A %U:%G inode=%i mtime=%y %n", "--", ep])
            print((st.stdout or st.stderr).strip())
        print("--- mergerfs & zpool ---")
        mt = run_argv(["mount"])
        print("\n".join([ln for ln in mt.stdout.splitlines() if re.search(r"mergerfs|/mnt/hdd-pool/media", ln)][:6]))
        rc = show_zfs() or rc
        rc = show(["df", "-h", "/mnt/hdd-pool/media", "/mnt/hdd-pool", "/mnt/ssd-pool"]) or rc
        print("--- matching exports ---")
        ex = run_argv(["exportfs", "-v"])
        if ex.returncode != 0:
            print(f"ERROR: `exportfs -v` exited {ex.returncode}: {ex.stderr.strip()[:200]}", file=sys.stderr)
            rc = ex.returncode
        print("\n".join([ln for ln in ex.stdout.splitlines() if re.search(r"/mnt/hdd-pool/media|/mnt/ssd-pool", ln)][:10]))
        print("--- nas nfs/media journal ---")
        jn = run_argv(["journalctl", "-u", "nfs-server", "-u", "mnt-hdd\\x2dpool-media.mount", "-n", "10", "--no-pager"])
        sys.stdout.write(jn.stdout)
        return rc

    if name == "nas-storage":
        (dev,) = parsed_args
        print("--- zpool status ---")
        rc = show_zfs()
        print("--- zpool list ---")
        rc = show(["zpool", "list"]) or rc
        print("--- media pool ---")
        mt = run_argv(["mount"])
        print("\n".join([ln for ln in mt.stdout.splitlines() if re.search(r"mergerfs|/mnt/hdd-pool/media|/mnt/media-disks", ln)][:8]))
        rc = show(["df", "-h", "/mnt/hdd-pool/media", "/mnt/hdd-pool", "/mnt/ssd-pool"]) or rc
        print("--- failed units & timers ---")
        rc = _print_failed_units() or rc
        tm = run_argv(["systemctl", "list-timers", "rclone-*", "homelab-snapraid-*", "--no-pager"])
        print("\n".join(tm.stdout.splitlines()[:15]))
        if dev:
            print(f"--- smartctl {dev} ---")
            print("\n".join(run_argv(["smartctl", "-H", "--", dev]).stdout.splitlines()[-8:]))
            print("\n".join(run_argv(["smartctl", "-l", "error", "--", dev]).stdout.splitlines()[:25]))
        return rc

    if name == "host-overview":
        (role,) = parsed_args
        rc = 0
        for cmd in (["hostname"], ["uptime"], ["free", "-h"], ["df", "-h", "/"]):
            p = run_argv(cmd)
            sys.stdout.write(p.stdout)
            if p.returncode != 0:
                rc = 1
        if _print_failed_units() != 0:
            rc = 1
        sys.stdout.write(run_argv(["readlink", "-f", "/run/current-system", "/run/booted-system"]).stdout)
        if role == "nas":
            if execute_probe("nas-storage", ("",)) != 0:
                rc = 1
        elif role == "docker-01":
            rc = show(["df", "-h", "/docker-data"]) or rc
            hb = run_argv(["curl", "-fsS", "http://localhost:7070/heartbeat"])
            print("1Password Connect: OK" if hb.returncode == 0 else "1Password Connect: DOWN")
        elif role == "gpu-host":
            rc = show(["nvidia-smi", "--query-gpu=name,temperature.gpu,power.draw,memory.used,memory.total", "--format=csv,noheader"]) or rc
            qe = run_argv(["curl", "-fsS", "http://localhost:8090/v1/models"])
            print("QEngine: UP" if qe.returncode == 0 else "QEngine: DOWN")
        elif role == "pikiosk":
            print("display=" + run_argv(["pikiosk-display", "state"]).stdout.strip())
            for unit in ("pikiosk-player", "pikiosk-mqtt", "pikiosk-netwatch.timer"):
                print(f"{unit}=" + run_argv(["systemctl", "is-active", unit]).stdout.strip())
        return rc

    if name == "host-resources":
        (unit,) = parsed_args
        rc = 0
        for cmd in (["hostname"], ["uptime"], ["free", "-h"], ["df", "-h", "/"]):
            p = run_argv(cmd)
            sys.stdout.write(p.stdout)
            if p.returncode != 0:
                rc = 1
        ps = run_argv(["ps", "-eo", "pid,pcpu,pmem,comm", "--sort=-pcpu"])
        print("\n".join(ps.stdout.splitlines()[:11]))
        if _print_failed_units() != 0:
            rc = 1
        if unit:
            print(f"--- journal {unit} ---")
            jn = run_argv(["journalctl", "-u", unit, "-n", "25", "--no-pager"])
            sys.stdout.write(jn.stdout)
        return rc

    fail(f"unhandled probe `{name}`")


probe_name, raw_args = parse_request(sys.argv[1].strip())
validated_name, validated_args = validate_probe(probe_name, raw_args)

if os.environ.get("HOMELAB_RO_CHECK_ONLY") == "1":
    print(f"ALLOWED {validated_name}")
    sys.exit(0)

out, err = io.StringIO(), io.StringIO()
with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
    try:
        code = execute_probe(validated_name, validated_args)
    except Exception as exc:
        print(f"ERROR: probe {validated_name} crashed ({type(exc).__name__})", file=sys.stderr)
        code = 1
sys.stdout.write(redact(out.getvalue()))
sys.stderr.write(redact(err.getvalue()))
sys.exit(code)
PY
