"""Live read-only checks behind the daily digests.

Log digest: after the model has sorted the signatures, the entries that will be
shown get looked at on the machine they came from, with the same probes alert
triage uses. Python picks the probe from the log stream's labels; a second,
short model call says what the output means, and only quotes that really are in
the output are shown.

Network digest: each flagged client is identified before the model rates it
(name, where it is plugged in, when it was active), so the digest can say which
device it is instead of asking the operator to find out.
"""

import datetime as dt
import ipaddress
import re
import socket
import time

from . import enricher, probes
from .common import UNTRUSTED_NOTICE, LLMUnavailable, clip, env_int, log

# Entries checked per log digest; 0 turns the checks off.
MAX_CHECKED = env_int("AI_OPS_DIGEST_MAX_CHECKS", 5)
NAME_LOOKUP_BUDGET_S = 60

# ── Log digest ───────────────────────────────────────────────────────────────

# syslog program name -> systemd unit, where they differ
_APP_UNITS = {"dockerd": "docker", "AdGuardHome": "adguardhome", "smbd": "samba-smbd"}
# Programs on nas whose messages are about disks or pools
_NAS_STORAGE_APPS = frozenset({"kernel", "zed", "smartd", "smartctl_exporter", "mergerfs", "homelab-snapraid-sync-start"})


def probe_for(item):
    """(cache key, label, function that runs it) for the machine a signature came from."""
    host = item.get("host") or ""
    labels = dict(re.findall(r'(\w+)="([^"]*)"', item.get("selector") or ""))
    container = probes._safe_name(labels.get("container") or "")
    app = probes._safe_name(labels.get("app") or "")
    unit = probes._safe_name(labels.get("unit") or "")
    if unit == "init.scope" or unit.startswith("session-"):
        unit = ""

    if host == "pve-01":
        return ("mcp", "proxmox"), "Proxmox node status", lambda: probes._run_mcp_probe("proxmox-ro", "get_nodes")
    if host == "udm-pro":
        return ("mcp", "unifi"), "UniFi network health", lambda: probes._run_mcp_probe("unifi", "unifi_get_network_health")
    if host == "docker-01" and container:
        args = ("docker-01", "docker-container-diag", container)
    elif host == "nas" and (item.get("devices") or container == "smartctl_exporter" or app in _NAS_STORAGE_APPS):
        devices = [f"/dev/{d}" for d in item.get("devices") or []]
        args = ("nas", "nas-storage", next((d for d in devices if probes.SAFE_DEV_RE.match(d)), ""))
    elif host == "nas" and app == "rpc.mountd":
        args = ("nas", "nas-nfs", "")
    else:
        args = (host, "host-resources", unit or _APP_UNITS.get(app, app))
    return args, f"{args[0]}: {args[1]} {args[2]}".strip(), lambda: probes._run_ssh_ro_probe(*args)


CHECK_PROMPT = f"""You follow up on entries of a homelab's morning log digest. For each entry a program has already run read-only live checks on the machine the lines came from, seconds ago. Say what those checks show about that entry.

Rules
- "state": "ongoing" if the live output shows the problem is still there, "recovered" if something shows it is over (the live output, or a "last logged" time many hours ago together with live output that looks normal), otherwise "unclear". A container that is merely running proves neither.
- "checked": 1-2 lines copied verbatim from that entry's own LIVE CHECKS that support the state. They are compared with the real output, and an entry without a genuine quote is shown as unclear.
- "finding": at most 35 words: what the live output adds to the log lines. Compare times with NOW before calling anything current. Do not repeat the log lines and do not guess a cause that is not in the text.
- "next_step": one concrete action that is still needed, in at most 20 words, or "" if nothing is. Never ask for something the checks already answered (state, restarts, memory, recent log lines). You only advise: nothing has been or will be changed.
- Never carry a detail from one entry to another. {UNTRUSTED_NOTICE}

Reply with ONLY one JSON object:
{{"items": [{{"entry": 0, "state": "ongoing" | "recovered" | "unclear", "finding": "...", "checked": ["verbatim line"], "next_step": ""}}]}}"""


def run_probes(items, cache):
    """Probe the busiest signatures' sources: at most two different ones per entry."""
    found, keys = [], []
    for item in sorted(items, key=lambda i: -i.get("count", 0)):
        key, label, run = probe_for(item)
        if key in keys:
            continue
        keys.append(key)
        if key not in cache:
            try:
                cache[key] = {"label": label, **run()}
            except Exception as exc:
                log.warning("digest check %s failed: %s", label, exc)
                cache[key] = {"label": label, "ok": False, "source": "ai-ops", "output": "",
                              "error": f"the check crashed ({type(exc).__name__})"}
        found.append(cache[key])
        if len(keys) == 2:
            break
    return found


def _ok(probe):
    return bool(probe.get("ok") and str(probe.get("output") or "").strip())


def check_entries(entries):
    """entries: [(key, text for the model, signatures)]. Returns {key: check}.

    A check is {"probes", "state", "finding", "lines", "next_step"}. Entries past
    MAX_CHECKED are left out. Without the model the probes still count as run,
    but nothing is claimed about what they mean.
    """
    cache, checks, blocks = {}, {}, []
    chosen = entries[:max(0, MAX_CHECKED)]
    for i, (key, text, items) in enumerate(chosen):
        found = run_probes(items, cache)
        lines, _ = enricher.verify_checked_claims([], found)
        checks[key] = {"probes": found, "state": "unclear", "finding": "", "lines": lines, "next_step": ""}
        if any(_ok(p) for p in found):
            output, _ = probes.format_probes_for_prompt(found)
            blocks.append(f"ENTRY {i}\n<untrusted_logs>\n{text}\n</untrusted_logs>\nLIVE CHECKS\n"
                          f"<untrusted_probe_output>\n{output}\n</untrusted_probe_output>")
    if not blocks:
        return checks
    try:
        now = f"NOW: {dt.datetime.now():%Y-%m-%d %H:%M} local time"
        result, _, _ = enricher.ask_model("\n\n".join([now, *blocks]), CHECK_PROMPT)
    except (LLMUnavailable, ValueError) as exc:
        log.warning("digest checks ran, but the model did not explain them: %s", exc)
        return checks
    replies = result.get("items")
    for reply in replies if isinstance(replies, list) else []:
        entry = reply.get("entry") if isinstance(reply, dict) else None
        if not isinstance(entry, int) or isinstance(entry, bool) or not 0 <= entry < len(chosen):
            continue
        check = checks[chosen[entry][0]]
        lines, _ = enricher.verify_checked_claims(reply.get("checked"), check["probes"])
        if not any(_is_quote(line) for line in lines):
            continue  # nothing real behind the claim
        check["lines"] = lines
        check["state"] = reply.get("state") if reply.get("state") in ("ongoing", "recovered") else "unclear"
        if check["state"] == "recovered" and any(i.get("steady_days") for i in chosen[entry][2]):
            check["state"] = "returns"  # a nightly batch is quiet most of the day, which is no recovery
        check["finding"] = str(reply.get("finding") or "").strip()
        check["next_step"] = str(reply.get("next_step") or "").strip()
    return checks


def _is_quote(line):
    return not line.startswith(("GAP", "Ran, nothing quoted"))


_STATE_TEXT = {"ongoing": "still happening", "recovered": "looks over", "unclear": "checked, unclear",
               "returns": "quiet right now, but it was there on earlier days too"}


def summary(checks):
    """One line for the top of the digest: its headline was written before the checks ran."""
    counts = {"still happening": 0, "apparently over": 0, "quiet now but recurring": 0, "unclear": 0, "not checked": 0}
    for check in checks.values():
        if not any(_ok(p) for p in check["probes"]):
            counts["not checked"] += 1
        else:
            counts[{"ongoing": "still happening", "recovered": "apparently over",
                    "returns": "quiet now but recurring"}.get(check["state"], "unclear")] += 1
    return "🔎 Live checks: " + ", ".join(f"{n} {name}" for name, n in counts.items() if n) if checks else ""


def format_check(check):
    """The "🔎" lines under a digest entry."""
    quotes = [ln for ln in check["lines"] if _is_quote(ln)]
    gaps = [ln for ln in check["lines"] if ln.startswith("GAP")]
    if quotes:
        text = f'🔎 **{_STATE_TEXT[check["state"]]}**'
        if check["finding"]:
            text += f': {clip(enricher._plain(check["finding"]), 300)}'
        text += "".join(f"\n`{clip(enricher._plain(q).replace('`', chr(39)), 150)}`" for q in quotes[:2])
        if check["next_step"]:
            text += f'\n→ {clip(enricher._plain(check["next_step"]), 150)}'
    elif any(_ok(p) for p in check["probes"]):
        text = "🔎 checked, but nothing in the output could be tied to this"
    else:
        reason = next((p.get("error") for p in check["probes"] if p.get("error")), "no output")
        return f"🔎 not checked: {clip(reason, 160)}"
    return text + (f"\n{clip(gaps[0], 110)}" if gaps else "")


# ── Network digest ───────────────────────────────────────────────────────────

_TAILNET = ipaddress.ip_network("100.64.0.0/10")


def _reverse_name(ip):
    """Name from reverse DNS; docker-01's resolver knows the Tailscale devices."""
    try:
        return socket.gethostbyaddr(ip)[0].rstrip(".")
    except OSError:
        return ""


def _when(epoch):
    return dt.datetime.fromtimestamp(epoch).strftime("%a %H:%M")


def _unifi_text(u):
    bits = [f'UniFi name "{u["name"]}"' if u.get("name") else "no name in UniFi"]
    if u.get("oui"):
        bits.append(f'vendor {u["oui"]}')
    if u.get("network"):
        bits.append(f'network {u["network"]}')
    wired = u.get("wired")
    if wired is not None:
        bits.append("wired" if wired else "Wi-Fi")
    if u.get("uplink"):
        bits.append(f'on {u["uplink"]}' + (f' port {u["port"]}' if wired and u.get("port") else ""))
    if u.get("active"):
        bits.append("online now")
    elif u.get("last_seen"):
        seen = f'offline, last seen {_when(u["last_seen"])}'
        if u.get("first_seen") and u["last_seen"] >= u["first_seen"]:
            minutes = (u["last_seen"] - u["first_seen"]) / 60
            if minutes < 120:
                seen += f" ({minutes:.0f} min after it first appeared)"
        bits.append(seen)
    try:
        if int(str(u.get("mac") or "")[:2], 16) & 2:
            bits.append("randomised MAC, as phones and laptops use")
    except ValueError:
        pass
    return ", ".join(bits)


def identify_clients(findings, clients, unifi):
    """Add "checked" to each finding: which device it is and when it was active."""
    by_ip = {u["ip"]: u for u in unifi or [] if u.get("ip")}
    by_mac = {u["mac"]: u for u in unifi or [] if u.get("mac")}
    deadline, names = time.monotonic() + NAME_LOOKUP_BUDGET_S, {}
    for f in findings:
        ip, bits = f.get("ip") or "", []
        known = by_mac.get(f.get("mac")) or by_ip.get(ip)
        try:
            address = ipaddress.ip_address(ip)
        except ValueError:
            address = None
        if known:
            bits.append(_unifi_text(known))
        elif address:
            if ip not in names and time.monotonic() < deadline:
                names[ip] = _reverse_name(ip)
            kind = "Tailscale device" if address.version == 4 and address in _TAILNET else "device"
            if names.get(ip):
                bits.append(f"{kind} {names[ip]}")
            else:
                bits.append(f"{kind} without a DNS name" + ("" if unifi is None else ", not in UniFi's client list"))
            if unifi is None:
                bits.append("UniFi could not be asked")
        client = clients.get(ip) or {}
        if client.get("hours"):
            bits.append(f'made DNS queries in {len(client["hours"])} different hours, last one {_when(client["last"])}')
        f["checked"] = "; ".join(bits)
    return findings
