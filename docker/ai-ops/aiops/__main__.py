"""ai-ops entrypoint.

  python -m aiops serve                 webhook + daily scheduler (the container CMD)
  python -m aiops log-digest [--dry-run]
  python -m aiops dns-digest [--dry-run]
  python -m aiops enrich FILE [--dry-run]   replay an Alertmanager payload
  python -m aiops history [--days N] [--kind K] [--json]   past Discord messages
  python -m aiops mcp [--list | SERVER TOOL [JSON_ARGS]]   read-only local MCP call

--dry-run prints the Discord payload instead of posting and leaves /state alone.
"""

import argparse
import datetime as dt
import json
import logging
import signal
import sys
import time

from . import dns_digest, enricher, history, log_digest, mcp_client
from .common import LLMUnavailable, env, env_int, log

JOBS = {
    "log-digest": log_digest.run,
    "dns-digest": dns_digest.run,
}

RETRY_MINUTES = env_int("AI_OPS_RETRY_MINUTES", 30)
RETRY_ATTEMPTS = env_int("AI_OPS_RETRY_ATTEMPTS", 6)


def _parse_hhmm(value, default):
    try:
        h, m = (int(x) for x in (value or default).split(":"))
        return h, m
    except ValueError:
        h, m = (int(x) for x in default.split(":"))
        return h, m


def schedule():
    """{job: (hour, minute)} in local time; empty string disables a job."""
    out = {}
    for job, var, default in (("log-digest", "AI_OPS_LOG_DIGEST_AT", "07:00"),
                              ("dns-digest", "AI_OPS_DNS_DIGEST_AT", "07:10")):
        raw = env(var, default)
        if raw.lower() in ("off", "disabled", "none"):
            continue
        out[job] = _parse_hhmm(raw, default)
    return out


def next_at(hour, minute, now):
    target = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
    return target if target > now else target + dt.timedelta(days=1)


def scheduler_loop():
    """Run each daily job at its time. If gpu-host is down, retry every
    RETRY_MINUTES; the last attempt posts the non-AI version so the digest
    still arrives (gpu-host spends some days booted into Windows)."""
    sched = schedule()
    now = dt.datetime.now()
    pending = {job: (next_at(h, m, now), 0) for job, (h, m) in sched.items()}
    for job, (when, _) in pending.items():
        log.info("scheduled %s at %s", job, when.strftime("%Y-%m-%d %H:%M"))
    while True:
        now = dt.datetime.now()
        for job, (when, attempt) in list(pending.items()):
            if now < when:
                continue
            last_try = attempt >= RETRY_ATTEMPTS
            try:
                JOBS[job](dry_run=False, allow_fallback=last_try)
                done = True
            except LLMUnavailable as exc:
                log.info("%s: gpu-host unavailable (%s); retry %d/%d in %dm",
                         job, exc, attempt + 1, RETRY_ATTEMPTS, RETRY_MINUTES)
                pending[job] = (now + dt.timedelta(minutes=RETRY_MINUTES), attempt + 1)
                done = False
            except Exception:
                log.exception("%s failed", job)
                done = True  # don't hammer Loki/AdGuard on a code bug; try tomorrow
            if done:
                h, m = sched[job]
                pending[job] = (next_at(h, m, dt.datetime.now()), 0)
                log.info("next %s at %s", job, pending[job][0].strftime("%Y-%m-%d %H:%M"))
        time.sleep(30)


def main(argv=None):
    logging.basicConfig(level=env("AI_OPS_LOG_LEVEL", "INFO").upper(),
                        format="%(asctime)s %(levelname)s %(name)s %(message)s")
    p = argparse.ArgumentParser(prog="aiops")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--port", type=int, default=env_int("AI_OPS_PORT", 9095))
    s.add_argument("--dry-run", action="store_true")
    for job in JOBS:
        j = sub.add_parser(job)
        j.add_argument("--dry-run", action="store_true")
    e = sub.add_parser("enrich")
    e.add_argument("file")
    e.add_argument("--dry-run", action="store_true")
    h = sub.add_parser("history")
    h.add_argument("--days", type=float, default=7)
    h.add_argument("--kind", choices=[*JOBS, "triage"])
    h.add_argument("--json", action="store_true",
                   help="one record per line, with the evidence behind each message")
    m = sub.add_parser("mcp", help="call one allowlisted read-only tool on local docker/mcp-servers")
    m.add_argument("--list", action="store_true", help="list allowed servers and read-only tools")
    m.add_argument("server", nargs="?", choices=sorted(mcp_client.ALLOWED_TOOLS))
    m.add_argument("tool", nargs="?")
    m.add_argument("arguments", nargs="?", default="{}", help="JSON object of tool arguments")
    args = p.parse_args(argv)

    if args.cmd == "serve":
        enricher.serve(args.port, dry_run=args.dry_run)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        scheduler_loop()
    elif args.cmd in JOBS:
        JOBS[args.cmd](dry_run=args.dry_run, allow_fallback=True)
    elif args.cmd == "enrich":
        with open(args.file, encoding="utf-8") as fh:
            payload = json.load(fh)
        en = enricher.Enricher(dry_run=args.dry_run)
        en.state["seen"] = {}
        for alert in payload.get("alerts", []):
            if alert.get("status") == "firing":
                en.process(alert)
    elif args.cmd == "history":
        for entry in history.read(args.days, args.kind):
            print(json.dumps(entry, ensure_ascii=False) if args.json else history.to_text(entry))
    elif args.cmd == "mcp":
        if args.list or not (args.server and args.tool):
            for srv, tools in sorted(mcp_client.ALLOWED_TOOLS.items()):
                print(f"{srv}: {', '.join(sorted(tools))}")
            return 0 if args.list else 1
        try:
            tool_args = json.loads(args.arguments) if args.arguments else {}
            if not isinstance(tool_args, dict):
                raise ValueError("arguments must be a JSON object")
            res = mcp_client.call_tool(args.server, args.tool, tool_args, max_chars=8000)
        except Exception as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 1
        if not res["ok"]:
            print(f"ERROR ({args.server}/{args.tool}): {res['error']}", file=sys.stderr)
            return 1
        print(res["output"])
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
