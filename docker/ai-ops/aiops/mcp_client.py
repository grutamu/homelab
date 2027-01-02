"""Strictly read-only local Streamable HTTP MCP client for docker/mcp-servers.

Connects directly to the internal `mcp-servers` Docker network (172.30.100.0/24)
with ZERO Cloudflare/WAN dependency and ZERO pip packages.

Security invariants:
  - Only the 5 read-only-capable local servers are configured (`proxmox-ro`,
    `unifi`, `adguard`, `netbox`, `grafana`). NEVER `pocket-id-mcp` or `ha-mcp`.
  - Every `tools/call` is gated by a hard-coded `ALLOWED_TOOLS` read-only
    allowlist verified directly against the running containers' `tools/list`.
  - MCP `result.isError == True` responses are treated as failures (`ok=False`).
  - All returned text is comprehensively secret-redacted before leaving this module.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import urllib.request

from .common import USER_AGENT, clip, log

SERVERS: dict[str, dict] = {
    "grafana": {
        "url_env": "MCP_GRAFANA_URL",
        "default_url": "http://172.30.100.10:8000/mcp",
        "token_env": "GRAFANA_MCP_AUTH_TOKEN",
    },
    "netbox": {
        "url_env": "MCP_NETBOX_URL",
        "default_url": "http://172.30.100.11:8000/mcp",
        "token_env": "NETBOX_MCP_AUTH_TOKEN",
    },
    "proxmox-ro": {
        "url_env": "MCP_PROXMOX_RO_URL",
        "default_url": "http://172.30.100.12:8000/mcp",
        "token_env": "PROXMOX_RO_MCP_API_KEY",
    },
    "unifi": {
        "url_env": "MCP_UNIFI_URL",
        "default_url": "http://172.30.100.14:3000/mcp",
        "token_env": "",
    },
    "adguard": {
        "url_env": "MCP_ADGUARD_URL",
        "default_url": "http://172.30.100.15:3000/",
        "token_env": "",
    },
}

# Exact live-verified read-only tool names reported by each container's `tools/list`.
# Note: Cloudflare MCP Portal adds server prefixes (`adguard_`, `grafana_`), whereas
# the local containers expose their native unprefixed names (`global_get_status`, `query_prometheus`).
ALLOWED_TOOLS: dict[str, frozenset[str]] = {
    "proxmox-ro": frozenset({
        "get_cluster_status",
        "get_nodes",
        "get_node_status",
        "get_node_diagnostics",
        "get_node_storage",
        "get_node_firewall_log",
        "get_cluster_log",
        "get_vms",
        "get_vm_config",
        "get_vm_ip_addresses",
        "get_storage",
        "list_backups",
        "list_snapshots",
    }),
    "unifi": frozenset({
        "unifi_get_network_health",
        "unifi_get_ips_events",
        "unifi_list_alarms",
        "unifi_get_alerts",
        "unifi_get_gateway_stats",
        "unifi_list_devices",
        "unifi_list_clients",
        "unifi_recent_events",
        "unifi_get_threat_posture",
        "unifi_lookup_by_ip",
        "unifi_get_client_details",
        "unifi_get_device_details",
    }),
    "adguard": frozenset({
        "global_get_status",
        "dns_get_info",
        "rewrites_list",
        "filtering_get_status",
        "stats_get",
        "querylog_get",
        "clients_get",
    }),
    "netbox": frozenset({
        "netbox_get_objects",
        "netbox_search_objects",
        "netbox_get_object_by_id",
        "netbox_get_changelogs",
        "netbox_get_available_prefixes",
    }),
    "grafana": frozenset({
        "alerting_rules_read",
        "alerting_silences_read",
        "check_datasources_health",
        "list_datasources",
        "query_prometheus",
        "query_loki_logs",
    }),
}

# Comprehensive redaction covering headers, cookies, URLs with userinfo, JSON/escaped-JSON/
# YAML/logfmt secret fields (snake_case & camelCase), query params, JWTs, PEM blocks, cloud/
# service tokens, RTSP & ha-mcp paths.
_REDACT_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"), "[REDACTED_PRIVATE_KEY]"),
    # Authorization headers — plain, JSON ("Authorization": "Bearer ..."), and escaped JSON (\"Authorization\":\"Bearer ...\")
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


def redact_secrets(text: str) -> str:
    out = str(text or "")
    for pat, repl in _REDACT_PATTERNS:
        out = pat.sub(repl, out)
    return out


def _parse_mcp_body(raw_body: str, content_type: str) -> dict:
    """Parse Streamable HTTP response (either application/json or text/event-stream)."""
    if "text/event-stream" in (content_type or "").lower() or raw_body.lstrip().startswith("event:"):
        last_obj = None
        for line in raw_body.splitlines():
            if line.startswith("data:"):
                payload = line[5:].strip()
                if not payload or payload == "[DONE]":
                    continue
                try:
                    last_obj = json.loads(payload)
                except json.JSONDecodeError:
                    continue
        if last_obj is None:
            raise ValueError("SSE response contained no JSON-RPC data payload")
        return last_obj
    return json.loads(raw_body) if raw_body.strip() else {}


def _post_jsonrpc(url: str, payload: dict, *, token: str = "", session_id: str = "", timeout: int = 12) -> tuple[dict, str]:
    headers = {
        "User-Agent": USER_AGENT,
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if session_id:
        headers["Mcp-Session-Id"] = session_id

    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        sid = resp.headers.get("Mcp-Session-Id") or resp.headers.get("mcp-session-id") or session_id
        ctype = resp.headers.get("Content-Type") or ""
        raw = resp.read().decode("utf-8", errors="replace")
    return _parse_mcp_body(raw, ctype), sid


def _event_text(item: dict) -> str | None:
    """A UniFi event as a sentence: its message with the {SRC_IP}-style placeholders filled in."""
    message, params = item.get("message_raw"), item.get("parameters")
    if not isinstance(message, str) or not isinstance(params, dict):
        return None

    def fill(m: re.Match[str]) -> str:
        value = params.get(m.group(1))
        if isinstance(value, dict):
            value = value.get("name") or value.get("hostname") or value.get("ip") or value.get("id")
        return str(value) if value else m.group(0)

    return f'{item.get("severity") or "?"} {item.get("event") or "event"}: ' + re.sub(r"\{(\w+)\}", fill, message)


def _event_time(item: dict) -> str:
    try:
        return dt.datetime.fromtimestamp(item["timestamp"] / 1000).astimezone().strftime("%Y-%m-%d %H:%M %z")
    except (KeyError, TypeError, ValueError, OverflowError, OSError):
        return ""


def _structured_text(data: dict) -> str:
    """structuredContent as text with one item per line, so each line can be quoted alone.

    Items stay JSON: the redaction below can then tell where a value with
    spaces ends. Repeated events become one line with a count.
    """
    top = {k: v for k, v in data.items() if k not in ("success", "site") and not isinstance(v, (dict, list))}
    lines = [json.dumps(top, ensure_ascii=False)] if top else []
    for key, value in data.items():
        if isinstance(value, dict):
            lines.append(f"{key}: {json.dumps(value, ensure_ascii=False)}")
        elif isinstance(value, list):
            events: dict[str, list[str]] = {}
            for item in value:
                text = _event_text(item) if isinstance(item, dict) else None
                if text is None:
                    lines.append(json.dumps(item, ensure_ascii=False))
                else:
                    events.setdefault(text, []).append(_event_time(item))
            lines += [f"{text} ({len(times)}x, newest {max(times) or 'at an unknown time'})" for text, times in events.items()]
            if not value:
                lines.append(f"{key}: none")
    return "\n".join(lines)


def _extract_tool_result(rpc_resp: dict) -> tuple[str, bool]:
    """Return (text, is_error) from a JSON-RPC tools/call response."""
    if "error" in rpc_resp:
        err = rpc_resp["error"]
        raise RuntimeError(f"MCP error {err.get('code')}: {err.get('message')}")
    result = rpc_resp.get("result") or {}
    is_error = bool(result.get("isError"))
    content = result.get("content")
    if isinstance(content, list):
        chunks = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                chunks.append(str(item.get("text") or ""))
            else:
                chunks.append(json.dumps(item, ensure_ascii=False))
        text = "\n".join(chunks).strip()
        data = result.get("structuredContent")
        # unifi-mcp's text only says "count=14. Full result is available in structuredContent."
        if isinstance(data, dict) and data and "structuredContent" in text:
            return _structured_text(data), is_error or data.get("success") is False
        return text, is_error
    if "structuredContent" in result:
        return json.dumps(result["structuredContent"], ensure_ascii=False), is_error
    return json.dumps(result, ensure_ascii=False), is_error


def _extract_tool_text(rpc_resp: dict) -> str:
    text, _ = _extract_tool_result(rpc_resp)
    return text


def server_config(server: str) -> tuple[str, str]:
    if server not in SERVERS:
        raise ValueError(f"Unknown MCP server `{server}`. Allowed: {', '.join(sorted(SERVERS))}")
    spec = SERVERS[server]
    url = os.environ.get(spec["url_env"], "").strip() or spec["default_url"]
    token = os.environ.get(spec["token_env"], "").strip() if spec["token_env"] else ""
    return url, token


def call_tool(
    server: str,
    tool: str,
    arguments: dict | None = None,
    *,
    timeout: int = 12,
    max_chars: int = 2400,
) -> dict:
    """Invoke one allowlisted read-only MCP tool on a local docker/mcp-servers container."""
    if server not in ALLOWED_TOOLS:
        raise ValueError(f"Unknown MCP server `{server}`. Allowed: {', '.join(sorted(ALLOWED_TOOLS))}")
    if tool not in ALLOWED_TOOLS[server]:
        raise ValueError(
            f"MCP tool `{server}/{tool}` is NOT in the read-only allowlist. "
            f"Allowed for `{server}`: {', '.join(sorted(ALLOWED_TOOLS[server]))}"
        )

    url, token = server_config(server)
    if SERVERS[server]["token_env"] and not token:
        return {
            "ok": False,
            "server": server,
            "tool": tool,
            "error": f"token env `{SERVERS[server]['token_env']}` not configured",
            "output": "",
        }

    try:
        _, sid = _post_jsonrpc(
            url,
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "homelab-ai-ops", "version": "1.0"},
                },
            },
            token=token,
            timeout=timeout,
        )
        try:
            _post_jsonrpc(
                url,
                {"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}},
                token=token,
                session_id=sid,
                timeout=5,
            )
        except Exception:
            pass
        resp, _ = _post_jsonrpc(
            url,
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": tool, "arguments": arguments or {}},
            },
            token=token,
            session_id=sid,
            timeout=timeout,
        )
        raw_text, is_error = _extract_tool_result(resp)
        text = redact_secrets(raw_text)
        if is_error:
            return {
                "ok": False,
                "server": server,
                "tool": tool,
                "output": "",
                "error": clip(text or "MCP tool returned isError=true", 400),
            }
        return {
            "ok": True,
            "server": server,
            "tool": tool,
            "output": clip(text, max_chars),
            "error": "",
        }
    except Exception as exc:  # also cut-off or malformed replies: one bad server must not cost the other probes
        log.debug("mcp %s/%s failed: %s", server, tool, exc)
        return {
            "ok": False,
            "server": server,
            "tool": tool,
            "error": redact_secrets(f"{type(exc).__name__}: {exc}"),
            "output": "",
        }
