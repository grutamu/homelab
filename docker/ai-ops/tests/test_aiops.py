"""Offline tests for the deterministic parts of ai-ops (no Loki, no LLM).

Run from docker/ai-ops:  python3 -m unittest discover -s tests
"""

import contextlib
import datetime as dt
import http.client
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
os.environ.setdefault("AI_OPS_STATE_DIR", tempfile.mkdtemp())

from aiops import __main__ as cli  # noqa: E402
from aiops import common, digest_checks, dns_digest, enricher, history, knowledge, log_digest, mcp_client, metrics, probes  # noqa: E402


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

    def test_errorish_is_a_plain_word_list(self):
        # Regex operators here are slow in Loki; see the comment on ERRORISH.
        words = log_digest.ERRORISH.removeprefix("(?i)(").removesuffix(")").split("|")
        for word in words:
            self.assertRegex(word, r"^[a-z ]+$")
        for text in ("timeout", "time out", "timedout", "Timed Out"):
            self.assertRegex(text, log_digest.ERRORISH)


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


NS = log_digest.NS
END = 1_797_858_000  # 2026-12-21 07:00 -06:00, the digest that raised the false alarm


def _smart_streams():
    """The 2026-12-21 false alarm: smartctl_exporter and its syslog copy repeat
    the same bit-6 warnings for sdb/sdc/sdj every scan, Scrutiny logs exit 4 for
    sda/sdd and its checksum-wording line, all steady for days."""
    exporter, syslog, scrutiny = [], [], []
    for minute in range(0, 24 * 60, 2):
        ts = (END - 86400 + minute * 60) * NS
        for dev in ("sdb", "sdc", "sdj"):
            line = (f'time=2026-12-21T06:{minute % 60:02d}:26.399-06:00 level=WARN source=readjson.go:161 '
                    f'msg="The device error log contains records of errors" device="/dev/{dev};auto ({dev})"')
            exporter.append(({}, ts, line))
            syslog.append(({}, ts + 1, line))
            exit_line = (f'time=2026-12-21T06:{minute % 60:02d}:26.399-06:00 level=WARN source=readjson.go:72 '
                         f'msg="S.M.A.R.T. output reading" err="exit status 64" device="/dev/{dev};auto ({dev})"')
            exporter.append(({}, ts, exit_line))
    for hour in range(24):
        ts = (END - 86400 + hour * 3600) * NS
        for dev in ("sda", "sdd"):
            scrutiny.append(({}, ts, f'61497 time="2026-12-21T{hour:02d}:00:00-06:00" level=error '
                                     f'msg="smartctl returned an error code (4) while processing {dev}\\n" type=metrics'))
        scrutiny.append(({}, ts, '61497 time="2026-12-21T00:00:00-06:00" level=error msg="a SMART command '
                                 'failed, or a SMART data structure had a checksum error" type=metrics'))
        scrutiny.append(({}, ts, '61497 time="2026-12-21T00:00:00-06:00" level=error '
                                 'msg="smartctl detected an error log with errors" type=metrics'))
    return {
        '{container="smartctl_exporter",host="nas"}': exporter,
        '{host="nas",job="syslog"}': syslog,
        '{app="scrutiny-collector-metrics",host="nas",job="syslog"}': scrutiny,
    }


class FakeLoki:
    """Patches log_digest's view of Loki with fixed streams."""

    def __init__(self, streams, daily=None):
        self.streams, self.daily = streams, daily or {}

    def __enter__(self):
        self.saved = (log_digest.sources.prom_like_loki_counts,
                      log_digest.sources.loki_query_range,
                      log_digest.sources.loki_daily_counts)

        def counts(regex, rng, at):
            out = {}
            for sel, entries in self.streams.items():
                labels = dict(p.split("=", 1) for p in sel.strip("{}").split(","))
                labels = {k: v.strip('"') for k, v in labels.items()}
                out[frozenset(labels.items())] = len(entries)
            return out

        def query(q, *a, **kw):
            yield from self.streams[q.split(" |~", 1)[0]]

        def daily(selector, regexes, days, end):
            today = sum(1 for _, _, line in self.streams[selector]
                        if all(log_digest.re.search(r, line) for r in regexes))
            return [*self.daily.get(selector, [today] * days), today]

        log_digest.sources.prom_like_loki_counts = counts
        log_digest.sources.loki_query_range = query
        log_digest.sources.loki_daily_counts = daily
        return self

    def __exit__(self, *exc):
        (log_digest.sources.prom_like_loki_counts,
         log_digest.sources.loki_query_range,
         log_digest.sources.loki_daily_counts) = self.saved


class DigestShapingTests(unittest.TestCase):
    def setUp(self):
        self._ignore = os.environ.get("AI_OPS_DIGEST_IGNORE_FILE")

    def tearDown(self):
        if self._ignore is None:
            os.environ.pop("AI_OPS_DIGEST_IGNORE_FILE", None)
        else:
            os.environ["AI_OPS_DIGEST_IGNORE_FILE"] = self._ignore

    def _collect(self, ignore_file):
        os.environ["AI_OPS_DIGEST_IGNORE_FILE"] = str(ignore_file)
        with FakeLoki(_smart_streams()):
            sigs, _ = log_digest.collect(END)
        return sigs

    def test_devices_and_durations_masked(self):
        a = log_digest.template_of('msg="error log" device="/dev/sdb;auto (sdb)"')
        b = log_digest.template_of('msg="error log" device="/dev/nvme0n1;auto (nvme0n1)"')
        self.assertEqual(a, b)
        self.assertEqual(log_digest.template_of("lastseen=45h58m2s x"),
                         log_digest.template_of("lastseen=45h57m42s x"))

    def test_same_line_from_two_streams_and_three_disks_is_one_signature(self):
        sigs = self._collect("/nonexistent")  # no ignore patterns
        errlog = [s for s in sigs.values() if "device error log contains" in s["template"]]
        self.assertEqual(len(errlog), 1)
        item = errlog[0]
        self.assertEqual(item["devices"], ["sdb", "sdc", "sdj"])
        self.assertEqual(sorted(v["source"] for v in item["via"]), ["smartctl_exporter", "syslog"])
        # max over the two copies, not their sum: 720 scans x 3 disks
        self.assertEqual(item["count"], 720 * 3)

    def test_ignore_file_drops_bit6_lines_only(self):
        sigs = self._collect(ROOT / "digest-ignore.txt")
        text = "\n".join(s["template"] for s in sigs.values())
        self.assertNotIn("device error log contains", text)
        self.assertNotIn("exit status <n>", text)
        self.assertNotIn("detected an error log", text)
        # exit 4 (unsupported command) is a different condition and stays visible
        self.assertIn("smartctl returned an error code (<n>)", text)
        pats = log_digest.load_ignore_patterns()
        for line in ('msg="S.M.A.R.T. output reading" err="exit status 192" device="/dev/sdb"',
                     'msg="smartctl returned an error code (72) while processing sdb"'):
            self.assertFalse(any(p.search(line) for p in pats), line)

    def test_trend_marks_week_old_signatures_steady(self):
        os.environ["AI_OPS_DIGEST_IGNORE_FILE"] = "/nonexistent"
        with FakeLoki(_smart_streams()):
            sigs, _ = log_digest.collect(END)
            log_digest.classify(sigs, {}, "2026-12-21")
            for sig, item in sigs.items():
                item["id"] = sig
            log_digest.add_trends(list(sigs.values()), END)
        statuses = {s["status"] for s in sigs.values()}
        self.assertEqual(statuses, {"steady"})

    def test_trend_regex_and_steadiness(self):
        rx = log_digest.trend_regex('<n> time="<ts>" level=error msg="a SMART command failed, or x" type=metrics')
        self.assertTrue(log_digest.re.search(
            rx, '61497 time="2026-12-21T00:00:00-06:00" level=error  msg="a SMART command failed, or x" type=metrics'))
        # survives ANSI colour codes between words, as Loki stores them
        rx = log_digest.trend_regex("[Nest] <n> - ERROR Unable to run job handler")
        self.assertTrue(log_digest.re.search(
            rx, "\x1b[31m[Nest] 7  - \x1b[39m\x1b[31mERROR\x1b[39m \x1b[31mUnable to run job handler"))
        self.assertIsNone(log_digest.trend_regex("<ts> <n> <ip>"))
        self.assertEqual(log_digest.steady_days([0, 0, 0, 0, 1461, 2160, 2160, 2160]), 3)
        self.assertEqual(log_digest.steady_days([0, 0, 0, 0, 0, 0, 0, 2160]), 0)
        self.assertEqual(log_digest.steady_days([500] * 7 + [3000]), 0)
        self.assertFalse(log_digest.trend_matches(3008, 19))
        self.assertTrue(log_digest.trend_matches(14995, 14995))

    def test_daily_counts_read_hour_aligned_points(self):
        anchor = END // 3600 * 3600
        values = [[anchor - k * 86400, str(100 + k)] for k in range(8)]
        values.append([anchor + 3600, "999"])  # Loki may add a point past `end`
        saved = log_digest.sources.get_json
        try:
            log_digest.sources.get_json = lambda *a, **kw: {"data": {"result": [{"values": values}]}}
            out = log_digest.sources.loki_daily_counts("{a=\"b\"}", ["x"], 7, END + 59)
        finally:
            log_digest.sources.get_json = saved
        self.assertEqual(out, [107, 106, 105, 104, 103, 102, 101, 100])


class TriageTests(unittest.TestCase):
    def _item(self, sid, status, count=100, steady=0, sample="disk sdb error log has records"):
        return {"id": sid, "status": status, "count": count, "steady_days": steady,
                "host": "nas", "source": "smartctl_exporter", "template": sample,
                "samples": [sample], "estimated": False, "devices": [], "via": []}

    def test_steady_entry_is_not_red(self):
        picked = [self._item("a", "steady", 2160, 3), self._item("b", "unknown", 10)]
        result = {"attention": [{"ids": ["a", "b"], "title": "SMART", "evidence": ["error log has records"],
                                 "impact_if_ignored": "the pool could lose redundancy"}]}
        attention, watch, _ = log_digest.triage(result, picked)
        self.assertEqual(attention, [])
        self.assertIn("unchanged for 3d", watch[0][2])

    def test_new_signature_keeps_entry_red(self):
        picked = [self._item("a", "steady", 2160, 3), self._item("b", "new", 10, sample="I/O error on sdk")]
        result = {"attention": [{"ids": ["a", "b"], "title": "x", "evidence": ["I/O error on sdk"],
                                 "impact_if_ignored": "the pool could lose redundancy"}]}
        attention, _, _ = log_digest.triage(result, picked)
        self.assertEqual(len(attention), 1)

    def test_evidence_must_come_from_the_entrys_own_signatures(self):
        picked = [self._item("a", "unknown", sample="msg=checksum error on sda"),
                  self._item("b", "unknown", sample="device error log has records sdb")]
        result = {"attention": [{"ids": ["b"], "title": "x", "evidence": ["checksum error"]}]}
        attention, watch, dropped = log_digest.triage(result, picked)
        self.assertEqual(attention, [])
        self.assertEqual(dropped, 1)
        self.assertIn("no verbatim evidence", watch[0][2])

    def test_red_needs_a_named_impact(self):
        picked = [self._item("a", "new", sample="logtail: upload failed 429: rate limited")]
        for impact, red in (("", False), ("None; retries succeed", False), ("n/a", False),
                            ("metrics from nas stop reaching Prometheus", True)):
            result = {"attention": [{"ids": ["a"], "title": "x", "evidence": ["rate limited"],
                                     "impact_if_ignored": impact}]}
            attention, _, _ = log_digest.triage(result, picked)
            self.assertEqual(bool(attention), red, impact)

    def test_an_entry_listed_twice_is_shown_once(self):
        picked = [self._item(s, "new", sample="I/O error on sdk") for s in "abc"]
        result = {"attention": [{"ids": ["a", "b"], "title": "x", "evidence": ["I/O error on sdk"], "impact_if_ignored": "the pool could lose redundancy"}],
                  "watch": [{"ids": ["b", "a"]}, {"ids": ["b", "c"]}, {"ids": ["c"]}]}
        attention, watch, _ = log_digest.triage(result, picked)
        self.assertEqual(len(attention), 1)
        self.assertEqual([[i["id"] for i in items] for _, items, _ in watch], [["b", "c"]])

    def test_new_disk_on_known_message_is_new(self):
        sigs = {"s": {"count": 5, "devices": ["sdb", "sdk"], "host": "h", "source": "x",
                      "template": "t", "samples": [], "estimated": False}}
        history = {f"2026-12-1{i}": {"s": 5} for i in range(3, 10)}
        log_digest.classify(sigs, history, "2026-12-20", {"s": {"sdb": "2026-12-19"}})
        self.assertEqual(sigs["s"]["status"], "new")
        self.assertEqual(sigs["s"]["new_devices"], ["sdk"])


class EvidenceTests(unittest.TestCase):
    def test_only_verbatim_quotes_survive(self):
        logs = ["07:00:01 [paperless-db-1] FATAL:  password authentication failed for user \"paperless\""]
        kept, dropped = enricher.verify_evidence(
            ["password authentication failed for user", "disk is full", "short"], logs)
        self.assertEqual(kept, ['07:00:01 [paperless-db-1] FATAL: password authentication failed for user "paperless"'])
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
        self.assertEqual(enricher.alert_source(alert), ("probe_success == 0", False))
        self.assertEqual(enricher.alert_source({}), ("", False))
        self.assertEqual(enricher.alert_source({"generatorURL": "https://g/explore?left=nope"}), ("", False))


class LokiAlertTests(unittest.TestCase):
    """EdgeBlockedAttempt on 2026-12-26 reached the model with no rule, trend or lines."""
    labels = {"alertname": "EdgeBlockedAttempt", "host": "edge-01", "severity": "critical"}
    # As Loki's ruler rewrites it: backticks become escaped double quotes.
    logs = (r'{job="syslog", host=~"pve-01|edge-01"} |~ "edge-blocked-out: |DROP: "'
            r' |~ " DST=(10\\.|172\\.(1[6-9]|2[0-9])\\.)" !~ " DPT=9 "')
    expr = f"(sum by (host)(count_over_time({logs}[10m])) > 0)"
    line = "edge-blocked-out: IN=br-1 OUT=ens18 SRC=172.19.0.2 DST=10.0.0.5 PROTO=TCP DPT=32400 SYN"

    def alert(self):
        left = json.dumps({"queries": [{"expr": self.expr, "queryType": "range"}]})
        return {"labels": self.labels, "startsAt": "2026-12-26T23:09:29Z",
                "generatorURL": "https://grafana/explore?left=" + enricher.urllib.parse.quote_plus(left)}

    def test_expression_and_its_log_query(self):
        self.assertEqual(enricher.alert_source(self.alert()), (self.expr, True))
        self.assertEqual(enricher.rule_log_queries(self.expr, self.labels),
                         [self.logs + ' | host="edge-01"'])
        self.assertEqual(enricher.rule_log_queries('rate({a="[x"} |= `[y` [5m]) / rate({b="2"}[5m]) > 1', {}),
                         ['{a="[x"} |= `[y`', '{b="2"}'])

    def test_matching_lines_and_trend_reach_the_model(self):
        now, tails, ranges = 1798326584, [], []  # 17:09:44, when it was triaged
        saved = {n: getattr(enricher.sources, n)
                 for n in ("loki_label_values", "loki_tail", "loki_metric_range", "prom_query_range")}

        def tail(query, start, end, limit=60, line_filter=""):
            tails.append((query, line_filter))
            hit = "edge-blocked-out" in query or enricher.re.search(line_filter, self.line)
            return [({"app": "kernel"}, (now - 75) * NS, self.line)] if hit else []

        def metric_range(expr, start, end, step):
            ranges.append((expr, start, end))
            return [{"metric": {"host": "edge-01"}, "values": [[end, "10"]]},
                    {"metric": {"host": "pve-01"}, "values": [[end, "3"]]}]

        def no_prometheus(*a, **kw):
            raise AssertionError("LogQL sent to Prometheus")

        enricher.sources.loki_label_values = lambda label, since: {"edge-01"} if label == "host" else set()
        enricher.sources.loki_tail = tail
        enricher.sources.loki_metric_range = metric_range
        enricher.sources.prom_query_range = no_prometheus
        try:
            queries, trend, related, lines = enricher.gather_context(self.alert(), now)
        finally:
            for name, fn in saved.items():
                setattr(enricher.sources, name, fn)
        self.assertEqual(tails, [(self.logs + ' | host="edge-01"', ""), ('{host="edge-01"}', enricher.ERRORISH)])
        self.assertEqual(len(lines), 1)
        self.assertIn("DST=10.0.0.5", lines[0])
        self.assertEqual(trend, ["host=edge-01: " + "- → " * 12 + "10"])
        self.assertEqual(ranges, [(f"sum by (host)(count_over_time({self.logs}[10m]))",
                                   1798326600 - 7200, 1798326600)])
        self.assertEqual(related, [])
        self.assertIn(self.line, enricher.build_prompt(self.alert(), queries, trend, related, lines))


class TrendExprTests(unittest.TestCase):
    def test_shapes_used_by_the_alert_rules(self):
        cases = {
            # one threshold
            "increase(x[15m]) > 0": "increase(x[15m])",
            "a / b * 100 >= 85.5": "a / b * 100",
            "absent(up)": "absent(up)",
            # guard after `and`: this one hid the trend on 2026-12-26
            '(ws{name!=""} / lim{name!=""} * 100) > 85 and lim{name!=""} > 0':
                'ws{name!=""} / lim{name!=""} * 100',
            "(expiry - time() < 14 * 24 * 3600) and expiry != 0": "expiry - time()",
            'absent(fs{job="nas"}) and on() up{job="nas"} == 1': 'absent(fs{job="nas"})',
            "increase(t[36h]) == 0 and count_over_time(t[36h]) >= on(i) group_left() (0.99 * c)":
                "increase(t[36h])",
            # comparisons and `or` inside brackets are part of the value
            "(ws - af) / (lim > 0) * 100 > 85": "(ws - af) / (lim > 0) * 100",
            "(total - (arc or (total * 0))) / total * 100 > 80": "(total - (arc or (total * 0))) / total * 100",
            "(deriv(a[30m]) + (deriv(z[30m]) or (a * 0))) < -10 * 1024 * 1024":
                "deriv(a[30m]) + (deriv(z[30m]) or (a * 0))",
            # compared with another series
            "errs > (errs offset 6h)": "errs",
            # every `or` branch may be the one that fired
            'absent(a{n="x"}) or absent(a{n="y"})': 'absent(a{n="x"}) or absent(a{n="y"})',
            "a > 1 or b > 2": "a or b",
        }
        for expr, want in cases.items():
            self.assertEqual(metrics.trend_expr(expr), want, expr)

    def test_operators_in_names_and_strings_are_ignored(self):
        for expr in ('m{l="a and b > 1"}', "node_or_and_total", "standby:or"):
            self.assertEqual(metrics.trend_expr(expr + " > 5"), expr)

    def test_number_on_the_left_is_kept(self):
        self.assertEqual(metrics.trend_expr("5 < up"), "5 < up")


class FakeProm:
    """Answers range queries from {substring of the query: series list}."""

    def __init__(self, answers):
        self.answers, self.queries = answers, []

    def __enter__(self):
        self.saved = (metrics.sources.prom_query_range, metrics.sources.prom_query)

        def query_range(expr, start, end, step):
            self.queries.append(expr)
            for key, series in self.answers.items():
                if key in expr:
                    return [{"metric": m, "values": [[start + i * step, str(v)] for i, v in vals.items()]}
                            for m, vals in series]
            return []

        metrics.sources.prom_query_range = query_range
        metrics.sources.prom_query = lambda expr, at=None: [
            {"metric": {"name": "plex"}, "value": [at, "3.5"]}]
        return self

    def __exit__(self, *exc):
        metrics.sources.prom_query_range, metrics.sources.prom_query = self.saved


MIB = 1024 ** 2


class MetricContextTests(unittest.TestCase):
    labels = {"alertname": "ContainerHighMemoryUsage", "name": "minio", "instance": "cadvisor:8080"}
    expr = '(ws{name!=""} / lim{name!=""} * 100) > 85 and lim{name!=""} > 0'

    def test_trend_keeps_quiet_points_and_shows_gaps(self):
        series = [({"name": "minio", "id": "/system.slice/x"}, {0: 65, 11: 66, 12: 89.9}),
                  ({"name": "grafana"}, {12: 40})]
        with FakeProm({"ws": series}) as prom:
            lines = metrics.alert_trend(self.expr, self.labels, 100_000)
        self.assertNotIn("> 85", prom.queries[0])
        self.assertEqual(lines, ["name=minio: 65" + " → -" * 10 + " → 66 → 89.9"])

    def test_container_memory_breakdown(self):
        answers = {"container_memory_rss": [({}, {12: 233 * MIB})],
                   "active_file": [({}, {11: 13 * MIB, 12: 147 * MIB})]}
        with FakeProm(answers) as prom:
            lines = metrics.related_metrics("container_memory_working_set_bytes > 1", self.labels, 100_000)
        self.assertTrue(all('name="minio"' in q for q in prom.queries))
        self.assertTrue(lines[0].startswith("process memory") and lines[0].endswith("→ 233"))
        self.assertTrue(lines[1].endswith("13 → 147"))

    def test_unrelated_expression_and_missing_label(self):
        with FakeProm({"": [({}, {0: 1})]}) as prom:
            self.assertEqual(metrics.related_metrics("backrest_last_task_status > 0", self.labels, 1e5), [])
            self.assertEqual(metrics.related_metrics("container_memory_rss > 1", {"alertname": "x"}, 1e5), [])
        self.assertEqual(prom.queries, [])

    def test_top_containers_only_for_docker01(self):
        with FakeProm({}):
            here = metrics.related_metrics("node_load5 > 1", {"instance": "node-exporter:9100"}, 1e5)
            there = metrics.related_metrics("node_load5 > 1", {"instance": "192.168.99.10:9100"}, 1e5)
        self.assertEqual(here, ["top containers by CPU now (cores): plex 3.5"])
        self.assertEqual(there, [])

    def test_label_values_cannot_break_out_of_the_query(self):
        self.assertEqual(metrics.fill('up{name="$name"}', {"name": 'a"} or up{x="'}),
                         'up{name="a\\"} or up{x=\\""}')

    def test_metrics_count_as_evidence(self):
        logs = ["07:00:01 [minio] taking drive /data offline"]
        lines = ["active file cache (MiB): 13 → 13 → 147", "OOM kills: 0 → 0 → 0",
                 "restarts: 0 → 0 → 0", "(no matching series in the last 2h; it may have cleared)"]
        kept, dropped = enricher.check_evidence(
            ["taking drive /data offline",
             "13 -> 13 -> 147",                          # partial quote: shown as the full line
             "active file cache (MiB): 13 → 13 → 147",   # same line again
             "0 → 0 → 0",                                # fits two metrics
             "active file cache (MiB): 13 → 13 → 999",   # invented value
             "no matching series in the last 2h"],       # our note, not a measurement
            logs, lines)
        self.assertEqual(kept, ["07:00:01 [minio] taking drive /data offline", lines[0]])
        self.assertEqual(len(dropped), 3)


class ThinkingTests(unittest.TestCase):
    def setUp(self):
        self.saved = common.http, common.LLM_MODEL, enricher.EFFORT
        common.LLM_MODEL, self.bodies, self.replies = "m", [], []

        def http(url, *, body=None, **kw):
            self.bodies.append(dict(body))
            return {"choices": [{"message": {"content": self.replies.pop(0)}, "finish_reason": "stop"}]}

        common.http = http

    def tearDown(self):
        common.http, common.LLM_MODEL, enricher.EFFORT = self.saved

    def test_effort_and_json_mode_are_never_sent_together(self):
        self.replies = ['{"a": 1}', '{"a": 1}']
        common.chat_json("s", "u", effort="xhigh")
        common.chat_json("s", "u")
        self.assertEqual(self.bodies[0]["reasoning_effort"], "xhigh")
        self.assertNotIn("response_format", self.bodies[0])
        self.assertEqual(self.bodies[1]["response_format"], {"type": "json_object"})
        self.assertNotIn("reasoning_effort", self.bodies[1])

    def test_unusable_thinking_reply_falls_back_to_json_mode(self):
        enricher.EFFORT = "xhigh"
        self.replies = ["no json here", '{"verdict": "noise"}']
        with self.assertLogs("aiops", "WARNING"):
            result, model, _ = enricher.ask_model("u")
        self.assertEqual((result, model), ({"verdict": "noise"}, "m"))
        self.assertIn("response_format", self.bodies[1])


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


class HistoryTests(unittest.TestCase):
    EMBED = common.build_embed("Network digest", "one odd client", [("FYI", "details")], footer="3 flagged")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name) / "history"
        patch = mock.patch.object(common, "STATE_DIR", Path(tmp.name))
        patch.start()
        self.addCleanup(patch.stop)

    def _cli(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            cli.main(["history", *args])
        return out.getvalue()

    def test_posted_message_can_be_read_back(self):
        with mock.patch.object(history, "post_discord") as send:
            history.post("dns-digest", [self.EMBED], {"findings": [{"client": "10.0.0.2"}]})
            history.post("triage", [self.EMBED])
        self.assertEqual(send.call_count, 2)
        text = self._cli("--kind", "dns-digest")
        self.assertEqual(text.count("==="), 1)
        for part in ("Network digest", "one odd client", "FYI", "details", "3 flagged"):
            self.assertIn(part, text)
        entry = json.loads(self._cli("--kind", "dns-digest", "--json"))
        self.assertEqual(entry["context"]["findings"][0]["client"], "10.0.0.2")

    def test_dry_run_is_not_recorded(self):
        with contextlib.redirect_stdout(io.StringIO()):
            history.post("triage", [self.EMBED], dry_run=True)
        self.assertEqual(history.read(1), [])

    def test_failed_post_is_recorded_and_still_raises(self):
        with mock.patch.object(history, "post_discord", side_effect=ValueError("https://hook/secret")):
            with self.assertRaises(ValueError):
                history.post("triage", [self.EMBED])
        self.assertIn("ValueError", history.read(1)[0]["error"])
        self.assertNotIn("secret", self._cli("--json"))

    def test_unwritable_history_does_not_break_posting(self):
        self.dir.write_text("a file where the directory should be")
        with mock.patch.object(history, "post_discord") as send, self.assertLogs("aiops", "WARNING"):
            history.post("triage", [self.EMBED])
        send.assert_called_once()

    def test_days_window_and_damaged_lines(self):
        now = dt.datetime(2026, 12, 2, 7, 0, tzinfo=dt.timezone.utc)
        for days_ago in (10, 3, 0):
            history.record("triage", [self.EMBED], {"ago": days_ago}, now=now - dt.timedelta(days=days_ago))
        with (self.dir / "2026-12.jsonl").open("a") as fh:
            fh.write('{"time": "2026-12-0')
        self.assertEqual([e["context"]["ago"] for e in history.read(7, now=now)], [3, 0])

    def test_old_months_are_deleted(self):
        for i in range(history.KEEP_MONTHS + 2):
            history.record("triage", [], now=dt.datetime(2025 + i // 12, i % 12 + 1, 1, tzinfo=dt.timezone.utc))
        kept = sorted(p.stem for p in self.dir.glob("*.jsonl"))
        self.assertEqual((len(kept), kept[0], kept[-1]), (history.KEEP_MONTHS, "2025-03", "2026-02"))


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

    def _detail(self, rows, days, kind):
        state = {"days": days, "seen_clients": ["10.0.0.2"], "seen_domains": {}}
        findings, _ = dns_digest.detect(dns_digest.summarize_querylog(rows, [], []), None, state, since=0)
        return next((f["detail"] for f in findings if f["kind"] == kind), None)

    def test_blocked_spike_names_hosts_rules_and_activity(self):
        rows = self._rows("10.0.0.2", ["a1.hls.live-video.net"] * 600, reason="FilteredBlackList")
        for row in rows:
            row["rules"] = [{"text": "||player.stats.live-video.net^"}]
        rows += self._rows("10.0.0.2", ["gql.twitch.tv"] * 700)
        days = {f"2026-12-1{i}": {"10.0.0.2": {"queries": 900, "nx": 0, "blocked": 10 * i}} for i in range(3, 10)}
        detail = self._detail(rows, days, "blocked_spike")
        for part in ("a1.hls.live-video.net×600 (rule ||player.stats.live-video.net^)", "twitch.tv×700", "max 90"):
            self.assertIn(part, detail)

    def test_nxdomain_names_the_lookups(self):
        rows = self._rows("10.0.0.2", ["wpad.example.com"] * 250, status="NXDOMAIN")
        self.assertIn("1 distinct names, top: wpad.example.com×250", self._detail(rows, {}, "nxdomain_heavy"))

    def test_absent_days_are_not_zeros(self):
        days = {f"2026-12-1{i}": {} for i in range(3, 10)}
        days["2026-12-18"] = days["2026-12-19"] = {"10.0.0.2": {"queries": 800, "nx": 0, "blocked": 0}}
        # As zeros, the average would be 229/day and this would be flagged.
        self.assertIsNone(self._detail(self._rows("10.0.0.2", ["example.com"] * 900), days, "query_spike"))
        self.assertIn("800/day avg, max 800 (days seen: 2 of last 7)",
                      self._detail(self._rows("10.0.0.2", ["example.com"] * 3000), days, "query_spike"))

    def test_no_allowlist_suggestion_for_open_clients(self):
        findings = [{"kind": "k", "client": "10.0.0.2 (laptop)", "detail": ""},
                    {"kind": "k", "client": "10.0.0.3", "detail": ""},
                    {"kind": "k", "client": "10.0.0.4", "detail": ""}]
        rated = {0: {"rating": "fyi"}, 1: {"rating": "benign"}}  # the third wasn't rated
        patterns = [r"^10\.0\.0\.2$", "^laptop$", r"10\.0\.0\.3", r"10\.0\.0\.4", "(", None]
        self.assertEqual(dns_digest.safe_client_suggestions(patterns, findings, rated), [r"10\.0\.0\.3"])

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


class DigestCheckTests(unittest.TestCase):
    """Live checks behind the two daily digests."""

    DIAG = ("/immich_server status=running health=none restarts=0 oom=false exit=0\n"
            "immich_server cpu=0.73% mem=633.8MiB / 15.55GiB (3.98%)")

    def _sig(self, sid="a", host="docker-01", selector='{container="immich_server",host="docker-01"}', **extra):
        return {"id": sid, "status": "new", "count": 10, "steady_days": 0, "host": host, "source": "x",
                "selector": selector, "template": "thumbnail failed", "samples": ["thumbnail failed"],
                "estimated": False, "devices": [], "via": [], "last": None, "baseline_avg": 0, **extra}

    def _ssh(self, output=DIAG, ok=True, error=""):
        return mock.patch.object(probes, "_run_ssh_ro_probe", side_effect=lambda host, name, *a, **kw: {
            "ok": ok, "source": f"ssh:{host}/{name}", "output": output, "error": error})

    def _model(self, *items):
        return mock.patch.object(enricher, "ask_model", return_value=({"items": list(items)}, "m", 1.0))

    def test_probe_follows_the_log_stream(self):
        for host, selector, devices, expected in (
            ("docker-01", '{container="immich_server",host="docker-01"}', [], ("docker-01", "docker-container-diag", "immich_server")),
            ("docker-01", '{app="dockerd",host="docker-01"}', [], ("docker-01", "host-resources", "docker")),
            ("docker-01", '{host="docker-01",unit="session-12.scope"}', [], ("docker-01", "host-resources", "")),
            ("nas", '{app="smartd",host="nas"}', ["sdb"], ("nas", "nas-storage", "/dev/sdb")),
            ("nas", '{app="kernel",host="nas"}', ["vda"], ("nas", "nas-storage", "")),
            ("nas", '{app="rpc.mountd",host="nas"}', [], ("nas", "nas-nfs", "")),
            ("adguard", '{app="AdGuardHome",host="adguard"}', [], ("adguard", "host-resources", "adguardhome")),
            ("games", '{app="x; id",host="games"}', [], ("games", "host-resources", "")),
        ):
            with self.subTest(selector=selector), self._ssh() as ssh:
                digest_checks.run_probes([self._sig(host=host, selector=selector, devices=devices)], {})
                self.assertEqual(ssh.call_args.args, expected)
        for host, server in (("pve-01", "proxmox-ro"), ("udm-pro", "unifi")):
            with mock.patch.object(probes, "_run_mcp_probe", return_value={"ok": True, "source": "", "output": "x", "error": ""}) as mcp:
                digest_checks.run_probes([self._sig(host=host, selector=f'{{host="{host}"}}')], {})
                self.assertEqual(mcp.call_args.args[0], server)
                self.assertIn(mcp.call_args.args[1], mcp_client.ALLOWED_TOOLS[server])

    def test_docker_timestamps_become_local_time_and_age(self):
        # The model read 09:02Z as 09:02 local and called a six-hour-old error current
        then = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=6)
        line = f"{then:%Y-%m-%dT%H:%M:%S}.765051116Z [ERROR] Ffmpeg crashed at 2027-01-02T09:02:12Z"
        proc = mock.Mock(returncode=0, stdout=f"status=running\n{line}\n9999-99-99T00:00:00Z x", stderr="")
        with mock.patch.object(probes, "_ssh_key_path", return_value=Path("/k")), mock.patch.object(probes.shutil, "which", return_value="ssh"), \
                mock.patch.object(probes.subprocess, "run", return_value=proc):
            first, out, bad = probes._run_ssh_ro_probe("docker-01", "docker-container-diag", "frigate")["output"].splitlines()
        self.assertEqual((first, bad), ("status=running", "9999-99-99T00:00:00Z x"))
        self.assertEqual(out, f"{then.astimezone():%Y-%m-%d %H:%M:%S} (6 h ago) [ERROR] Ffmpeg crashed at 2027-01-02T09:02:12Z")

    def test_only_quoted_findings_are_shown(self):
        sigs = [self._sig("a"), self._sig("b")]
        entries = [(log_digest.entry_key([s]), "text", [s]) for s in sigs]
        with self._ssh() as ssh, self._model(
                {"entry": 0, "state": "recovered", "finding": "It never restarted.", "checked": ["restarts=0 oom=false"], "next_step": ""},
                {"entry": 1, "state": "ongoing", "finding": "It is crash-looping.", "checked": ["restarts=99"]},
                {"entry": 7, "state": "ongoing"}, {"entry": True, "finding": "x"}, "junk"):
            checks = digest_checks.check_entries(entries)
        self.assertEqual(ssh.call_count, 1)  # the same container is looked at once
        good, bad = (digest_checks.format_check(checks[k]) for k, _, _ in entries)
        self.assertIn("looks over**: It never restarted.", good)
        self.assertIn("status=running health=none restarts=0", good)
        self.assertNotIn("crash-looping", bad)
        self.assertIn("nothing in the output", bad)

    def test_a_daily_batch_between_two_runs_is_not_called_over(self):
        sigs = [self._sig("a", steady_days=1), self._sig("b"), self._sig("c", host="gpu-host")]
        with self._model(*({"entry": i, "state": "recovered", "finding": "f", "checked": ["restarts=0 oom=false"]} for i in range(3))), \
                mock.patch.object(probes, "_run_ssh_ro_probe", side_effect=lambda host, name, *a: {
                    "ok": host != "gpu-host", "source": name, "output": self.DIAG if host != "gpu-host" else "", "error": "no login"}):
            checks = digest_checks.check_entries([((s["id"],), "text", [s]) for s in sigs])
        self.assertIn("quiet right now, but it was there on earlier days", digest_checks.format_check(checks[("a",)]))
        self.assertIn("looks over", digest_checks.format_check(checks[("b",)]))
        self.assertEqual(digest_checks.summary(checks), "🔎 Live checks: 1 apparently over, 1 quiet now but recurring, 1 not checked")
        self.assertEqual(digest_checks.summary({}), "")

    def test_a_host_without_login_is_a_stated_gap_and_never_reaches_the_model(self):
        sig = self._sig(host="gpu-host", selector='{app="dockerd",host="gpu-host"}')
        with mock.patch.object(enricher, "ask_model") as ask:
            checks = digest_checks.check_entries([(("a",), "text", [sig])])
        ask.assert_not_called()
        self.assertIn("not checked: ai-ops has no SSH access to this host, on purpose", digest_checks.format_check(checks[("a",)]))

    def test_checks_survive_a_missing_model_and_a_crashing_probe(self):
        entry = [(("a",), "text", [self._sig()])]
        with self._ssh(), mock.patch.object(enricher, "ask_model", side_effect=common.LLMUnavailable("off")), self.assertLogs("aiops", "WARNING"):
            self.assertEqual(digest_checks.check_entries(entry)[("a",)]["finding"], "")
        with mock.patch.object(probes, "_run_ssh_ro_probe", side_effect=KeyError("x")), self.assertLogs("aiops", "WARNING"):
            self.assertIn("the check crashed (KeyError)", digest_checks.format_check(digest_checks.check_entries(entry)[("a",)]))

    def test_log_digest_shows_checks_and_stays_within_discord_limits(self):
        picked = [self._sig(f"s{i}", selector=f'{{container="c{i}",host="docker-01"}}') for i in range(12)]
        long = "word " * 200
        result = {"headline": "h",
                  "attention": [{"ids": [f"s{i}"], "title": "t", "evidence": ["thumbnail failed"], "why": long,
                                 "impact_if_ignored": "photos lose their thumbnails " + long, "suggested_check": "docker inspect it"} for i in range(4)],
                  "watch": [{"ids": [f"s{i}"], "why": long} for i in range(4, 12)]}
        replies = [{"entry": i, "state": "ongoing", "finding": f"FINDING{i} " + long, "checked": ["status=running"], "next_step": "restart " + long}
                   for i in range(digest_checks.MAX_CHECKED)]
        with self._ssh(), self._model(*replies):
            checks = log_digest.live_checks(result, picked, END)
        self.assertEqual(len(checks), digest_checks.MAX_CHECKED)
        (embed,) = log_digest.format_embeds(picked, result, "m", 1, False, {}, 12, checks)
        text = json.dumps(embed, ensure_ascii=False)
        for i in range(digest_checks.MAX_CHECKED):
            self.assertIn(f"FINDING{i}", text)
        self.assertNotIn("docker inspect it", text)  # the live result replaces the advice to go and look
        self.assertLessEqual(max(len(f["value"]) for f in embed["fields"]), common.FIELD_VALUE)
        total = len(embed["title"]) + len(embed["description"]) + len(embed["footer"]["text"]) + sum(
            len(f["name"]) + len(f["value"]) for f in embed["fields"])
        self.assertLessEqual(total, common.EMBED_TOTAL)
        self.assertIn("left out for length", embed["footer"]["text"])

    def test_a_failure_in_the_checks_does_not_cost_the_digest(self):
        sig = self._sig()
        with mock.patch.object(log_digest, "collect", return_value=({"a": sig}, {})), \
                mock.patch.object(log_digest, "add_trends"), mock.patch.object(log_digest, "chat_json", return_value=({"headline": "h"}, "m", 1)), \
                mock.patch.object(log_digest, "live_checks", side_effect=RuntimeError("x")), \
                mock.patch.object(log_digest.message_history, "post") as post, self.assertLogs("aiops", "ERROR"):
            log_digest.run(dry_run=True)
        post.assert_called_once()

    def test_log_digest_is_recorded_in_history(self):
        totals = {frozenset({("host", "docker-01"), ("container", "immich_server")}): 10}
        result = {"headline": "h", "watch": [{"ids": ["a"], "why": "w"}]}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(common, "STATE_DIR", Path(tmp)), \
                mock.patch.object(log_digest, "collect", return_value=({"a": self._sig()}, totals)), \
                mock.patch.object(log_digest, "add_trends"), mock.patch.object(log_digest, "chat_json", return_value=(result, "m", 1)), \
                mock.patch.object(history, "post_discord"), self._ssh(), \
                self._model({"entry": 0, "state": "recovered", "finding": "f", "checked": ["restarts=0 oom=false"]}):
            log_digest.run()
            (entry,) = history.read(1, "log-digest")
        self.assertEqual(entry["context"]["totals"], [{"host": "docker-01", "container": "immich_server", "lines": 10}])
        self.assertEqual(entry["context"]["live_checks"][0]["state"], "recovered")
        self.assertIn("restarts=0", entry["context"]["live_checks"][0]["probes"][0]["output"])

    def test_clients_are_identified(self):
        unifi = [{"mac": "d8:02:ed:00:00:01", "ip": "", "name": "", "oui": "", "network": "Default", "wired": True, "uplink": "Closet Switch",
                  "port": 5, "active": False, "first_seen": END - 7200, "last_seen": END - 7200 + 240},
                 {"mac": "da:02:ed:00:00:02", "ip": "192.168.1.9", "name": "phone", "oui": "", "network": "Default", "wired": False,
                  "uplink": "Hall AP", "port": 5, "active": True, "first_seen": 0, "last_seen": 0}]
        clients = {"100.78.0.9": {"hours": {1, 2, 3}, "last": END}}
        findings = [{"ip": "", "mac": "d8:02:ed:00:00:01"}, {"ip": "192.168.1.9"}, {"ip": "100.78.0.9"}, {"ip": "192.168.1.77"}, {"ip": "?"}]

        def reverse(ip):
            if ip == "100.78.0.9":
                return "laptop.tail.ts.net", [], []
            raise OSError("no name")

        with mock.patch.object(digest_checks.socket, "gethostbyaddr", side_effect=reverse):
            wired, phone, tail, unknown, odd = (f["checked"] for f in digest_checks.identify_clients(findings, clients, unifi))
            no_unifi = digest_checks.identify_clients([{"ip": "192.168.1.9"}], {}, None)[0]["checked"]
        self.assertIn("wired, on Closet Switch port 5, offline, last seen", wired)
        self.assertIn("(4 min after it first appeared)", wired)
        self.assertNotIn("randomised", wired)
        self.assertIn('UniFi name "phone", network Default, Wi-Fi, on Hall AP, online now, randomised MAC', phone)
        self.assertIn("Tailscale device laptop.tail.ts.net; made DNS queries in 3 different hours", tail)
        self.assertIn("without a DNS name, not in UniFi's client list", unknown)
        self.assertEqual(odd, "")
        self.assertIn("UniFi could not be asked", no_unifi)

    def test_network_digest_shows_who_it_is(self):
        findings = [{"kind": "nxdomain_heavy", "client": f"100.78.0.{i}", "detail": "d" * 400, "checked": f"Tailscale device laptop{i}"}
                    for i in range(6)]
        self.assertIn("checked: Tailscale device laptop0", dns_digest.build_prompt(findings, False, {}))
        result = {"items": [{"index": i, "rating": "fyi" if i else "investigate", "reason": "r" * 400} for i in range(6)]}
        for res in (result, None):
            (embed,) = dns_digest.format_embeds(findings, res, "m", 1, False, {"queries": 1, "clients": 1})
            text = json.dumps(embed)
            for i in range(6):
                self.assertIn(f"laptop{i}", text)


class StructuredContentTests(unittest.TestCase):
    """unifi-mcp answers "count=2. Full result is available in structuredContent."."""

    def _call(self, data, text="unifi_x completed successfully. count=2. Full result is available in structuredContent."):
        reply = {"result": {"content": [{"type": "text", "text": text}], "structuredContent": data}}
        with mock.patch.object(mcp_client, "_post_jsonrpc", side_effect=[({}, ""), ({}, ""), (reply, "")]):
            return mcp_client.call_tool("unifi", "unifi_get_ips_events")

    def test_events_are_readable_and_grouped(self):
        event = {"event": "THREAT_BLOCKED", "severity": "HIGH", "timestamp": 1798847655088,
                 "message_raw": "An attempt from {SRC_CLIENT} to {DST_IP} via {WHAT} was blocked.",
                 "parameters": {"SRC_CLIENT": {"hostname": "gpu-host", "id": "aa"}, "DST_IP": {"id": "192.168.30.10"}}}
        res = self._call({"success": True, "site": "default", "count": 2, "events": [event, {**event, "timestamp": None}]})
        self.assertTrue(res["ok"])
        self.assertEqual(res["output"].splitlines()[0], '{"count": 2}')
        self.assertIn("HIGH THREAT_BLOCKED: An attempt from gpu-host to 192.168.30.10 via {WHAT} was blocked. (2x, newest 20", res["output"])

    def test_other_shapes(self):
        secret = "my " + "pass phrase"
        out = self._call({"success": True, "health_summary": [{"subsystem": "wan", "status": "ok"}, {"subsystem": "vpn", "x_passphrase": secret}]})["output"]
        self.assertIn('{"subsystem": "wan", "status": "ok"}', out.splitlines())
        self.assertNotIn("pass phrase", out)
        self.assertIn("alarms: none", self._call({"success": True, "count": 0, "alarms": []})["output"])
        self.assertFalse(self._call({"success": False, "error": "login failed"})["ok"])
        # A server that sends the same data as text and as structuredContent keeps its text
        self.assertEqual(self._call({"vms": [1]}, text="nas RUNNING")["output"], "nas RUNNING")


class KnowledgeMcpAndProbeTests(unittest.TestCase):
    def test_a_malformed_mcp_reply_does_not_cost_the_other_probes(self):
        alert = {"labels": {"alertname": "NasExporterDown"}}
        ssh_ok = {"ok": True, "source": "ssh:nas/nas-storage", "output": "all pools are healthy", "error": ""}
        replies = [http.client.IncompleteRead(b"x"), ([1], ""), ({"error": "boom"}, ""), ({"result": "x"}, "")]
        for reply in replies:
            with self.subTest(reply=repr(reply)), mock.patch.object(probes, "_run_ssh_ro_probe", return_value=ssh_ok), \
                    mock.patch.dict(os.environ, {"PROXMOX_RO_MCP_API_KEY": "x"}), \
                    mock.patch.object(mcp_client, "_post_jsonrpc", side_effect=[reply] * 3):
                found = probes.investigate(alert)
                self.assertEqual([p["ok"] for p in found], [True, False])
                self.assertTrue(found[1]["error"])

    def test_every_scraped_host_is_recognised_from_its_address_alone(self):
        # HighCPULoad has no other label than `instance`. Addresses come from the real scrape config.
        text = (ROOT.parent / "monitoring/prometheus/prometheus.yaml").read_text(encoding="utf-8")
        found = re.findall(r"targets: \['([\d.]+:9100)'\]\n\s+labels:\n\s+(?:host|device): (\S+)", text)
        self.assertGreaterEqual(len(found), 7)
        for instance, host in [*found, ("node-exporter:9100", "docker-01")]:
            with self.subTest(host=host):
                self.assertEqual(probes._resolve_target_host({"alertname": "HighCPULoad", "instance": instance}), host)
        self.assertEqual(probes._resolve_target_host({"instance": "https://x.calzone.zone/"}), "")

    def test_apps_on_other_hosts_are_not_reported_missing(self):
        calls = []

        def fake_ssh(host, name, *args, timeout=14):
            calls.append((host, name, args))
            return {"ok": True, "source": "ssh", "output": "x", "error": ""}

        vms = {"ok": True, "source": "mcp", "output": "edge-01 RUNNING", "error": ""}
        with mock.patch.object(probes, "_run_ssh_ro_probe", side_effect=fake_ssh), mock.patch.object(probes, "_run_mcp_probe", return_value=vms):
            for name, stack, where in (("plex", "edge", "edge-01"), ("home-assistant", "home-assistant", "Home Assistant appliance")):
                with self.subTest(name=name):
                    calls.clear()
                    found = probes.investigate({"labels": {"alertname": "ServiceBroken", "service": name, "name": name, "stack": stack}})
                    self.assertEqual([c[1] for c in calls], ["docker-canary"])
                    self.assertIn(where, found[0]["error"])
            calls.clear()
            probes.investigate({"labels": {"alertname": "CanaryDown", "job": "canary"}})
            self.assertIn(("docker-01", "docker-container-diag", ("canary",)), calls)
            # every stack canary checks is either on docker-01 or listed as being elsewhere
        checks = (ROOT.parent / "canary/canary/checks.py").read_text(encoding="utf-8")
        deploy = (ROOT.parent / "deploy.sh").read_text(encoding="utf-8")
        here = deploy[deploy.index("STACKS=("):].split(")")[0]
        for stack in set(re.findall(r'stack="([\w-]+)"', checks)):
            self.assertTrue(stack in probes.OTHER_HOST_STACKS or re.search(rf"(?<![\w-]){stack}(?![\w-])", here), stack)

    def test_the_daily_alarm_test_is_left_out_only_for_the_break_in_alert(self):
        for name, left_out in (("EdgeBlockedAttempt", True), ("EdgeAlarmSilent", False)):
            with self.subTest(name=name), mock.patch.object(probes, "_run_mcp_probe", return_value={"ok": True, "source": "", "output": "", "error": ""}) as mcp:
                probes.investigate({"labels": {"alertname": name}})
                (args,) = [c.args[2] for c in mcp.call_args_list if c.args[1] == "query_loki_logs"]
                self.assertEqual("DPT=9 " in args["logql"], left_out)
                self.assertEqual(args["startRfc3339"], "now-2h" if left_out else "now-26h")

    def test_crashed_probes_are_reported_as_a_gap(self):
        with mock.patch.object(probes, "_probe_backup", side_effect=KeyError("x")), self.assertLogs(level="WARNING"):
            text, lines = probes.format_probes_for_prompt(probes.investigate({"labels": {"alertname": "BackupStale"}}))
        self.assertIn("COULD NOT CHECK", text)
        self.assertEqual(lines, [])

    def test_knowledge_handles_container_shallow_path_without_index_error(self):
        # Regression test for Round 2 C1: inside `/app/aiops/knowledge.py`,
        # Path("/app/aiops/knowledge.py").parents has length 3 (no parents[3]!).
        shallow = Path("/app/aiops/knowledge.py")
        fallback = shallow.parents[3] if len(shallow.parents) > 3 else shallow.parent
        self.assertEqual(fallback, Path("/app/aiops"))
        with mock.patch.object(knowledge, "REPO_FALLBACK", fallback):
            self.assertIsInstance(knowledge._ops_dir(), Path)
            self.assertIsInstance(knowledge._skills_dir(), Path)

    def test_knowledge_reloads_alert_catalog_when_mtime_changes(self):
        with tempfile.TemporaryDirectory() as td:
            ops_dir = Path(td)
            cat = ops_dir / "alert_catalog.py"
            cat.write_text('ALL_ALERTS = {}\ndef lookup(name): return None\n', encoding="utf-8")
            with mock.patch.dict(os.environ, {"AI_OPS_REPO_OPS_DIR": str(ops_dir)}), \
                    mock.patch.object(knowledge, "_CATALOG_CACHE", None):
                m1 = knowledge._load_alert_catalog()
                self.assertIsNone(m1.lookup("DemoAlert"))
                # Update file with newer mtime and verify automatic reload
                cat.write_text(
                    'class _E:\n'
                    '    name="DemoAlert"; skill="incident-triage"; summary="updated"\n'
                    '    diagnose=(); likely_causes=(); remediation=(); stop_trigger=""\n'
                    'def lookup(name): return _E() if name == "DemoAlert" else None\n',
                    encoding="utf-8",
                )
                os.utime(cat, (cat.stat().st_atime + 5, cat.stat().st_mtime + 5))
                m2 = knowledge._load_alert_catalog()
                self.assertIsNotNone(m2.lookup("DemoAlert"))

    def test_knowledge_loads_alert_catalog_and_skill_for_nfs_mount_error(self):
        g = knowledge.lookup_guidance("NFSMountError", {"mountpoint": "/var/lib/docker/volumes/grimmory_nfs-ebooks/_data"})
        self.assertEqual(g["alert"], "NFSMountError")
        self.assertEqual(g["skill"], "storage-nas-and-backups")
        self.assertTrue(g["remediation"])
        formatted = knowledge.format_guidance(g)
        self.assertIn("storage-nas-and-backups", formatted)
        self.assertIn("mergerfs", formatted.lower())

    def test_mcp_client_uses_native_container_tool_names_and_rejects_writes(self):
        # Regression test for Round 2 H5: adguard & grafana local containers do NOT use portal prefixes
        for tool in mcp_client.ALLOWED_TOOLS["adguard"]:
            self.assertFalse(tool.startswith("adguard_"), f"Stale portal prefix on adguard tool: {tool}")
        for tool in mcp_client.ALLOWED_TOOLS["grafana"]:
            self.assertFalse(tool.startswith("grafana_"), f"Stale portal prefix on grafana tool: {tool}")

        for srv, tool in (
            ("proxmox-ro", "delete_vm"),
            ("unifi", "unifi_block_client"),
            ("adguard", "rewrites_add"),
            ("adguard", "adguard_global_get_status"),
            ("grafana", "grafana_query_prometheus"),
            ("pocket-id", "create_user"),
            ("ha-mcp", "ha_call_service"),
        ):
            with self.subTest(srv=srv, tool=tool):
                with self.assertRaises(ValueError):
                    mcp_client.call_tool(srv, tool)

    def test_mcp_client_treats_is_error_response_as_failure(self):
        def fake_post(url, payload, *, token="", session_id="", timeout=12):
            if payload.get("method") == "initialize":
                return {"jsonrpc": "2.0", "id": 1, "result": {}}, "sess1"
            return (
                {"jsonrpc": "2.0", "id": 2, "result": {"isError": True, "content": [{"type": "text", "text": "unknown tool"}]}},
                "sess1",
            )

        with mock.patch.object(mcp_client, "_post_jsonrpc", side_effect=fake_post):
            res = mcp_client.call_tool("adguard", "global_get_status")
            self.assertFalse(res["ok"])
            self.assertIn("unknown tool", res["error"])

    def test_mcp_client_parses_sse_and_json_and_redacts_all_secret_formats(self):
        # Build all fake secret tokens dynamically so gitleaks stays clean
        pw = "pass" + "word" + "999"
        db_pw = "db" + "secret" + "77"
        pg_pw = "pg" + "secret" + "55"
        passph = "my" + "phrase" + "88"
        csec = "cl" + "sec" + "66"
        api_k = "key" + "_" + ("k" * 12)
        jwt_tok = "eyJ" + ("a" * 14) + "." + ("b" * 14) + "." + ("c" * 14)
        gh_tok = "ghp_" + ("g" * 28)
        op_tok = "ops_" + ("o" * 34)
        sk_tok = "sk-" + ("s" * 26)
        age_tok = "AGE-SECRET-KEY-1" + ("A" * 44)
        ha_seg = "h" * 16
        rtsp_seg = "".join(["r"] * 12)
        rtsp_url = "://".join(["rtspx", f"192.168.1.1:7441/{rtsp_seg}"])
        cook = "session_" + ("c" * 12)
        sample = "\n".join([
            f'Authorization: Bearer {api_k}',
            f'{{"Authorization":"Bearer {api_k}"}}',
            f'{{\\"Authorization\\":\\"Bearer {api_k}\\"}}',
            f'X-Api-Key: {api_k}',
            f'Cookie: sid={cook}; theme=dark',
            f'Set-Cookie: sid={cook}; HttpOnly',
            f'postgres://immich:{db_pw}@immich_postgres:5432/immich',
            f'redis://:{db_pw}@redis:6379/0',
            f'https://app.example/cb?token={api_k}&api_key={pw}',
            f'{{"password": "{pw}", "client_secret": "{db_pw}", "clientSecret": "{csec}"}}',
            f'{{\\"password\\":\\"{pw}\\",\\"clientSecret\\":\\"{csec}\\"}}',
            f'PGPASSWORD={pg_pw} DB_PASS={db_pw} x_passphrase={passph}',
            f'jwt={jwt_tok} gh={gh_tok} op={op_tok} sk={sk_tok} age={age_tok}',
            f'{rtsp_url}',
            f'http://172.30.100.13:8086/{ha_seg}',
            "-----" + "BEGIN PRIVATE KEY" + "-----\nSECRET_PEM_BODY_12345\n-----" + "END PRIVATE KEY" + "-----",
        ])
        redacted = mcp_client.redact_secrets(sample)
        for leak in (pw, db_pw, pg_pw, passph, csec, api_k, jwt_tok, gh_tok, op_tok, sk_tok, age_tok, ha_seg, rtsp_seg, cook, "SECRET_PEM_BODY_12345"):
            with self.subTest(leak=leak[:12]):
                self.assertNotIn(leak, redacted)

        sse = (
            "event: message\n"
            f'data: {{"jsonrpc":"2.0","id":2,"result":{{"content":[{{"type":"text","text":"status=ok token={api_k}"}}]}}}}\n'
        )
        parsed = mcp_client._parse_mcp_body(sse, "text/event-stream")
        txt = mcp_client.redact_secrets(mcp_client._extract_tool_text(parsed))
        self.assertIn("status=ok", txt)
        self.assertNotIn(api_k, txt)

        js = '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"vms=6"}]}}'
        self.assertEqual(mcp_client._extract_tool_text(mcp_client._parse_mcp_body(js, "application/json")), "vms=6")

    def test_probes_cover_every_real_monitoring_alert_with_zero_stale_names(self):
        # Regression test for Round 2 H6: every alert rule in docker/monitoring/ must be mapped
        import re as _re
        repo_root = ROOT.parent.parent
        real_alerts = set()
        for p in (
            *(repo_root / "docker" / "monitoring" / "prometheus" / "rules").glob("*.yml"),
            *(repo_root / "docker" / "monitoring" / "loki" / "rules" / "fake").glob("*.yml"),
        ):
            real_alerts.update(_re.findall(r"^\s*-\s*alert:\s*([A-Za-z0-9_]+)", p.read_text(encoding="utf-8"), _re.M))
        missing = sorted(real_alerts - probes.ALL_ROUTED_ALERTS)
        stale = sorted(probes.ALL_ROUTED_ALERTS - real_alerts)
        self.assertEqual(missing, [], f"Real alert(s) missing probe routing in probes.py: {missing}")
        self.assertEqual(stale, [], f"Nonexistent alert(s) in probes.py: {stale}")

    def test_probes_use_named_ro_probe_rpc_and_never_ssh_edge01(self):
        self.assertEqual(probes._extract_nas_export_path(":/mnt/hdd-pool/media/media/ebooks"), "/mnt/hdd-pool/media/media/ebooks")
        self.assertEqual(probes._extract_nas_export_path("truenas.calzone.zone:/mnt/hdd-pool/media;rm -rf /"), "")
        self.assertEqual(probes._extract_nas_export_path(":/mnt/hdd-pool/../../etc/shadow"), "")
        self.assertEqual(probes._extract_docker_volume("/var/lib/docker/volumes/grimmory_nfs-ebooks/_data"), "grimmory_nfs-ebooks")
        self.assertEqual(probes._extract_docker_volume("/var/lib/docker/volumes/bad;id/_data"), "")

        ssh_calls = []
        mcp_calls = []

        def fake_ssh(host, probe_name, *args, timeout=14):
            ssh_calls.append((host, probe_name, args))
            return {"ok": True, "source": f"ssh:{host}", "output": f"{host} {probe_name} ok", "error": ""}

        def fake_mcp(server, tool, args=None):
            mcp_calls.append((server, tool))
            return {"ok": True, "source": f"mcp:{server}/{tool}", "output": "vm105 running", "error": ""}

        with mock.patch.object(probes, "_run_ssh_ro_probe", side_effect=fake_ssh), \
                mock.patch.object(probes, "_run_mcp_probe", side_effect=fake_mcp):
            nfs_alert = {
                "labels": {
                    "alertname": "NFSMountError",
                    "device": ":/mnt/hdd-pool/media/media/ebooks",
                    "mountpoint": "/var/lib/docker/volumes/grimmory_nfs-ebooks/_data",
                }
            }
            probes.investigate(nfs_alert)
            self.assertEqual([(h, p) for h, p, _ in ssh_calls], [("nas", "nas-nfs"), ("docker-01", "docker-nfs-volume")])
            self.assertEqual(ssh_calls[0][2], ("/mnt/hdd-pool/media/media/ebooks",))
            self.assertEqual(ssh_calls[1][2], ("grimmory_nfs-ebooks",))
            self.assertEqual(mcp_calls, [("proxmox-ro", "get_vms")])

            # CriticalContainerDown for traefik MUST inspect traefik!
            ssh_calls.clear()
            mcp_calls.clear()
            probes.investigate({"labels": {"alertname": "CriticalContainerDown", "name": "traefik"}})
            self.assertIn(("docker-01", "docker-container-diag", ("traefik",)), ssh_calls)

            # EdgeBlockedAttempt MUST NEVER SSH directly into DMZ edge-01 and must NOT call 403 get_node_firewall_log!
            ssh_calls.clear()
            mcp_calls.clear()
            edge_res = probes.investigate({"labels": {"alertname": "EdgeBlockedAttempt", "host": "edge-01"}})
            self.assertEqual(ssh_calls, [], "ai-ops must NEVER SSH directly into edge-01")
            self.assertIn(("grafana", "query_loki_logs"), mcp_calls)
            self.assertNotIn(("proxmox-ro", "get_node_firewall_log"), mcp_calls)
            self.assertTrue(edge_res)

    def test_a_quote_can_not_be_trimmed_or_spliced(self):
        lines = ["volume x is NOT readable right now: Stale file handle", "Status: STOPPED", "nas (ID: 105)"]
        kept, dropped = common.verify_evidence(["readable right now", "Status: STOPPED nas (ID: 105)"], lines)
        self.assertEqual(kept, [lines[0]])
        self.assertEqual(dropped, ["Status: STOPPED nas (ID: 105)"])
        for n in (150, 219, 220, 221, 276, 900):  # quote at the start, middle and end of lines of every length
            for at in (0, n // 2, n):
                line = "x" * at + "upload failed: access denied" + "y" * (n - at)
                (shown,), _ = common.verify_evidence(["upload failed: access denied"], [line])
                self.assertIn("upload failed: access denied", common.clip(shown, 220))
        long = common.whole_line("a" * 400 + " needle here " + "b" * 400, "needle here", 120)
        self.assertIn("needle here", long)
        self.assertLessEqual(len(long), 120)

    def test_an_unrelated_probe_does_not_support_a_claim(self):
        vms = [{"label": "vms", "source": "mcp:proxmox-ro/get_vms", "ok": True, "output": "[vm] nas (ID: 105); Status: RUNNING", "error": ""}]
        claim = {"verdict": "actionable", "likely_cause": "Disk /dev/sdb on nas died and the pool is lost.", "confidence": "high"}
        e = enricher.format_embed({"labels": {"alertname": "X"}}, "x", claim, [], [], "m", 1.0, live_probes=vms)
        self.assertIn("Unverified", e["description"])
        self.assertIn("unclear · confidence low", e["footer"]["text"])
        e = enricher.format_embed({"labels": {"alertname": "X"}}, "x", {**claim, "checked": ["Status: RUNNING"]}, [], [], "m", 1.0, live_probes=vms)
        self.assertNotIn("Unverified", e["description"])

    def test_failing_canary_is_an_answer_not_a_gap(self):
        report = "### ❌ 33 of 34 checks pass\n\n**Broken:**\n- **immich/database**: answered HTTP 500"
        for name, out, ok in (("docker-canary", report, True), ("docker-canary", "", False), ("nas-nfs", report, False)):
            with self.subTest(probe=name, out=out[:10]), \
                    mock.patch.object(probes, "_ssh_key_path", return_value=Path("/k")), \
                    mock.patch.object(probes.shutil, "which", return_value="/bin/ssh"), \
                    mock.patch.object(probes.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, out, "")):
                self.assertEqual(probes._run_ssh_ro_probe("docker-01", name)["ok"], ok)

    def test_nfs_restart_is_compared_with_the_alert_time(self):
        out = "--- nfs-server ---\nnfs-server is active, last started Fri 2027-01-01 08:46:39 CST (unix 1798814799)"
        probe = {"ok": True, "source": "ssh:nas/nas-nfs", "output": out, "error": ""}
        for starts_at, want in (("2027-01-01T14:46:43Z", "restarted 4 seconds BEFORE"), ("2027-01-01T14:51:39.5Z", "restarted 5 minutes BEFORE"),
                                ("2027-01-02T14:46:39Z", "had been running for 24 hours"), ("2027-01-01T14:45:39Z", "60 seconds AFTER")):
            with self.subTest(starts_at=starts_at):
                self.assertIn(want, probes._add_restart_timing(probe, starts_at)["output"].splitlines()[0])
        for same in (probes._add_restart_timing(probe, ""), probes._add_restart_timing({**probe, "ok": False}, "2027-01-01T14:46:43Z")):
            self.assertEqual(same["output"], out)

    def test_vm_list_lines_make_sense_alone(self):
        text = "[vm] Virtual Machines\n\n[vm] nas (ID: 105)\n  - Status: RUNNING\n  - Node: pve-01\n\n[vm] edge-01 (ID: 110)\n  - Status: STOPPED\n"
        self.assertEqual(probes._one_line_per_item(text).splitlines()[1:],
                         ["[vm] nas (ID: 105); Status: RUNNING; Node: pve-01", "[vm] edge-01 (ID: 110); Status: STOPPED"])

    def test_enricher_verifies_probe_evidence_and_guards_checked_claims(self):
        live = [{"label": "nas check", "source": "ssh:nas", "ok": True,
                 "output": "nfs-server active\ninode=12345 /mnt/hdd-pool/media/media/ebooks", "error": ""}]
        _, probe_lines = probes.format_probes_for_prompt(live)
        kept, dropped = enricher.check_evidence(
            ["inode=12345 /mnt/hdd-pool/media/media/ebooks", "invented fake line"],
            [],
            [],
            probe_lines,
        )
        self.assertEqual(kept, ["inode=12345 /mnt/hdd-pool/media/media/ebooks"])
        self.assertEqual(dropped, ["invented fake line"])

        # Round 3 Blocker 4a: When NO probes ran at all (e.g. HighCPULoad on edge-01), ZERO Live checks may appear!
        no_probes_checked, no_probes_dropped = enricher.verify_checked_claims(
            ["edge-01: CPU usage checked and normal"], []
        )
        self.assertEqual(no_probes_checked, [])
        self.assertEqual(no_probes_dropped, 1)

        # Round 3 Blocker 4b: When SSH probes fail (no key mounted) and only 1 MCP probe succeeds,
        # hallucinated SSH claims MUST be dropped while grounded MCP claims are kept + GAPs emitted!
        mixed_probes = [
            {"label": "NAS NFS check", "source": "ssh:nas/nas-nfs", "ok": False, "output": "", "error": "Permission denied"},
            {"label": "docker-01 NFS check", "source": "ssh:docker-01/docker-nfs-volume", "ok": False, "output": "", "error": "ssh timed out after 14s"},
            {"label": "Proxmox VMs", "source": "mcp:proxmox-ro/get_vms", "ok": True,
             "output": "vmid=105 name=nas status=running\nvmid=106 name=docker-01 status=running", "error": ""},
        ]
        mixed_kept, mixed_dropped = enricher.verify_checked_claims(
            [
                "nas: nfs-server active, /mnt/hdd-pool/media/media/ebooks exists",
                "proxmox-ro: vmid=105 name=nas status=running",
            ],
            mixed_probes,
        )
        self.assertEqual(mixed_dropped, 1)
        self.assertFalse(any("nfs-server" in c for c in mixed_kept))
        self.assertTrue(any("105" in c and "running" in c for c in mixed_kept))
        self.assertTrue(any("GAP (nas/nas-nfs): COULD NOT CHECK" in c for c in mixed_kept))

        # A claim must be a line the probe printed. Sharing words with one is not enough.
        storage = [{"label": "nas", "source": "ssh:nas/nas-storage", "ok": True, "error": "",
                    "output": "pool: hdd-pool\nstate: DEGRADED\nerrors: No known data errors\nbackup is NOT ok since 03:00"}]
        lines, lost = enricher.verify_checked_claims(
            ["zpool hdd-pool state ONLINE, no known data errors", "nas: state: DEGRADED", "ok since 03:00"], storage)
        self.assertEqual(lost, 1)
        self.assertEqual(lines, ["nas/nas-storage: state: DEGRADED", "nas/nas-storage: backup is NOT ok since 03:00"],
                         "the whole line is shown, so an excerpt can't reverse its meaning")
        lines, lost = enricher.verify_checked_claims(["pool is fine"], storage)
        self.assertEqual((lines, lost), (["Ran, nothing quoted: nas/nas-storage"], 1))
        long_json = [{"label": "vms", "source": "mcp:proxmox-ro/get_vms", "ok": True, "error": "",
                      "output": "x" * 900 + ' "name": "nas", "status": "running" ' + "y" * 900}]
        lines, _ = enricher.verify_checked_claims(['"name": "nas", "status": "running"'], long_json)
        self.assertIn('"status": "running"', lines[0])
        self.assertLessEqual(len(lines[0]), enricher.CHECK_CHARS)

        # With nothing to back it up, no answer may look confident or green
        dead = [{"label": "x", "source": "ssh:nas/nas-nfs", "ok": False, "output": "", "error": "timeout"}]
        claim = {"verdict": "noise", "likely_cause": "All healthy, see [docs](https://evil.example).", "confidence": "high", "next_steps": "none"}
        for probes_run in ((), dead):
            e = enricher.format_embed({"labels": {"alertname": "X"}}, "x", claim, [], [], "m", 1.0, live_probes=probes_run)
            self.assertIn("Unverified", e["description"])
            self.assertIn("unclear · confidence low", e["footer"]["text"])
            self.assertNotIn("](", e["description"])
        e = enricher.format_embed({"labels": {"alertname": "X"}}, "x", claim, ["a real log line"], [], "m", 1.0)
        self.assertIn("noise · confidence high", e["footer"]["text"])
        # Malformed replies are shown as unclear instead of being lost
        enricher.format_embed({"labels": {}}, "x", {"verdict": ["a"], "confidence": 3, "checked": 7, "next_steps": {"a": 1}}, [], [], "m", 1.0)
        self.assertEqual(enricher.check_evidence(5, [], []), ([], []))

        # When ALL probes fail, verify_checked_claims MUST strip fake checked claims and emit GAPs!
        all_failed = [
            {"label": "NAS NFS check", "source": "ssh:nas", "ok": False, "output": "", "error": "Permission denied"},
            {"label": "Proxmox VMs", "source": "mcp:proxmox-ro/get_vms", "ok": False, "output": "", "error": "timeout"},
        ]
        guarded, dropped_claims = enricher.verify_checked_claims(
            ["Confirmed nfs-server is active on nas"], all_failed
        )
        self.assertEqual(dropped_claims, 1)
        self.assertTrue(all("COULD NOT CHECK" in item for item in guarded))
        self.assertFalse(any("Confirmed nfs-server" in item for item in guarded))

        # Passing live_probes=live verifies grounded claim; passing live_probes=() hides Live checks!
        embed_no_probes = enricher.format_embed(
            {"labels": {"alertname": "HighCPULoad", "host": "edge-01"}},
            "edge-01",
            {
                "verdict": "actionable",
                "likely_cause": "CPU spike on edge-01.",
                "checked": ["edge-01: checked top processes"],
                "next_steps": ["Inspect edge-01"],
                "confidence": "medium",
            },
            [],
            [],
            "qwen4-35b-a3b",
            2.1,
            live_probes=(),
        )
        self.assertNotIn("Live checks", [f["name"] for f in embed_no_probes["fields"]])

        embed = enricher.format_embed(
            {"labels": {"alertname": "NFSMountError"}},
            "grimmory_nfs-ebooks",
            {
                "verdict": "actionable",
                "likely_cause": "Stale NFS handle on grimmory_nfs-ebooks.",
                "checked": ["nas: nfs-server active, /mnt/hdd-pool/media/media/ebooks inode=12345"],
                "next_steps": ["Recreate grimmory stack via deploy.sh"],
                "confidence": "high",
            },
            kept,
            [],
            "qwen4-35b-a3b",
            4.2,
            live_probes=live,
        )
        field_names = [f["name"] for f in embed["fields"]]
        self.assertIn("Live checks", field_names)
        self.assertIn("Evidence", field_names)
        self.assertIn("Next steps", field_names)


if __name__ == "__main__":
    unittest.main()
