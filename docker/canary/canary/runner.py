"""Runs checks on their schedule and publishes the latest results."""

import json
import logging
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from .checks import CHECKS, LIGHT
from .client import CheckFailed

log = logging.getLogger("canary")
PORT = 9096
WORKERS = 8


@dataclass
class Result:
    ok: bool
    detail: str
    seconds: float
    at: float


def run_check(check):
    started = time.time()
    try:
        ok, detail = True, check.run()
    except CheckFailed as exc:
        ok, detail = False, str(exc)
    except Exception as exc:  # noqa: BLE001 - an answer of an unexpected shape
        # Only the type: the text could quote the app's answer.
        log.debug("%s", check.key, exc_info=True)
        ok, detail = False, f"gave an unexpected answer ({type(exc).__name__})"
    return Result(ok, detail, time.time() - started, time.time())


def run_all(checks):
    """Run checks at the same time and return {key: Result}."""
    checks = list(checks)
    with ThreadPoolExecutor(WORKERS) as pool:
        return dict(zip((c.key for c in checks), pool.map(run_check, checks)))


class Runner:
    def __init__(self, checks=None):
        checks = CHECKS if checks is None else checks
        self.active = [c for c in checks if not c.missing]
        self.skipped = [c for c in checks if c.missing]
        self.results = {}
        self.lock = threading.Lock()

    def due(self, now):
        with self.lock:
            results = dict(self.results)
        for check in self.active:
            last = results.get(check.key)
            # A failing check is repeated quickly whatever its schedule, so an
            # app that has recovered does not stay "broken" for half an hour.
            wait = 0 if last is None else check.every if last.ok else min(check.every, LIGHT)
            if last is None or now - last.at >= wait:
                yield check

    def tick(self):
        due = list(self.due(time.time()))
        if not due:
            return
        for key, result in run_all(due).items():
            with self.lock:
                before = self.results.get(key)
                self.results[key] = result
            if not result.ok and (before is None or before.ok):
                log.error("BROKEN %s: %s", key, result.detail)
            elif result.ok and before is not None and not before.ok:
                log.info("recovered %s: %s", key, result.detail)

    def loop(self):
        while True:
            try:
                self.tick()
            except Exception:  # noqa: BLE001 - CanaryStale alerts if this persists
                log.exception("check round failed")
            time.sleep(5)

    def status(self):
        with self.lock:
            return {k: asdict(r) for k, r in sorted(self.results.items())}

    def metrics(self):
        with self.lock:
            results = dict(self.results)
        rows = [(c, results[c.key]) for c in self.active if c.key in results]

        def labels(check, **extra):
            # `name` is the container, as in cAdvisor's metrics: alert triage
            # uses it to find the logs.
            pairs = {"service": check.service, "check": check.name,
                     "name": check.container, "stack": check.stack, **extra}
            return ",".join(f"{k}={json.dumps(v, ensure_ascii=False)}" for k, v in pairs.items())

        out = ["# HELP canary_check_success 1 if the app did what was asked of it.",
               "# TYPE canary_check_success gauge"]
        out += [f"canary_check_success{{{labels(c)}}} {int(r.ok)}" for c, r in rows]
        out += ["# HELP canary_check_failure_info Why a failing check fails.",
                "# TYPE canary_check_failure_info gauge"]
        out += [f"canary_check_failure_info{{{labels(c, reason=r.detail)}}} 1"
                for c, r in rows if not r.ok]
        out += ["# TYPE canary_check_duration_seconds gauge"]
        out += [f"canary_check_duration_seconds{{{labels(c)}}} {r.seconds:.3f}" for c, r in rows]
        out += ["# TYPE canary_check_last_run_timestamp_seconds gauge"]
        out += [f"canary_check_last_run_timestamp_seconds{{{labels(c)}}} {r.at:.0f}"
                for c, r in rows]
        out += ["# HELP canary_check_skipped 1 if a check has no credentials to run with.",
                "# TYPE canary_check_skipped gauge"]
        out += [f"canary_check_skipped{{{labels(c)}}} 1" for c in self.skipped]
        return "\n".join(out) + "\n"


def serve():
    runner = Runner()
    for check in runner.skipped:
        log.info("skipping %s: %s not set", check.key, ", ".join(check.missing))
    log.info("running %d checks", len(runner.active))

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            pages = {"/metrics": ("text/plain; version=0.0.4; charset=utf-8", runner.metrics),
                     "/status": ("application/json", lambda: json.dumps(runner.status()))}
            if self.path not in pages:
                self.send_error(404)
                return
            kind, make = pages[self.path]
            body = make().encode()
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    threading.Thread(target=runner.loop, daemon=True).start()
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
