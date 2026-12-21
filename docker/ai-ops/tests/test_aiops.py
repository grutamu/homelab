"""Offline tests for the deterministic parts of ai-ops (no Loki, no LLM).

Run from docker/ai-ops:  python3 -m unittest discover -s tests
"""

import json
import os
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
os.environ.setdefault("AI_OPS_STATE_DIR", tempfile.mkdtemp())

from aiops import common, dns_digest, enricher, log_digest  # noqa: E402


class TemplateTests(unittest.TestCase):
    def test_variable_parts_collapse(self):
        a = log_digest.template_of(
            '2026-12-20T07:01:02Z level=error msg="dial tcp 10.0.0.5:5432: connection refused" req=8f3a9c2e-1b2c-4d5e-8f90-123456789abc took=12ms')
        b = log_digest.template_of(
            '2026-12-21T09:11:22Z level=error msg="dial tcp 10.0.0.9:5432: connection refused" req=00000000-1111-2222-3333-444444444444 took=950ms')
        self.assertEqual(a, b)
        self.assertIn("level=error", a)

    def test_different_messages_stay_distinct(self):
        self.assertNotEqual(log_digest.template_of("ERROR: disk sdb failed"),
                            log_digest.template_of("ERROR: pool degraded"))

    def test_benign_filter(self):
        self.assertTrue(log_digest.BENIGN.search("sync complete errors=0 warnings=0"))
        self.assertFalse(log_digest.BENIGN.search("level=error msg=boom"))


class ClassifyTests(unittest.TestCase):
    def _sig(self, count):
        return {"count": count, "host": "h", "source": "s", "template": "t",
                "samples": [], "estimated": False}

    def test_bootstrapping_without_history(self):
        sigs = {"a": self._sig(5)}
        boot, _, _ = log_digest.classify(sigs, {}, "2026-12-20")
        self.assertTrue(boot)
        self.assertEqual(sigs["a"]["status"], "unknown")

    def test_new_spiked_known_gone(self):
        history = {f"2026-12-1{i}": {"known": 10, "spiky": 10, "gone": 50} for i in range(3, 10)}
        sigs = {"new": self._sig(3), "known": self._sig(12), "spiky": self._sig(100)}
        boot, past, gone = log_digest.classify(sigs, history, "2026-12-20")
        self.assertFalse(boot)
        self.assertEqual(len(past), 7)
        self.assertEqual(sigs["new"]["status"], "new")
        self.assertEqual(sigs["known"]["status"], "known")
        self.assertEqual(sigs["spiky"]["status"], "spiked")
        self.assertEqual(gone, ["gone"])

    def test_today_excluded_from_baseline(self):
        history = {"2026-12-20": {"x": 5}}
        sigs = {"x": self._sig(5)}
        log_digest.classify(sigs, history, "2026-12-20")
        self.assertEqual(sigs["x"]["seen_days"], 0)

    def test_pick_caps_per_source(self):
        sigs = {}
        for i in range(10):
            s = self._sig(100 + i)
            s.update(status="new", id=str(i), baseline_avg=0)
            sigs[str(i)] = s
        picked = log_digest.pick_for_model(sigs, bootstrapping=False)
        self.assertEqual(len(picked), 4)


class EvidenceTests(unittest.TestCase):
    def test_only_verbatim_quotes_survive(self):
        logs = ["07:00:01 [paperless-db-1] FATAL:  password authentication failed for user \"paperless\""]
        kept, dropped = enricher.verify_evidence(
            ["password authentication failed for user", "disk is full", "short"], logs)
        self.assertEqual(kept, ["password authentication failed for user"])
        self.assertEqual(dropped, ["disk is full", "short"])

    def test_whitespace_and_case_tolerant(self):
        kept, _ = enricher.verify_evidence(["Connection   REFUSED to db"], ["x connection refused to db y"])
        self.assertEqual(len(kept), 1)


class SelectorTests(unittest.TestCase):
    hosts = {"docker-01", "nas", "gpu-host", "adguard"}
    containers = {"immich_server", "immich_postgres", "traefik", "paperless-db-1"}

    def test_container_alert(self):
        sel = enricher.resolve_selectors({"name": "immich_server", "job": "cadvisor"},
                                         self.hosts, self.containers)
        self.assertEqual(sel, ['{container="immich_server"}', '{host="docker-01",job="journal"}'])

    def test_job_prefix_maps_to_host(self):
        sel = enricher.resolve_selectors({"job": "nas-zfs", "instance": "192.168.99.10:9134"},
                                         self.hosts, self.containers)
        self.assertEqual(sel, ['{host="nas"}'])
        sel = enricher.resolve_selectors({"job": "gpu-host-node"}, self.hosts, self.containers)
        self.assertEqual(sel, ['{host="gpu-host"}'])

    def test_blackbox_probe_maps_to_containers(self):
        sel = enricher.resolve_selectors(
            {"job": "blackbox_http", "instance": "https://immich.calzone.zone"},
            self.hosts, self.containers)
        self.assertIn('{container="immich_server"}', sel)

    def test_unknown_probe_falls_back_to_traefik(self):
        sel = enricher.resolve_selectors(
            {"job": "blackbox_http", "instance": "https://nothing.calzone.zone"},
            self.hosts, self.containers)
        self.assertEqual(sel, ['{container="traefik"}'])

    def test_expr_from_generator_url(self):
        alert = {"generatorURL": "http://prometheus:9090/graph?g0.expr=probe_success+%3D%3D+0&g0.tab=1"}
        self.assertEqual(enricher.alert_expr(alert), "probe_success == 0")


class ThresholdTests(unittest.TestCase):
    def test_strip_threshold(self):
        self.assertEqual(enricher._THRESHOLD.sub("", "increase(x[15m]) > 0"), "increase(x[15m])")
        self.assertEqual(enricher._THRESHOLD.sub("", "a / b * 100 >= 85.5"), "a / b * 100")
        self.assertEqual(enricher._THRESHOLD.sub("", "absent(up)"), "absent(up)")


class EnricherQueueTests(unittest.TestCase):
    def test_resolved_and_dedupe(self):
        en = enricher.Enricher(dry_run=True)
        self.assertEqual(en.submit({"status": "resolved", "alerts": []}), 0)
        alert = {"status": "firing", "fingerprint": "abc", "labels": {"alertname": "X"}}
        self.assertEqual(en.submit({"status": "firing", "alerts": [alert] * 5}), enricher.MAX_PER_GROUP)
        self.assertTrue(en._should_run(alert))
        self.assertFalse(en._should_run(alert))


class DiscordTests(unittest.TestCase):
    def test_embed_respects_limits(self):
        fields = [(f"f{i}", "x" * 5000) for i in range(40)]
        e = common.build_embed("t" * 500, "d" * 9000, fields, footer="f")
        self.assertLessEqual(len(e["title"]), common.EMBED_TITLE)
        self.assertLessEqual(len(e["description"]), common.EMBED_DESC)
        total = len(e["title"]) + len(e["description"]) + sum(
            len(f["name"]) + len(f["value"]) for f in e.get("fields", []))
        self.assertLessEqual(total, common.EMBED_TOTAL)
        for f in e.get("fields", []):
            self.assertLessEqual(len(f["value"]), common.FIELD_VALUE)


class JsonReplyTests(unittest.TestCase):
    def test_fences_think_and_prose(self):
        self.assertEqual(common.parse_json_reply('```json\n{"a": 1}\n```'), {"a": 1})
        self.assertEqual(common.parse_json_reply('<think>hmm {"no": 1}</think>{"a": 2}'), {"a": 2})
        self.assertEqual(common.parse_json_reply('Sure! {"a": 3} hope that helps'), {"a": 3})
        with self.assertRaises(Exception):
            common.parse_json_reply("no json here")


class DnsTests(unittest.TestCase):
    def test_base_domain(self):
        self.assertEqual(dns_digest.base_domain("a.b.example.com."), "example.com")
        self.assertEqual(dns_digest.base_domain("www.bbc.co.uk"), "bbc.co.uk")
        self.assertEqual(dns_digest.base_domain("localhost"), "localhost")

    def _rows(self, ip, names, status="NOERROR", reason="NotFilteredNotFound"):
        return [{"client": ip, "question": {"name": n}, "status": status, "reason": reason,
                 "client_info": {"name": ""}} for n in names]

    def test_summarize_and_allowlist(self):
        rows = self._rows("10.0.0.2", ["a.example.com", "b.example.com", "x.calzone.zone"])
        rows += self._rows("10.0.0.3", ["ads.tracker.net"], reason="FilteredBlackList")
        allow_domains = [dns_digest.re.compile(r"\.calzone\.zone$")]
        clients = dns_digest.summarize_querylog(rows, [], allow_domains)
        self.assertEqual(clients["10.0.0.2"]["queries"], 3)
        self.assertEqual(clients["10.0.0.2"]["domains"], Counter({"example.com": 2}))
        self.assertEqual(clients["10.0.0.3"]["blocked"], 1)

    def test_detect_flags_against_baseline(self):
        past = {f"2026-12-1{i}": {"10.0.0.2": {"queries": 100, "nx": 0, "blocked": 0}} for i in range(3, 10)}
        state = {"days": past, "seen_clients": ["10.0.0.2"],
                 "seen_domains": {"10.0.0.2|example.com": 1}}
        rows = self._rows("10.0.0.2", ["example.com"] * 900 + ["weird-new.xyz"])
        rows += self._rows("10.0.0.2", [f"{i}.random.biz" for i in range(400)], status="NXDOMAIN")
        rows += self._rows("10.0.0.9", ["example.com"])
        clients = dns_digest.summarize_querylog(rows, [], [])
        findings, boot = dns_digest.detect(clients, None, state, since=0)
        kinds = {(f["kind"], f["client"].split()[0]) for f in findings}
        self.assertFalse(boot)
        self.assertIn(("query_spike", "10.0.0.2"), kinds)
        self.assertIn(("nxdomain_heavy", "10.0.0.2"), kinds)
        self.assertIn(("new_domains", "10.0.0.2"), kinds)
        self.assertIn(("new_dns_client", "10.0.0.9"), kinds)

    def test_detect_quiet_while_bootstrapping(self):
        clients = dns_digest.summarize_querylog(self._rows("10.0.0.2", ["example.com"] * 900), [], [])
        findings, boot = dns_digest.detect(clients, None, {}, since=0)
        self.assertTrue(boot)
        self.assertEqual(findings, [])

    def test_state_roundtrip(self):
        clients = dns_digest.summarize_querylog(self._rows("10.0.0.2", ["example.com"]), [], [])
        st = dns_digest.update_state({}, clients, "2026-12-20")
        json.dumps(st)
        self.assertIn("10.0.0.2|example.com", st["seen_domains"])

    def test_allowlist_file_is_valid(self):
        raw = json.loads((ROOT / "dns-allowlist.json").read_text())
        for pat in raw["clients"] + raw["domains"]:
            dns_digest.re.compile(pat)


if __name__ == "__main__":
    unittest.main()
