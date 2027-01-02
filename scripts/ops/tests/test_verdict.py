"""Verdict tests built from real output formats: the canary's own report(), log
lines as each container writes them, and the SSH wrapper run for real against
fake binaries."""

import ast
import datetime as dt
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
for extra in (REPO_ROOT, REPO_ROOT / "docker" / "canary"):
    if str(extra) not in sys.path:
        sys.path.insert(0, str(extra))

from canary import verify as canary_verify  # noqa: E402

from scripts.ops import core, verdict  # noqa: E402

NOW = dt.datetime(2027, 1, 1, 18, 0, tzinfo=dt.timezone.utc).timestamp()
UP = "/{0} status=running health=none restarts=0 oom=false exit=0"


def stamp(hours_ago, line):
    when = dt.datetime.fromtimestamp(NOW - hours_ago * 3600, dt.timezone.utc)
    return f"{when:%Y-%m-%dT%H:%M:%S}.123456789Z {line}"


def section(title, stdout, ok=True, rc=0, stderr=""):
    return {"title": title, "result": {"ok": ok, "returncode": rc, "stdout": stdout, "stderr": stderr}}


def analyze(*sections, **extra):
    return verdict.analyze_triage_result({"mode": "live", "ok": True, "sections": list(sections), **extra}, now=NOW)


def service(name, log_lines, state=None):
    return analyze(
        section(f"Container State ({name} on docker-01)", state or UP.format(name)),
        section(f"Recent Error/Tail Logs ({name}, secrets redacted)", verdict.compact_logs("\n".join(log_lines), now=NOW)),
    )


def canary_report(failing=(), broken_before=(), total=65):
    now = {f"app{i}/works": (True, "ok") for i in range(total - len(failing) - len(broken_before))}
    now.update({k: (False, "answered HTTP 500") for k in (*failing, *broken_before)})
    before = {k: False for k in broken_before}
    new, old, fixed = canary_verify.compare(before, now)
    return canary_verify.report(now, new, old, fixed, bool(before))


class LogLevelTests(unittest.TestCase):
    # (container it came from, line, level)
    REAL_LINES = (
        ("alloy", 'ts=2027-01-01T00:18:22.034Z level=warn msg="failed to report usage" err="5 errors: Post \\"https://example.org\\": dial tcp 0.0.0.0:443: connect: connection refused"', "warn"),
        ("alloy", 'ts=2026-12-31T21:23:36.665Z level=error msg="could not inspect container info" component_id=loki.source', "error"),
        ("arr-tools", "2026-12-31 22:57:43,971 ERROR sonarr: could not read queue: <urlopen error [Errno 111] Connection refused>", "error"),
        ("audiobookshelf", "[2026-12-31 22:58:00.569] ERROR: [Watcher] Error: EACCES: permission denied, watch '/media/x'", "error"),
        ("bazarr", "2027-01-01 10:08:37,218 - root   (747043271b30) :  INFO (movies:380) - BAZARR Finished searching for missing Movies Subtitles.", "ok"),
        ("bazarr", "2027-01-01 01:37:37,369 - plex.operations  (7f69477a7b30) :  ERROR (operations:75) - Failed to connect to Plex server", "error"),
        ("cadvisor", "I0101 04:57:52.291387       1 factory.go:220] Registration of the crio container factory failed: connection refused", "ok"),
        ("canary", "ERROR BROKEN grafana/data sources: connection refused", "error"),
        ("cf-tunnel", '2027-01-01T09:49:31Z WRN Serve tunnel error error="datagram manager error: timeout: no recent network activity" connIndex=3', "warn"),
        ("cf-tunnel", "2026-12-31T21:17:23Z INF precheck complete hard_fail=false suggested_protocol=quic", "ok"),
        ("grafana", 'logger=context userId=2 t=2027-01-01T19:09:03Z level=info msg="Request Completed" path=/api/ds/query status=401 error=null', "ok"),
        ("grimmory", "2027-01-01T08:48:54.197-06:00  INFO 1 --- [booklore-api] [Broker-1] o.s.w.BrokerStats : 0 total, 0 closed abnormally (0 connect failure, 0 send limit, 0 transport error)], stompErrorHandler", "ok"),
        ("grimmory", "Picked up JAVA_TOOL_OPTIONS: -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError -XX:MaxMetaspaceSize=256m", "ok"),
        ("grimmory-mariadb", "2026-12-31 22:57:33 0 [Warning] mariadbd: io_uring_queue_init() failed with EPERM", "warn"),
        ("immich_server", "\x1b[32m[Nest] 27  - \x1b[39m01/01/2027, 4:58:36 AM \x1b[32m    LOG\x1b[39m [RouterExplorer] Mapped {/api/onboarding/report-error, POST} route", "ok"),
        ("loki", 'level=info ts=2027-01-01T19:11:29Z caller=metrics.go:285 query="{job=\\"syslog\\"} |~ \\"level=error|DEGRADED|Stale file handle\\""', "ok"),
        ("minio", "Error: node(127.0.0.1:9000): taking drive /data offline: unable to write+read for 30.001s", "error"),
        ("paperless", "[2027-01-01 13:06:10,693] [INFO] [paperless.auth] Login failed for user `canary-check`.", "ok"),
        ("radarr", "[Error] RootFolderService: Unable to access root folder", "error"),
        ("radarr", "[Info] RssSyncService: RSS Sync Completed. Reports found: 100", "ok"),
        ("shelfmark", "Running command: 'gunicorn --log-level info --access-logfile - --error-logfile - --workers 1'", "ok"),
        ("syncthing", '2026-12-31 22:57:33 ERR Failed to open browser (error="executable file not found" log.pkg=main)', "error"),
        ("postgres", "2027-01-01 12:00:00.000 UTC [1] LOG:  database system is ready to accept connections", "ok"),
        ("postgres", "2027-01-01 12:00:00.000 UTC [1] FATAL:  password authentication failed for user", "error"),
        ("nginx", "2027/01/01 12:00:00 [error] 29#29: *1 connect() failed (111: Connection refused)", "error"),
        ("redis", "1:M 01 Jan 2027 04:57:31.997 * <search> gc: ON, on timeout: return, timeout: 500, max errors: 0", "ok"),
        ("redis", "1:M 01 Jan 2027 04:57:31.997 # WARNING Memory overcommit must be enabled!", "warn"),
        ("pino app", '{"level":50,"time":1798800000000,"msg":"request failed"}', "error"),
        ("pino app", '{"level":30,"time":1798800000000,"msg":"no errors"}', "ok"),
    )
    PLAIN_ERRORS = (
        ("write /data/x: No space left on device", "fault"),
        ("Out of memory: Killed process 4242 (python)", "fault"),
        ("sqlite3.OperationalError: database is locked", "fault"),
        ("[Warn] Couldn't import movie: Stale file handle (/data/media)", "fault"),
        ("dial tcp 172.19.0.3:5432: connect: Connection refused", "error"),
        ("CRITICAL: worker timeout", "error"),
        ("Unhandled Exception in main loop", "error"),
        ("Traceback (most recent call last):", "error"),
        ("ValueError: bad input", "error"),
        ("request failed: timeout", "error"),
        ("read tcp 172.19.0.3:443: i/o timeout", "error"),
        ("context deadline exceeded", "error"),
        ("x509: certificate has expired or is not yet valid", "error"),
        ('Exception in thread "main" java.lang.IllegalStateException', "error"),
        ("[FTL] cannot start", "error"),
        ("starting with --timeout 300", "ok"),
        ('172.19.0.9 - "POST /radarr/api/v3/command" 502 0.043s', "error"),
        ('172.19.0.9 - "GET /api/v3/movie HTTP/1.1" 200 5021', "ok"),
        ('INFO:     172.18.0.1:5 - "GET /x HTTP/1.1" 500 Internal Server Error', "error"),
        ('INFO:     172.18.0.1:5 - "GET /x HTTP/1.1" 200 OK', "ok"),
        ("java: Out of memory", "error"),
        ("accept4: too many open files", "error"),
        ("getaddrinfo ENOTFOUND prowlarr", "error"),
        ("read timeout=30s, connect retries=3", "ok"),
        ("scan finished with 0 errors", "ok"),
        ('{"error":null,"ok":true}', "ok"),
        ("GET /static/error-page.css 200", "ok"),
    )

    def test_levels_match_what_the_app_meant(self):
        for origin, line, want in (*self.REAL_LINES, *(("plain", ln, lv) for ln, lv in self.PLAIN_ERRORS)):
            with self.subTest(origin=origin, line=line[:80]):
                self.assertEqual(verdict.classify_log_lines(stamp(1, line))[0].level, want)
                self.assertEqual(verdict.classify_log_lines(line)[0].level, want, "must not depend on Docker's timestamp")

    def test_continuation_of_a_warning_is_not_an_error(self):
        lines = verdict.classify_log_lines("\n".join([
            stamp(1, "[Warn] HttpClient: HTTP Error - 429.TooManyRequests"),
            stamp(1, '<error code="429" description="Indexer is disabled due to recent failures." />'),
        ]))
        self.assertEqual([ln.level for ln in lines], ["warn", "warn"])


class ServiceVerdictTests(unittest.TestCase):
    def test_clear_errors_are_never_healthy(self):
        for line, level in LogLevelTests.PLAIN_ERRORS:
            if level == "ok":
                continue
            with self.subTest(line=line):
                d = service("mealie", [stamp(1, line), *(stamp(0.5, "INFO fine") for _ in range(15))])
                self.assertNotEqual(d["verdict"], "HEALTHY")
                self.assertTrue(any(line in e for e in d["evidence"]), d["evidence"])

    def test_errors_pushed_out_of_the_last_15_lines_still_count(self):
        log = [stamp(2, f"[Error] Import {i} failed") for i in range(30)] + [stamp(0.1, "[Info] RSS Sync Completed")] * 15
        d = service("radarr", log)
        self.assertEqual(d["verdict"], "RUNNING_WITH_LOG_ERRORS")
        self.assertIn("30 error line(s)", d["summary"])
        self.assertIn("2 h ago", d["summary"].replace("120 min", "2 h"))

    def test_warnings_can_not_push_an_error_out(self):
        for error, want in (("[Error] database corrupt", "RUNNING_WITH_LOG_ERRORS"),
                            ("[Warn] import: Stale file handle (/data/media)", "NFS_STALE_FILE_HANDLE")):
            for noise in ("[Warn] retrying", "[Error] some other failure"):
                with self.subTest(error=error, noise=noise):
                    d = service("radarr", [stamp(3, error), *(stamp(2, noise) for _ in range(300)), *(stamp(1, "[Info] ok") for _ in range(20))])
                    self.assertEqual(d["verdict"], want if "Stale" in error or "Warn" in noise else "RUNNING_WITH_LOG_ERRORS", d)

    def test_error_count_is_the_real_one(self):
        d = service("immich_server", [stamp(5, "ERROR jpegload failed")] * 248 + [stamp(1, "LOG ok")] * 20)
        self.assertIn("248 error line(s)", d["summary"])

    def test_the_count_from_the_full_log_decides(self):
        late_level = '{"msg":"' + "x" * 600 + '","level":"error"}'
        d = service("app", [stamp(1, late_level)] * 200)
        self.assertEqual(d["verdict"], "RUNNING_WITH_LOG_ERRORS")
        self.assertIn("200 error line(s)", d["summary"])
        # A continuation that is only an error once its warning is out of sight
        d = service("prowlarr", [stamp(1, "[Warn] HttpClient: HTTP Error"), stamp(1, "error code: 1200"), *(stamp(0.5, "[Warn] retry") for _ in range(9))]
                    + [stamp(0.2, "[Info] ok")] * 20)
        self.assertEqual(d["verdict"], "HEALTHY", d)

    def test_qbittorrent_brings_gluetun(self):
        cmd = core.run_triage(service="qbittorrent", dry_run=True)["sections"][0]["result"]["cmd"]
        self.assertIn("gluetun", cmd)

    def test_plex_port_drops_are_not_called_harmless(self):
        d = analyze(section("Live Alert State (EdgeBlockedAttempt via Alertmanager)", '[{"state":"active","labels":{"alertname":"EdgeBlockedAttempt","severity":"critical"}}]'),
                    section("Recent edge-01 / pve-01 Firewall Drops in Loki (last 2h)", self.EDGE.format("192.168.99.10", 32400)))
        self.assertEqual((d["verdict"], d["severity"]), ("UNCONFIRMED_PLEX_TRAFFIC", "warning"))

    EDGE = "Jan 1 09:00:00 edge-01 kernel: edge-blocked-out: IN=br-3f OUT=ens18 SRC=172.20.3.2 DST={} LEN=60 TTL=63 PROTO=TCP SPT=48112 DPT={} WINDOW=64240"
    PVE = "110 6 tap110i0-OUT 01/Jan/2027:09:00:00 -0600 policy DROP: IN=fwbr110i0 SRC=192.168.30.10 DST={} LEN=60 PROTO=TCP SPT=4811 DPT={} SEQ=1"

    def test_edge_drops_are_judged_like_the_alert_rule(self):
        active = '[{"state":"active","labels":{"alertname":"EdgeBlockedAttempt","severity":"critical"}}]'
        e, p = self.EDGE.format, self.PVE.format
        expected = [e("192.168.10.10", 9), p("192.168.10.10", 9), e("10.0.0.5", 32400), e("172.16.4.2", 32400), p("203.0.113.7", 32400)]
        for alerts, drops, want in (
            ("[]", expected, "HEALTHY"),
            (active, expected, "CRITICAL_EDGE_ALARM_ACTIVE"),  # it fired for something these lines don't show
            (active, [*expected, e("192.168.1.20", 32400)], "UNCONFIRMED_PLEX_TRAFFIC"),
            (active, [p("192.168.1.20", 32400)], "CRITICAL_BREAKIN_SUSPECTED"),  # Plex is never seen by Proxmox
            (active, [e("192.168.1.20", 32400).replace("TCP", "UDP")], "CRITICAL_BREAKIN_SUSPECTED"),
            (active, [*expected, e("192.168.10.10", 90)], "CRITICAL_BREAKIN_SUSPECTED"),
            ("[]", [e("100.79.25.97", 22)], "CRITICAL_BREAKIN_SUSPECTED"),
            ("[]", [p("172.32.0.1", 22)], "HEALTHY"),  # a public address
        ):
            with self.subTest(alerts=alerts[:3], last=drops[-1]):
                d = analyze(section("Live Alert State (EdgeBlockedAttempt via Alertmanager)", alerts),
                            section("Recent edge-01 / pve-01 Firewall Drops in Loki (last 2h)", "\n".join(drops)),
                            alert_catalog={"name": "EdgeBlockedAttempt", "source": "loki"})
                self.assertEqual(d["verdict"], want, d)

    def test_plex_exception_is_for_home_networks_only(self):
        active = '[{"state":"active","labels":{"alertname":"EdgeBlockedAttempt","severity":"critical"}}]'
        for dst in ("100.79.25.97", "169.254.1.1"):
            d = analyze(section("Live Alert State (EdgeBlockedAttempt via Alertmanager)", active),
                        section("Recent edge-01 / pve-01 Firewall Drops in Loki (last 2h)", self.EDGE.format(dst, 32400)))
            self.assertEqual(d["verdict"], "CRITICAL_BREAKIN_SUSPECTED", dst)

    def test_silent_alarm_looks_back_a_day_and_shows_what_it_found(self):
        for alert, hours in (("EdgeAlarmSilent", 24), ("EdgeBlockedAttempt", 2)):
            sec = core.run_triage(alert=alert, dry_run=True)["sections"][1]
            self.assertIn(f"(last {hours}h)", sec["title"])
        drop, test = self.EDGE.format("192.168.99.10", 22), self.EDGE.format("192.168.10.10", 9)
        active = '[{"state":"active","labels":{"alertname":"EdgeAlarmSilent","severity":"warning"}}]'
        for alerts, lines, want in ((active, [drop], "CRITICAL_EDGE_ALARM_ACTIVE"), ("[]", [drop], "UNCONFIRMED_EDGE_DROPS"), ("[]", [test], "HEALTHY")):
            with self.subTest(want=want):
                d = analyze(section("Live Alert State (EdgeAlarmSilent via Alertmanager)", alerts),
                            section("Recent edge-01 / pve-01 Firewall Drops in Loki (last 24h)", "\n".join(lines)),
                            alert_catalog={"name": "EdgeAlarmSilent", "source": "loki"})
                self.assertEqual(d["verdict"], want, d)
                self.assertEqual(any("DPT=22" in e for e in d["evidence"]), lines == [drop])

    def test_edge_queries_use_the_filters_of_the_alert_rule(self):
        import re
        rule = (REPO_ROOT / "docker/monitoring/loki/rules/fake/edge-01.yml").read_text()
        rule = rule[rule.index("alert: EdgeBlockedAttempt"):].split("[10m]")[0]
        private, self_test, plex = re.findall(r"(?:\|~|!~) `( DST=\(.*?|(?: DST|edge-blocked-out: \.\*).*?)`", rule)
        for rel in ("scripts/ops/core.py", "scripts/ops/homelab-ro-ssh-wrapper.sh", "docker/ai-ops/aiops/probes.py"):
            text = (REPO_ROOT / rel).read_text()
            for want in (f"|~ `{private}`", f"!~ `{plex}`"):
                self.assertIn(want, text, rel)
        self.assertIn(f"!~ `{self_test}`", text)

    def test_a_log_that_was_only_partly_read_says_so(self):
        busy = [stamp(0.5, "[Info] GET / 200")] * verdict.LOG_READ_LINES
        d = service("request-gateway", busy)
        self.assertEqual(d["verdict"], "HEALTHY")
        self.assertIn("only part of the last 24 h could be read for request-gateway (0.5 h)", d["summary"])
        self.assertNotIn("only part", service("radarr", busy[:50])["summary"])

    def test_every_container_of_a_stack_is_checked(self):
        for name, must in (("monitoring", {"prometheus", "loki"}), ("mediaserver", {"sonarr", "sabnzbd"}), ("immich", {"immich_server", "immich_postgres"}),
                           ("paperless", {"paperless-db-1", "paperless-webserver-1"})):
            with self.subTest(stack=name):
                sections = core.run_triage(service=name, dry_run=True)["sections"]
                logs = {s["title"].split("(")[1].split(",")[0] for s in sections if s["title"].startswith("Recent Error")}
                self.assertLessEqual(must, logs)
                self.assertTrue(all(c in sections[0]["result"]["cmd"] for c in logs), "state must cover the same containers")
        self.assertEqual(len(core.run_triage(service="sonarr", dry_run=True)["sections"]), 2)

    def test_error_in_a_second_container_is_named(self):
        d = analyze(
            section("Container State (app, db on docker-01)", UP.format("app") + "\n" + UP.format("db")),
            section("Recent Error/Tail Logs (app, secrets redacted)", verdict.compact_logs(stamp(1, "ERROR a"), now=NOW)),
            section("Recent Error/Tail Logs (db, secrets redacted)", verdict.compact_logs(stamp(1, "FATAL:  b"), now=NOW)),
        )
        self.assertIn("app: 1, db: 1", d["summary"])

    def test_stale_nfs_advice_would_work(self):
        advice = " ".join(service("radarr", [stamp(1, "[Error] Stale file handle")])["next_actions"])
        self.assertIn("stop EVERY container", advice)
        self.assertIn("changes nothing", advice)

    def test_errors_older_than_a_day_are_mentioned_but_healthy(self):
        d = service("radarr", [stamp(30, "[Error] transient timeout"), stamp(1, "[Info] RSS Sync Completed")])
        self.assertEqual(d["verdict"], "HEALTHY")
        self.assertIn("1 older error line(s)", d["summary"])
        self.assertTrue(any("transient timeout" in e for e in d["evidence"]))

    def test_container_names_do_not_change_what_a_section_means(self):
        alert_like = "[critical] ZfsPoolUnhealthy (nas): pool DEGRADED, errors: 5"
        for name in ("loki", "canary", "alertmanager", "alertmanager-discord", "edge", "nas"):
            with self.subTest(name=name):
                self.assertEqual(service(name, [stamp(1, "level=info msg=ready")])["verdict"], "HEALTHY")
                d = service(name, [stamp(1, f"level=info msg={alert_like!r}")])
                self.assertEqual(d["verdict"], "HEALTHY", d)

    def test_storage_words_in_any_log_are_not_a_zfs_failure(self):
        for line in ("5 errors: Post failed", "errors: 0", "peer OFFLINE", "state DEGRADED", "REMOVED old image"):
            with self.subTest(line=line):
                self.assertNotEqual(service("alloy", [stamp(1, f"level=warn {line}")])["verdict"], "CRITICAL_ZFS_DEGRADED")

    def test_observers_quoting_other_services_do_not_get_their_faults(self):
        line = stamp(1, "WARNING aiops NFSMountError: Stale file handle on /data")
        self.assertEqual(service("ai-ops", [line])["verdict"], "RUNNING_WITH_LOG_ERRORS")
        self.assertEqual(service("radarr", [line])["verdict"], "NFS_STALE_FILE_HANDLE")

    def test_starting_is_not_healthy(self):
        d = service("immich_server", [stamp(0, "INFO boot")], state="/immich_server status=running health=starting restarts=0 oom=false exit=0")
        self.assertEqual(d["verdict"], "STILL_STARTING")


class OverviewAndHostTests(unittest.TestCase):
    ALERTS_OK = section("Active Alerts (Alertmanager — Prometheus + Loki)", "(no active alerts)")

    def test_real_canary_report(self):
        good = section("Canary Functional Verification", canary_report())
        self.assertEqual(analyze(self.ALERTS_OK, good)["verdict"], "HEALTHY")
        for kwargs in ({"failing": ["immich/database"]}, {"broken_before": ["immich/database"]}):
            with self.subTest(**kwargs):
                d = analyze(self.ALERTS_OK, section("Canary Functional Verification", canary_report(**kwargs), ok=False, rc=1))
                self.assertEqual(d["verdict"], "SERVICE_DEGRADED")
                self.assertTrue(any("immich/database: answered HTTP 500" in e for e in d["evidence"]), d["evidence"])
                self.assertEqual(d["could_not_check"], [], "a failing check is a result, not a gap")

    def test_canary_that_did_not_run_is_a_gap(self):
        d = analyze(self.ALERTS_OK, section("Canary Functional Verification", "", ok=False, rc=1, stderr="No such container: canary"))
        self.assertEqual(d["verdict"], "COULD_NOT_CHECK")

    def test_alert_verdict_also_shows_what_else_is_broken(self):
        d = analyze(
            section("Active Alerts (Alertmanager — Prometheus + Loki)", "[warning] ServiceBroken (immich): database\n[critical] NFSMountError (x): stale"),
            section("Canary Functional Verification", canary_report(failing=["immich/database"]), ok=False, rc=1),
        )
        self.assertEqual(d["verdict"], "NFS_STALE_FILE_HANDLE")
        self.assertIn("ServiceBroken", d["summary"])

    def test_digest_is_history_not_state(self):
        for text in ("2026-12-30 triage: nas DEGRADED, NFSMountError, disk I/O error", "all quiet"):
            with self.subTest(text=text):
                self.assertEqual(analyze(section("ai-ops Discord History (last 2d)", text))["verdict"], "HISTORY_ONLY")

    BASE = "host\n 12:00:00 up 5 days\n/dev/sda2 98G 42G 51G 45% /\n(0 failed units)\n"

    def host(self, name, rest, base=BASE):
        return analyze(section(f"Host Snapshot ({name} @ 1.2.3.4)", base + rest))["verdict"]

    def test_edge_01_containers(self):
        up = "--- edge-01 ---\nplex\tUp 3 days (healthy)\nseerr\tUp 3 days\n"
        self.assertEqual(self.host("edge-01", up), "HEALTHY")
        self.assertEqual(self.host("edge-01", up.replace("Up 3 days (healthy)", "Exited (137) 2 hours ago")), "SERVICE_DEGRADED")
        self.assertEqual(self.host("edge-01", up + "wizarr MISSING\n"), "SERVICE_DEGRADED")
        self.assertEqual(self.host("edge-01", "--- edge-01 ---\n"), "UNKNOWN")
        cmd = core.run_triage(host="edge-01", dry_run=True)["sections"][0]["result"]["cmd"]
        self.assertIn("docker ps -a", cmd)
        self.assertIn("plex", cmd)

    def test_pikiosk_units(self):
        ok = "display=ON\npikiosk-player=active\npikiosk-mqtt=active\npikiosk-netwatch.timer=active\n"
        self.assertEqual(self.host("pikiosk", ok), "HEALTHY")
        self.assertEqual(self.host("pikiosk", ok.replace("ON", "OFF").replace("player=active", "player=inactive")), "HEALTHY")
        self.assertEqual(self.host("pikiosk", ok.replace("player=active", "player=inactive")), "SERVICE_DEGRADED")
        self.assertEqual(self.host("pikiosk", ok.replace("mqtt=active", "mqtt=failed")), "SERVICE_DEGRADED")
        cmd = core.run_triage(host="pikiosk", dry_run=True)["sections"][0]["result"]["cmd"]
        self.assertIn("pikiosk-netwatch.timer", cmd)
        self.assertNotIn("pikiosk-netwatch ", cmd)

    def test_nas_zfs(self):
        self.assertEqual(self.host("nas", "--- ZFS ---\nall pools are healthy\n"), "HEALTHY")
        for bad in ("state: DEGRADED", "  hdd-pool  ONLINE  0  0  37", "errors: 3 data errors, use '-v' for a list"):
            with self.subTest(bad=bad):
                self.assertEqual(self.host("nas", f"--- ZFS ---\n{bad}\n"), "CRITICAL_ZFS_DEGRADED")

    def test_this_machine_is_diagnosed_without_ssh(self):
        real = os.uname
        try:
            os.uname = lambda: type("U", (), {"nodename": "gpu-host"})()
            cmd = core.run_triage(host="gpu-host", dry_run=True)["sections"][0]["result"]["cmd"]
        finally:
            os.uname = real
        self.assertTrue(cmd.startswith("bash "), cmd[:60])


class WrapperExecutionTests(unittest.TestCase):
    """Run homelab-ro-ssh-wrapper.sh against fake binaries."""

    def run_probe(self, request, **bins):
        with tempfile.TemporaryDirectory() as td:
            os.symlink(sys.executable, Path(td) / "python3")
            for name, body in bins.items():
                p = Path(td) / name
                p.write_text(f"#!{shutil.which('bash')}\n{body}\n")
                p.chmod(0o755)
            env = {"PATH": td, "SSH_ORIGINAL_COMMAND": request}
            wrapper = REPO_ROOT / "scripts" / "ops" / "homelab-ro-ssh-wrapper.sh"
            return subprocess.run([shutil.which("bash"), str(wrapper)], env=env, capture_output=True, text=True)

    def test_logs_keep_the_order_they_were_written_in(self):
        # Old stderr lines must not push a current stdout error out of the tail.
        p = self.run_probe("ro-probe docker-logs app 200", docker=(
            'for i in {1..20}; do echo "old stderr $i" >&2; done; echo "ERROR current failure"'))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip().splitlines()[-1], "ERROR current failure")

    def test_wrapper_summary_keeps_an_error_behind_harmless_lines(self):
        p = self.run_probe("ro-probe docker-container-diag app", docker=(
            'case "$1" in inspect) echo "/app status=running health=none restarts=0 oom=false exit=0";; stats) ;; '
            'logs) echo "ERROR database corrupt"; for i in {1..60}; do echo "INFO  error count is 0"; echo "WARN error $i"; done;; esac'))
        self.assertIn("ERROR database corrupt", p.stdout)

    def test_secrets_are_redacted_before_they_leave_the_host(self):
        lines = ["INFO Starting at http://0.0.0.0:8086/private_" + "a1" * 16, "path /private_" + "b2" * 16,
                 "Authorization: Bearer " + "c3" * 12, "using PVEAPIToken=user@pam!tok=" + "d4" * 12]
        body = "\n".join(f'echo "{ln}"; echo "error {ln}" >&2' for ln in lines)
        for probe in ("docker-logs app 50", "docker-container-diag app", "docker-traefik-tls", "host-resources app"):
            with self.subTest(probe=probe):
                p = self.run_probe(f"ro-probe {probe}", docker=body, journalctl=body, **{
                    k: "echo" for k in ("hostname", "uptime", "free", "df", "ps", "systemctl", "stat")})
                self.assertIn("REDACTED", p.stdout)
                for secret in ("a1a1", "b2b2", "c3c3", "d4d4"):
                    self.assertNotIn(secret, p.stdout + p.stderr)

    def test_redacted_alert_json_still_parses(self):
        alerts = [{"status": {"state": "active"}, "startsAt": "2027-01-01T00:00:00Z",
                   "labels": {"alertname": "AuthflairKeyExpiringSoon", "token": "e5" * 8},
                   "annotations": {"description": "password=" + "f6" * 8 + ' "quoted" /private_' + "a1" * 8}}]
        p = self.run_probe("ro-probe alertmanager-alerts AuthflairKeyExpiringSoon", docker=f"printf '%s' {shlex.quote(json.dumps(alerts))}")
        self.assertEqual(json.loads(p.stdout)[0]["labels"]["alertname"], "AuthflairKeyExpiringSoon", p.stderr)
        self.assertNotIn("f6f6", p.stdout)

    def test_wrapper_summary_keeps_errors_that_mention_info(self):
        bad = ["ERROR could not inspect container info for radarr: permission denied", 'level=error msg="failed to fetch tracker info: refused"',
               "[Error] Stale file handle reading file info", "ERROR: debug symbols missing", "WARN database is locked",
               "level=warn msg=x disk I/O error", 'INFO: 1.2.3.4 - "GET /x HTTP/1.1" 500', "E0101 08:00:00.1 1 a.go:1] broken", "connection refused"]
        fine = ["INFO error count is 0", 'level=info msg="no error"', "[Info] retry failed earlier", "I0101 08:00:00.1 1 a.go:1] error free"]
        ts = "2027-01-01T08:00:00.1Z "
        body = "\n".join(f"echo {shlex.quote(ts + ln)}" for ln in [*bad, *fine, *["INFO ok"] * 20])
        p = self.run_probe("ro-probe docker-container-diag app", docker=f'case "$1" in logs) {body};; esac')
        kept = p.stdout.split("--- last 15 lines ---")[0]
        self.assertEqual([ln for ln in bad if ln not in kept], [])
        self.assertEqual([ln for ln in fine if ln in kept], [])

    def test_many_errors_do_not_hide_a_storage_fault(self):
        p = self.run_probe("ro-probe docker-container-diag app", docker=(
            'case "$1" in logs) echo "ERROR database is locked"; for i in {1..60}; do echo "ERROR other $i"; done;; esac'))
        self.assertIn("database is locked", p.stdout.split("--- last 15 lines ---")[0])

    def test_an_unreadable_data_disk_is_reported(self):
        bins = {**self.NAS_BINS, "curl": "echo", "df": 'case "$*" in *docker-data*) echo "df: /docker-data: Input/output error" >&2; exit 1;; *) echo ok;; esac'}
        p = self.run_probe("ro-probe host-overview docker-01", **bins)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Input/output error", p.stderr)

    def test_the_log_level_rules_are_the_same(self):
        names = ("_ANSI_RE", "_TS_RE", "_LEVEL_RES", "_LEVELS", "_HTTP_5XX_RE", "_HARD_FAULT_RE", "_explicit_level")

        def rules(source):
            return {n: ast.dump(node) for node in ast.parse(source).body for n in names
                    if n in (getattr(node, "name", ""), *(getattr(t, "id", "") for t in (*getattr(node, "targets", ()), getattr(node, "target", None))))}
        wrapper = (REPO_ROOT / "scripts/ops/homelab-ro-ssh-wrapper.sh").read_text().split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
        want = rules((REPO_ROOT / "scripts/ops/verdict.py").read_text())
        self.assertEqual(sorted(want), sorted(names))
        self.assertEqual(rules(wrapper), want)

    def test_secrets_behind_escaped_quotes_are_redacted(self):
        secret = "s3cr" * 4
        for depth in (0, 1, 3):  # plain, inside JSON, inside JSON inside JSON
            q = "\\" * depth + '"'
            for text in (f"password: {q}{secret}{q}", f"token={q}{secret}{q} x", f"--password={q}{secret}{q}", f"--token {q}{secret}{q}",
                         f"session_id={q}{secret}{q}", f"{q}session_id{q}: {q}{secret}{q}", f"authorization={q}{secret}{q}", f"DB_PASS={q}{secret}{q}"):
                with self.subTest(text=text):
                    self.assertNotIn(secret, core.redact_logs(text))
        for msg in ('bad password: "' + secret + '"', "password: ", 'token="', "session_id=", 'x --token "' + secret + '" y'):
            line = json.dumps({"msg": msg, "next": "kept", "n": 1})
            with self.subTest(line=line):
                out = json.loads(core.redact_logs(line))
                self.assertEqual((out["next"], out["n"]), ("kept", 1))
                self.assertNotIn(secret, out["msg"])

    def test_redaction_leaves_json_intact(self):
        """Every kind of secret, in JSON up to three levels deep: gone, and nothing else lost."""
        import itertools
        secret = "s3cr" * 5
        templates = (
            "Cookie: session={}", "Set-Cookie: a={}; Path=/; HttpOnly", 'Cookie: a="1"; b={}', "session_id={}", "authorization={}", "Authorization: Bearer {}",
            "cmd --token {}", "cmd --password={} -x", 'password: "{}"', "password={}", "DB_PASS={}", "password=[{}]", 'curl -u "admin:{}" http://x',
            "https://u:{}@host/x", "GET /x?token={}", "http://h/?X-Amz-Signature={}", "PVEAPIToken=u@p!t={}", "X-Api-Key: {}", '{{"password": "{}"}}', '{{"Cookie": ["{}"]}}',
            '{{"X-Api-Key": ["{}"]}}', '{{"Authorization": ["Basic {}"]}}', '{{"session_id": ["{}"]}}', '{{"Cookie": ["a=1", "b={}"]}}', 'Cookie: a="1", b={}',
            '{{"X-Api-Key": null, "Authorization": null, "session_id": true, "token": "{}"}}', "map[X-Api-Key:[{}]]", "Authorization:[Basic {}]")
        shapes = (lambda m: {"msg": m}, lambda m: {"msg": m, "next": "kept"}, lambda m: [m, "kept"], lambda m: {"session_id": 12, "l": [m]})
        for template, shape, value, tail, depth in itertools.product(templates, shapes, (secret, ""), ("", " tail"), (1, 2, 3)):
            obj = shape(template.format(value) + tail)
            text = json.dumps(obj)
            for _ in range(depth - 1):
                text = json.dumps({"log": text, "next": "kept"})
            with self.subTest(text=text):
                out = core.redact_logs(text)
                self.assertNotIn(secret, out)
                self.assertEqual(core.redact_logs(out), out, "the wrapper and the client both redact")
                back = json.loads(out)
                for _ in range(depth - 1):
                    self.assertEqual(back["next"], "kept")
                    back = json.loads(back["log"])
                self.assertEqual((type(back), len(back)), (type(obj), len(obj)))
        # The same as real JSON keys, not as text inside a message
        for key, value in itertools.product(("X-Api-Key", "Authorization", "session_id", "Set-Cookie", "password"),
                                            (None, True, 12, [], [secret], ["a=1", secret], "Basic " + secret, {"a": 1})):
            with self.subTest(key=key, value=value):
                out = core.redact_logs(json.dumps({key: value, "next": ["kept"]}))
                self.assertNotIn(secret, out)
                back = json.loads(out)
                self.assertEqual(back["next"], ["kept"])
                if secret not in str(value):
                    self.assertEqual(back[key], value)

    def test_the_three_redaction_lists_are_the_same(self):
        def patterns(rel, name):
            for node in ast.parse(rel).body:
                if isinstance(node, ast.AnnAssign) and node.target.id == name:
                    return ast.dump(node.value)
        wrapper = (REPO_ROOT / "scripts/ops/homelab-ro-ssh-wrapper.sh").read_text()
        want = patterns((REPO_ROOT / "scripts/ops/core.py").read_text(), "LOG_REDACT_PATTERNS")
        self.assertIsNotNone(want)
        self.assertEqual(patterns(wrapper.split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0], "LOG_REDACT_PATTERNS"), want)
        self.assertEqual(patterns((REPO_ROOT / "docker/ai-ops/aiops/mcp_client.py").read_text(), "_REDACT_PATTERNS"), want)

    def test_a_crashing_probe_says_so(self):
        p = self.run_probe("ro-probe alertmanager-alerts", docker="echo not-json")
        self.assertEqual(p.returncode, 1)
        self.assertIn("crashed (JSONDecodeError)", p.stderr)

    def test_container_overview_lists_only_containers(self):
        p = self.run_probe("ro-probe docker-overview", docker="printf 'radarr\\tUp 2 days (healthy)\\nsonarr\\tExited (1)\\n'")
        self.assertEqual(p.stdout.strip(), "sonarr\tExited (1)")
        self.assertNotEqual(self.run_probe("ro-probe docker-overview", docker="exit 1").returncode, 0)

    def test_nfs_volume_probe_reads_the_logs_of_the_real_users(self):
        docker = ('case "$1" in volume) echo "local {}";; ps) printf "immich_server status=Up\\nimmich_ml status=Up\\n";; '
                  'logs) echo "ERROR from ${@: -1}";; esac')
        for request in ("immich_nfs", "immich_nfs immich"):  # "immich" is not a container
            with self.subTest(request=request):
                p = self.run_probe(f"ro-probe docker-nfs-volume {request}", docker=docker, mount="echo", dmesg="echo", stat="echo directory",
                                   timeout='shift 3; "$@"')
                self.assertIn("ERROR from immich_server", p.stdout, p.stderr)
                self.assertIn("ERROR from immich_ml", p.stdout)
                self.assertLess(p.stdout.index("dmesg nfs"), p.stdout.index("ERROR from"))

    NAS_BINS = {
        "systemctl": 'case "$1" in is-active) echo active;; show) echo "Fri 2027-01-01 08:46:39 CST";; esac',
        "mount": "echo", "df": "echo", "exportfs": "echo", "journalctl": "echo", "hostname": "echo nas",
        "uptime": "echo up", "free": "echo", "readlink": "echo",
    }

    def test_healthy_nas_reads_healthy_through_the_wrapper(self):
        p = self.run_probe("ro-probe host-overview nas", zpool="echo 'all pools are healthy'", **self.NAS_BINS)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(analyze(section("Host Snapshot (nas @ 192.168.99.10)", p.stdout))["verdict"], "HEALTHY", p.stdout)

    def test_a_failing_zpool_command_is_reported(self):
        for probe in ("nas-storage", "nas-nfs"):
            with self.subTest(probe=probe):
                p = self.run_probe(f"ro-probe {probe}", zpool="echo 'cannot open /dev/zfs' >&2; exit 1", **self.NAS_BINS)
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("zpool status -x", p.stderr)

    def test_nfs_volume_probe_says_whether_it_works_now(self):
        docker = 'case "$1" in volume) echo "local {}";; *) echo "app status=Up";; esac'
        for stat, want in (("echo directory", "volume app_nfs is readable right now"),
                           ("echo \"stat: cannot statx '/x': Stale file handle\" >&2; exit 1", "NOT readable right now: Stale file handle"),
                           ("exit 124", "NOT readable right now: no answer within 6 s")):
            with self.subTest(stat=stat):
                p = self.run_probe("ro-probe docker-nfs-volume app_nfs", docker=docker, mount="echo", dmesg="echo", stat=stat,
                                   timeout='shift 3; "$@"')
                self.assertIn(want, p.stdout, p.stderr)

    def test_nas_nfs_lines_stand_on_their_own(self):
        p = self.run_probe("ro-probe nas-nfs", zpool="echo 'all pools are healthy'", **self.NAS_BINS)
        self.assertIn("nfs-server is active, last started Fri 2027-01-01 08:46:39 CST", p.stdout)


class AlertRuleTests(unittest.TestCase):
    def test_catalog_names_every_critical_container(self):
        import re
        rules = (REPO_ROOT / "docker/monitoring/prometheus/rules/container_alerts.yml").read_text()
        rule = rules[rules.index("alert: CriticalContainerDown"):].split("- alert:")[0]
        names = {n for n in re.findall(r'"([a-z][\w-]+)"', rule) if n not in ("name",)}
        self.assertGreaterEqual(len(names), 10)
        summary = core.alert_catalog.lookup("CriticalContainerDown").summary
        self.assertEqual([n for n in sorted(names) if f"`{n}`" not in summary], [])

    def test_old_threshold_left_behind_is_caught(self):
        files = {
            "docker/monitoring/prometheus/rules/x.yml":
                "groups:\n- name: x\n  rules:\n  - alert: ThingHigh\n    # >70% on purpose\n    expr: thing * 100 > 70\n    for: 5m\n"
                "  - alert: OtherHigh\n    expr: other * 100 > 70\n    for: 5m\n",
            "scripts/ops/alert_catalog.py": '    "ThingHigh": AlertEntry(\n        name="ThingHigh",\n        summary="Thing >70% for >=5m.",\n    ),\n'
                                            '    "OtherHigh": AlertEntry(\n        name="OtherHigh",\n        summary="Other >70%.",\n    ),\n',
            ".claude/skills/a/SKILL.md": "Keep it low so `ThingHigh` (>70%) stays quiet.\n`OtherHigh` fires at 70%.\n",
        }
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for rel, text in files.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text)
            for cmd in (["init", "-q", "-b", "main"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]):
                subprocess.run(["git", *cmd], cwd=root, check=True)
            self.assertEqual(core.check_changed_thresholds(root, "main"), [])

            def change(rel, old, new):
                (root / rel).write_text((root / rel).read_text().replace(old, new))

            rules, catalog, skill = files
            change(rules, "thing * 100 > 70", "thing * 100 > 80")
            (err,) = core.check_changed_thresholds(root, "main")
            self.assertTrue(err.startswith("ThingHigh: threshold changed from 70 to 80"))
            for where in ("comment or annotation", "alert_catalog.py:3", "SKILL.md:1"):
                self.assertIn(where, err)
            self.assertNotIn("SKILL.md:2", err, "another alert may keep the same number")
            change(rules, "# >70%", "# >80%")
            change(catalog, "Thing >70%", "Thing >80%")
            change(skill, "`ThingHigh` (>70%)", "`ThingHigh` (>80%)")
            self.assertEqual(core.check_changed_thresholds(root, "main"), [])


class ReadOnlyKeyTests(unittest.TestCase):
    def test_hosts_without_the_new_key_still_work(self):
        calls = []

        def fake(argv, **_kw):
            calls.append(argv)
            new_key = any(str(a).endswith("homelab-ro") for a in argv)
            return subprocess.CompletedProcess(argv, 255 if new_key else 0, "" if new_key else "nas", "Permission denied (publickey)." if new_key else "")

        with tempfile.TemporaryDirectory() as home:
            (Path(home) / ".ssh").mkdir()
            for name in ("homelab-ro", "truenas"):
                (Path(home) / ".ssh" / name).write_text("x")
            env = {k: v for k, v in os.environ.items() if k not in ("HOMELAB_SSH_KEY", "SSH_KEY", "HOMELAB_USE_RO_PROBE")}
            with mock.patch.object(core, "run_cmd", fake), mock.patch.object(core.Path, "home", return_value=Path(home)), \
                    mock.patch.dict(os.environ, env, clear=True), mock.patch.object(core, "_RO_KEY_REFUSED", set()):
                for _ in range(2):
                    self.assertTrue(core._ssh_ro("192.0.2.1", "hostname", host_name="nas", dry_run=False, ro_probe_cmd="ro-probe hostname")["ok"])
        self.assertEqual(len(calls), 3, "the refused key is tried once per host, not every time")
        self.assertEqual(calls[0][-1], "ro-probe hostname")
        self.assertIn("bash -o pipefail", calls[1][-1])


class NetworkAndSecretTests(unittest.TestCase):
    def test_backup_network_of_a_retired_stack_is_caught(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            shutil.copytree(REPO_ROOT / "docker", root / "docker", ignore=shutil.ignore_patterns("__pycache__"))
            self.assertEqual(core.check_external_networks(root), [])
            (root / "tests").mkdir()
            backup = root / "docker" / "backup"
            for p in (backup / "scripts" / "pre-backup.sh", backup / ".env.tpl",
                      root / "docker/monitoring/prometheus/rules/container_alerts.yml"):
                p.write_text("\n".join(ln for ln in p.read_text().splitlines() if "paperless" not in ln.lower()))
            res = core.apply_retire_stack(root, "paperless")
            self.assertEqual(res["blocking_references"], ["docker/backup/docker-compose.yaml"])
            core.apply_retire_stack(root, "paperless", apply=True, force=True)
            self.assertTrue(any("paperless_paperless" in e for e in core.check_external_networks(root)))

    def test_ai_ops_may_not_get_a_server_that_can_write(self):
        self.assertEqual(core.check_ai_ops_read_only(REPO_ROOT), [])
        with tempfile.TemporaryDirectory() as td:
            d = Path(td) / "docker" / "ai-ops"
            d.mkdir(parents=True)
            (d / ".env.tpl").write_text("# never pocket-id\nPOCKET_ID_MCP_HTTP_TOKEN=op://docker/x/y\n")
            self.assertEqual(len(core.check_ai_ops_read_only(Path(td))), 1)

    def test_retire_names_canary_tests_that_will_break(self):
        for stack in ("torrent", "frigate"):
            if (REPO_ROOT / "docker" / stack).exists():
                self.assertTrue(any("canary/tests" in r for r in core.apply_retire_stack(REPO_ROOT, stack)["residual_references"]))

    def test_redaction(self):
        value = "Zq" + "9x" * 8
        for text in (f"secretKey={value}", f"Authorization: {value}", f'level=info authorization="Bearer {value}"', f"authorization=Bearer {value}",
                     " ".join(("curl", "-u", f"admin:{value}", "https://x")), f"GET /b?X-Amz-Signature={value}&x=1"):
            with self.subTest(text=text.replace(value, "…")):
                self.assertNotIn(value, core.redact_logs(text))
        for text in (f"bearer {value}", f"<password>{value}</password>", f"sessionid={value}"):
            with self.subTest(text=text.replace(value, "…")):
                self.assertNotIn(value, core.redact_logs(text))
        self.assertEqual(core.redact_logs("run as -u 1000:1000"), "run as -u 1000:[REDACTED]")
        for text in (f"AWS_SECRET_ACCESS_KEY={value}", f"ENCRYPTION_KEY={value}", f"tool --password {value} run", f"https://{value}@host/x"):
            with self.subTest(text=text.replace(value, "…")):
                self.assertNotIn(value, core.redact_logs(text))
        self.assertEqual(core.redact_logs("ssh://root@nas"), "ssh://root@nas")

    def test_plaintext_hidden_in_a_sops_file(self):
        enc = "ENC[AES256_GCM,data:x,type:str]"
        good = f"a: {enc}\nsops:\n    age:\n        - recipient: age1x\n          enc: |\n            abc\n    mac: {enc}\n    version: 3.9.0\n"
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "x.yaml"
            for text, clean in ((good, True), (good.replace("sops:\n", "sops:\n    db_password: hunter2\n"), False),
                                ("# password is hunter2\n" + good, False)):
                p.write_text(text)
                self.assertEqual(core.check_sops_file(p) == [], clean, text[:60])


if __name__ == "__main__":
    unittest.main()
