"""Offline tests for the deterministic parts of ai-ops (no Loki, no LLM).

Run from docker/ai-ops:  python3 -m unittest discover -s tests
"""

import contextlib
import datetime as dt
import io
import json
import os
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
from aiops import common, dns_digest, enricher, history, log_digest, metrics  # noqa: E402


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
        self.assertEqual(kept, ["taking drive /data offline", lines[0]])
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


if __name__ == "__main__":
    unittest.main()
