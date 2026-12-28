"""History of every message ai-ops posts to Discord, kept in /state/history.

One JSON object per line, one file per month. Each record holds the embeds as
posted plus the context behind them (findings, the model's full reply, the log
lines it read), because the embed alone rarely shows why it was wrong. Read it
back with `python -m aiops history`.
"""

import datetime as dt
import json
import os

from . import common
from .common import log, post_discord

KEEP_MONTHS = 12


def _dir():
    return common.STATE_DIR / "history"


def record(kind, embeds, context=None, error=None, now=None):
    """Append one record. Never raises: history must not cost anyone an alert."""
    now = now or dt.datetime.now().astimezone()
    entry = {"time": now.isoformat(timespec="seconds"), "kind": kind,
             "embeds": embeds, "context": context or {}}
    if error:
        entry["error"] = error
    try:
        line = json.dumps(entry, ensure_ascii=False, separators=(",", ":"), default=str) + "\n"
        _dir().mkdir(parents=True, exist_ok=True)
        # The digests and triage run on different threads: O_APPEND and a single
        # write keep their lines whole.
        fd = os.open(_dir() / f"{now:%Y-%m}.jsonl", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "ab", buffering=0) as fh:
            fh.write(line.encode("utf-8", errors="replace"))
        for old in sorted(_dir().glob("*.jsonl"))[:-KEEP_MONTHS]:
            old.unlink()
    except Exception as exc:
        log.warning("could not record %s in history: %s", kind, exc)


def post(kind, embeds, context=None, dry_run=False):
    """post_discord, plus a history record. A failed post is recorded too."""
    try:
        post_discord(embeds, dry_run=dry_run)
    except Exception as exc:
        # The class name only: some errors quote the URL, which is the secret.
        record(kind, embeds, context, error=f"not delivered: {type(exc).__name__}")
        raise
    if not dry_run:
        record(kind, embeds, context)


def read(days, kind=None, now=None):
    """Records from the last `days` days, oldest first."""
    since = (now or dt.datetime.now().astimezone()) - dt.timedelta(days=days)
    out = []
    for path in sorted(_dir().glob("*.jsonl")):
        if path.stem < f"{since:%Y-%m}":
            continue
        with path.open(encoding="utf-8") as fh:
            for line in fh:
                try:
                    entry = json.loads(line)
                    when = dt.datetime.fromisoformat(entry["time"])
                except (ValueError, KeyError, TypeError):
                    continue  # a line cut short by a crash or a full disk
                if when >= since and kind in (None, entry.get("kind")):
                    out.append(entry)
    return out


def to_text(entry):
    """The message as it read in Discord."""
    lines = [f'=== {entry["time"]} {entry["kind"]}'
             + (f' ({entry["error"]})' if entry.get("error") else "")]
    for embed in entry["embeds"]:
        lines += [embed.get("title", ""), embed.get("description", "")]
        for field in embed.get("fields", []):
            lines += [f'\n{field["name"]}', field["value"]]
        if embed.get("footer"):
            lines.append(f'\n{embed["footer"]["text"]}')
    return "\n".join(lines) + "\n"
