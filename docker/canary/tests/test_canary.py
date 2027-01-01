"""Offline tests, plus: is everything in this repository monitored?

Run from docker/canary:  python3 -m unittest discover -s tests
"""

import contextlib
import json
import logging
import re
import subprocess
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
DOCKER = ROOT.parent
sys.path.insert(0, str(ROOT))

from canary import checks, client, runner, verify  # noqa: E402
from canary.client import CheckFailed  # noqa: E402

logging.disable(logging.CRITICAL)

# Stacks without a check of their own, and why that is fine.
NO_CHECK = {
    "1password": "every deploy with secrets fails without it",
    "traefik": "every Blackbox probe goes through it",
    "infra": "Cloudflare tunnel; only carries the MCP servers",
    "mcp-servers": "on a private network on purpose, some have no login of their own",
    "adguard-sync": "a missing record fails that app's Blackbox probe",
    "canary": "CanaryDown and CanaryStale",
}


def make(run, **kw):
    return checks.Check(kw.pop("service", "app"), "works", "app", "app", run, **kw)


def broken():
    raise CheckFailed("is broken")


class CoverageTests(unittest.TestCase):
    def test_every_web_address_is_probed(self):
        probed = (DOCKER / "monitoring/prometheus/prometheus.yaml").read_text()
        for compose in sorted(DOCKER.glob("*/docker-compose.yaml")):
            for line in compose.read_text().splitlines():
                if line.lstrip().startswith("#"):
                    continue
                for host in re.findall(r"Host\(`([^`]+)`\)", line):
                    with self.subTest(host=host):
                        self.assertIn(f"- https://{host}/", probed,
                                      f"add {host} to a blackbox job in prometheus.yaml")

    def test_every_stack_has_a_check(self):
        out = subprocess.run(["bash", str(DOCKER / "deploy.sh"), "--list"],
                             capture_output=True, text=True, check=True)
        checked = {c.stack for c in checks.CHECKS}
        for stack in out.stdout.split():
            with self.subTest(stack=stack):
                self.assertTrue(stack in checked or stack in NO_CHECK,
                                f"add a check for {stack} to canary/checks.py")

    def test_container_names_exist(self):
        for check in checks.CHECKS:
            compose = DOCKER / check.stack / "docker-compose.yaml"
            if not compose.exists() or check.container == "paperless-webserver-1":
                continue
            with self.subTest(check=check.key):
                self.assertRegex(compose.read_text(),
                                 rf"container_name: {re.escape(check.container)}\s")

    def test_credentials_are_passed_to_the_container(self):
        compose = (ROOT / "docker-compose.yaml").read_text()
        template = (ROOT / ".env.tpl").read_text()
        for name in {n for c in checks.CHECKS for n in c.needs}:
            with self.subTest(variable=name):
                self.assertIn(f"      {name}:\n", compose)
                self.assertIn(f"{name}=op://", template)

    def test_keys_are_unique(self):
        keys = [c.key for c in checks.CHECKS]
        self.assertEqual(len(keys), len(set(keys)))


@contextlib.contextmanager
def server(status, body=b"{}", headers=(), delay=0):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            time.sleep(delay)
            with contextlib.suppress(OSError):
                self.send_response(status)
                for k, v in headers:
                    self.send_header(k, v)
                self.end_headers()
                self.wfile.write(body)

        def log_message(self, *args):
            pass

    httpd = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{httpd.server_port}/secret-path"
    finally:
        httpd.shutdown()
        httpd.server_close()


class ClientTests(unittest.TestCase):
    def failure(self, url, **kw):
        with self.assertRaises(CheckFailed) as caught:
            client.fetch(url, **kw)
        self.assertNotIn("secret-path", str(caught.exception))
        return str(caught.exception)

    def test_a_login_redirect_is_not_success(self):
        with server(302, headers=[("Location", "https://auth.example/secret-path")]) as url:
            self.assertIn("302", self.failure(url))

    def test_errors_are_plain_and_leak_nothing(self):
        with server(500, b"secret-path") as url:
            self.assertEqual(self.failure(url), "answered HTTP 500")
        self.assertEqual(self.failure(url), "connection refused")
        with server(200, delay=0.5) as url:
            self.assertEqual(self.failure(url, timeout=0.1), "timed out")

    def test_not_json(self):
        with server(200, b"<html>secret-path") as url, self.assertRaises(CheckFailed) as caught:
            client.fetch(url).json()
        self.assertNotIn("secret-path", str(caught.exception))


class AppCheckTests(unittest.TestCase):
    """The checks whose logic could be wrong, not just the app."""

    def answers(self, *replies):
        made = [client.Response(200, r if isinstance(r, bytes) else json.dumps(r).encode(), {})
                for r in replies]
        return mock.patch.object(checks, "fetch", side_effect=made)

    def test_download_client_that_fails_its_test(self):
        clients = [{"id": 1, "name": "SABnzbd", "enable": True},
                   {"id": 3, "name": "qBittorrent", "enable": True},
                   {"id": 4, "name": "Old", "enable": False}]
        with self.answers(clients, [{"id": 1, "isValid": True}, {"id": 3, "isValid": False}]), \
                self.assertRaisesRegex(CheckFailed, "client qBittorrent$"):
            checks.arr_download_clients("http://x", "K")
        with self.answers(clients, [{"id": 1, "isValid": True}, {"id": 3, "isValid": True}]):
            self.assertEqual(checks.arr_download_clients("http://x", "K"),
                             "logged in to SABnzbd, qBittorrent")

    def test_torrents_must_not_use_the_home_connection(self):
        with self.answers({"public_ip": "198.51.100.7"}, b"fl=1\nip=198.51.100.7\n"), \
                self.assertRaisesRegex(CheckFailed, "home connection") as caught:
            checks.torrent_vpn()
        self.assertNotIn("198.51", str(caught.exception))
        with self.answers({"public_ip": "198.51.100.7"}, b"fl=1\nip=203.0.113.9\n"):
            self.assertNotIn("198.51", checks.torrent_vpn())
        with self.answers({"public_ip": ""}), self.assertRaisesRegex(CheckFailed, "not connected"):
            checks.torrent_vpn()

    def test_dark_camera_is_named_and_a_disabled_one_ignored(self):
        config = {"cameras": {"frigate_front": {"enabled": True},
                              "frigate_garage": {"enabled": True},
                              "frigate_indoor": {"enabled": False}}}
        stats = {"cameras": {"frigate_front": {"camera_fps": 3.1},
                             "frigate_garage": {"camera_fps": 0},
                             "frigate_indoor": {"camera_fps": 0}}}
        with self.answers(config, stats), self.assertRaisesRegex(CheckFailed, "from garage$"):
            checks.frigate_live()


class RunnerTests(unittest.TestCase):
    def test_an_unexpected_answer_fails_without_quoting_it(self):
        result = runner.run_check(make(lambda: {}["secret"]))
        self.assertFalse(result.ok)
        self.assertNotIn("secret", result.detail)

    def test_failing_checks_are_repeated_sooner(self):
        good = make(lambda: "ok", service="good", every=checks.DEEP)
        bad = make(broken, service="bad", every=checks.DEEP)
        r = runner.Runner([good, bad])
        r.tick()
        now = time.time()
        self.assertEqual(list(r.due(now + 1)), [])
        self.assertEqual([c.service for c in r.due(now + checks.LIGHT + 1)], ["bad"])
        self.assertEqual(len(list(r.due(now + checks.DEEP + 1))), 2)

    def test_metrics(self):
        r = runner.Runner([make(lambda: "ok", service="good"), make(broken, service="bad"),
                           make(broken, service="keyless", needs=("CANARY_TEST_UNSET",))])
        r.tick()
        text = r.metrics()
        self.assertIn('canary_check_success{service="good",check="works",name="app",stack="app"} 1', text)
        self.assertIn('canary_check_success{service="bad",check="works",name="app",stack="app"} 0', text)
        self.assertIn('stack="app",reason="is broken"} 1', text)
        self.assertIn('canary_check_skipped{service="keyless"', text)
        self.assertNotIn('canary_check_success{service="keyless"', text)


class VerifyTests(unittest.TestCase):
    def run_verify(self, before, *rounds, timeout=30):
        now = [0]
        rounds = list(rounds)
        return verify.verify(
            before if isinstance(before, str) else json.dumps(before), timeout,
            clock=lambda: now[0], sleep=lambda s: now.__setitem__(0, now[0] + s),
            test=lambda: rounds.pop(0) if len(rounds) > 1 else rounds[0])

    def test_regression_fails(self):
        text, ok = self.run_verify({"a": True, "b": True},
                                   {"a": (True, "fine"), "b": (False, "timed out")})
        self.assertFalse(ok)
        self.assertIn("worked before this deploy", text)
        self.assertIn("**b**: timed out", text)

    def test_app_that_is_still_starting_passes(self):
        _, ok = self.run_verify({"a": True}, {"a": (False, "refused")}, {"a": (True, "fine")})
        self.assertTrue(ok)

    def test_old_failure_is_listed_but_not_blamed(self):
        text, ok = self.run_verify({"a": False, "b": False},
                                   {"a": (False, "timed out"), "b": (True, "fine")})
        self.assertTrue(ok)
        self.assertIn("already broken", text)
        self.assertIn("Works again", text)

    def test_missing_baseline_blames_every_failure(self):
        for before in ("", "{}", "not json", "[]"):
            text, ok = self.run_verify(before, {"a": (False, "timed out")})
            self.assertFalse(ok)
            self.assertNotIn("worked before", text)

    def test_unreachable_prometheus_is_a_failure(self):
        with mock.patch.object(verify, "fetch", side_effect=CheckFailed("timed out")):
            self.assertFalse(verify.front_doors()["prometheus"][0])


if __name__ == "__main__":
    unittest.main()
