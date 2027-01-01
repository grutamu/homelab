"""Answers "did this deploy break anything?".

`snapshot` records what works now. After the deploy, `verify` tests everything
again and compares: something that worked before and does not now is a
regression, and fails the deploy run. Something that was broken already is
listed but not blamed on the deploy.
"""

import json
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

from .checks import CHECKS
from .client import CheckFailed, fetch
from .runner import run_all

PROMETHEUS = "http://prometheus:9090"


def _probe(target):
    labels, url = target
    name = labels["instance"]
    if labels["job"] == "blackbox_dns":
        name = f"DNS server {name}"
    try:
        # Prometheus reports the URL it scrapes, so asking for it again runs the
        # very same probe, now instead of up to a minute ago.
        body = fetch(url, timeout=20).body.decode()
        ok = any(line.split() == ["probe_success", "1"] for line in body.splitlines())
        return name, ok, "reachable" if ok else "not reachable (DNS, certificate, routing or login)"
    except CheckFailed as exc:
        return name, False, f"probe did not run: {exc}"


def front_doors():
    """Every Blackbox probe Prometheus knows, so there is no second list here."""
    try:
        data = fetch(f"{PROMETHEUS}/api/v1/targets?state=active").json()["data"]
    except CheckFailed as exc:
        return {"prometheus": (False, f"cannot list the web addresses to test: {exc}")}
    targets = [(t["labels"], t["scrapeUrl"]) for t in data["activeTargets"]
               if t["labels"]["job"].startswith("blackbox_")
               and urllib.parse.urlparse(t["scrapeUrl"]).path == "/probe"]
    if not targets:
        return {"prometheus": (False, "knows no web addresses to test")}
    with ThreadPoolExecutor(8) as pool:
        return {name: (ok, detail) for name, ok, detail in pool.map(_probe, targets)}


def test_everything():
    with ThreadPoolExecutor(2) as pool:
        apps = pool.submit(run_all, [c for c in CHECKS if not c.missing])
        doors = pool.submit(front_doors)
        results = {k: (r.ok, r.detail) for k, r in apps.result().items()}
        results.update(doors.result())
    return results


def compare(before, now):
    """Split failures into (regressions, already broken, recovered)."""
    bad = {k: detail for k, (ok, detail) in now.items() if not ok}
    old = {k: d for k, d in bad.items() if before.get(k) is False}
    new = {k: d for k, d in bad.items() if k not in old}
    fixed = sorted(k for k, (ok, _) in now.items() if ok and before.get(k) is False)
    return new, old, fixed


def report(now, new, old, fixed, had_baseline):
    good = sum(ok for ok, _ in now.values())
    lines = [f"### {'❌' if new else '✅'} {good} of {len(now)} checks pass", ""]
    if new:
        lines += ["**Broken, and worked before this deploy:**" if had_baseline
                  else "**Broken (no results from before the deploy to compare with):**"]
        lines += [f"- **{k}**: {d}" for k, d in sorted(new.items())] + [""]
    if old:
        lines += ["**Was already broken before this deploy:**"]
        lines += [f"- {k}: {d}" for k, d in sorted(old.items())] + [""]
    if fixed:
        lines += ["**Works again:**"] + [f"- {k}" for k in fixed] + [""]
    skipped = [c.key for c in CHECKS if c.missing]
    if skipped:
        lines += [f"Not tested, no credentials: {', '.join(skipped)}", ""]
    return "\n".join(lines)


def snapshot():
    return json.dumps({k: ok for k, (ok, _) in test_everything().items()})


def verify(baseline_text, timeout, pause=10, clock=time.monotonic, sleep=time.sleep,
           test=test_everything):
    try:
        before = json.loads(baseline_text or "{}")
        if not isinstance(before, dict):
            before = {}
    except ValueError:
        before = {}
    deadline = clock() + timeout
    while True:
        now = test()
        new, old, fixed = compare(before, now)
        # Apps need a while to start, so only believe a regression that lasts.
        if not new or clock() >= deadline:
            return report(now, new, old, fixed, bool(before)), not new
        sleep(pause)
