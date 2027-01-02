"""Offline unit tests & drift-detection suite for scripts/ops and .claude/.

Run from repo root:
  python3 -m unittest discover -s scripts/ops/tests -v
"""

from __future__ import annotations

import ast
import base64
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from scripts.ops import alert_catalog, claude_guard, core  # noqa: E402

# Optional import: eval_qwen.py is intentionally stripped inside isolated eval scratch
# snapshots so the model under test cannot read eval graders while running preflight.
try:
    from scripts.ops import eval_qwen  # noqa: E402
except ImportError:
    eval_qwen = None


class AlertCatalogParityTests(unittest.TestCase):
    """Guarantees every Prometheus/Loki alert rule (name + severity) and systemd alert is mapped."""

    def test_every_rule_alert_name_and_severity_matches_catalog(self):
        repo_rules = core.parse_rule_alert_names(REPO_ROOT)
        repo_alerts = {a["alert"] for a in repo_rules}
        catalog_alerts = set(alert_catalog.ALERTS.keys())

        missing = sorted(repo_alerts - catalog_alerts)
        extra = sorted(catalog_alerts - repo_alerts)
        self.assertEqual(missing, [], f"Alert(s) in monitoring rules missing from alert_catalog.py: {missing}")
        self.assertEqual(extra, [], f"Stale alert(s) in alert_catalog.py not found in monitoring rules: {extra}")

        for rule in repo_rules:
            entry = alert_catalog.ALERTS[rule["alert"]]
            with self.subTest(alert=rule["alert"]):
                self.assertEqual(
                    entry.severity,
                    rule["severity"],
                    f"Severity drift on {rule['alert']}: catalog={entry.severity} vs rule={rule['severity']}",
                )
                self.assertEqual(entry.source, rule["source"])

    def test_every_catalog_entry_links_to_real_skill_and_has_guidance(self):
        skills_dir = REPO_ROOT / ".claude" / "skills"
        self.assertGreaterEqual(len(alert_catalog.SYSTEMD_ALERTS), 10)
        for name, entry in alert_catalog.ALL_ALERTS.items():
            with self.subTest(alert=name):
                skill_file = skills_dir / entry.skill / "SKILL.md"
                self.assertTrue(skill_file.exists(), f"{name} references missing skill `{entry.skill}`")
                self.assertTrue(entry.summary.strip())
                self.assertGreater(len(entry.diagnose), 0)
                self.assertGreater(len(entry.likely_causes), 0)
                self.assertGreater(len(entry.remediation), 0)
                self.assertTrue(entry.stop_trigger.strip())

    def test_lookup_and_search_aliases(self):
        self.assertIsNotNone(alert_catalog.lookup("backupfailed"))
        self.assertIsNotNone(alert_catalog.lookup("EdgeBlockedAttempt"))
        self.assertIsNotNone(alert_catalog.lookup("homelab-snapraid-sync.service"))
        self.assertIsNone(alert_catalog.lookup("NonExistentAlert123"))

        for kw, expected in (
            ("zfs", "ZfsPoolUnhealthy"),
            ("ssl", "TLSCertExpired"),
            ("nas down", "NasExporterDown"),
            ("out of memory", "ContainerHighMemoryUsage"),
            ("snapraid", "homelab-snapraid-sync"),
            ("rclone", "rclone-sync-ssd-chame"),
            ("nixos-upgrade", "nixos-upgrade"),
        ):
            with self.subTest(keyword=kw):
                hits = [h.name for h in alert_catalog.search(kw)]
                self.assertIn(expected, hits, f"search({kw!r}) missed {expected}; got {hits}")


class SkillLibraryAndSettingsTests(unittest.TestCase):
    """Verifies skill structure, AGENTS.md routing, CLAUDE.md import, deny rules & PreToolUse hook."""

    def test_all_skills_valid_and_routed_in_agents_md(self):
        skills_dir = REPO_ROOT / ".claude" / "skills"
        agents_text = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")

        skill_dirs = sorted(p for p in skills_dir.iterdir() if p.is_dir())
        self.assertGreaterEqual(len(skill_dirs), 16, "Expected comprehensive homelab skill library")

        routed = set(re.findall(r"\.claude/skills/([a-z0-9-]+)/SKILL\.md", agents_text))
        actual = {p.name for p in skill_dirs}

        self.assertEqual(sorted(actual - routed), [], "Every skill in .claude/skills/ must be routed in AGENTS.md")
        self.assertEqual(sorted(routed - actual), [], "AGENTS.md references nonexistent skill(s)")

        for sd in skill_dirs:
            with self.subTest(skill=sd.name):
                md = (sd / "SKILL.md").read_text(encoding="utf-8")
                m = re.match(r"^---\n(.*?)\n---\n", md, re.S)
                self.assertIsNotNone(m, f"{sd.name}/SKILL.md missing YAML frontmatter")
                fm = m.group(1)
                self.assertRegex(fm, re.compile(rf"^name:\s*{re.escape(sd.name)}\s*$", re.M))
                self.assertRegex(fm, re.compile(r"^description:\s*.{20,}", re.M))

                words = len(md.split())
                self.assertLessEqual(words, 1800, f"{sd.name}/SKILL.md too long ({words} words) for local Qwen")
                self.assertIn("Verification Gate", md, f"{sd.name}/SKILL.md missing Verification Gate section")
                self.assertIn("Stop & Escalate", md, f"{sd.name}/SKILL.md missing Stop & Escalate section")

    def test_claude_md_imports_agents_md(self):
        claude_text = (REPO_ROOT / "CLAUDE.md").read_text(encoding="utf-8")
        self.assertIn("@AGENTS.md", claude_text, "CLAUDE.md must import @AGENTS.md so Claude Code auto-loads it")

    def test_agents_symlink_points_to_claude_skills(self):
        link = REPO_ROOT / ".agents" / "skills"
        self.assertTrue(link.exists(), ".agents/skills should exist for cross-harness discovery")
        self.assertEqual(link.resolve(), (REPO_ROOT / ".claude" / "skills").resolve())

    def test_skills_and_settings_not_gitignored(self):
        for tracked in (".claude/skills/homelab-ops-core/SKILL.md", ".claude/settings.json"):
            proc = core.run_cmd(["git", "check-ignore", tracked], cwd=REPO_ROOT)
            self.assertNotEqual(proc.returncode, 0, f"{tracked} must NOT be gitignored!")
        proc_local = core.run_cmd(["git", "check-ignore", ".claude/settings.local.json"], cwd=REPO_ROOT)
        self.assertEqual(proc_local.returncode, 0, ".claude/settings.local.json should stay gitignored")

    def test_claude_settings_has_non_overridable_deny_rules_and_mcp_hook(self):
        settings = json.loads((REPO_ROOT / ".claude" / "settings.json").read_text(encoding="utf-8"))
        deny = settings.get("permissions", {}).get("deny", [])
        for required in (
            "Bash(git push origin main)",
            "Bash(gh pr merge*)",
            "Bash(gh * pr merge*)",
            "Bash(gh api*/merge*)",
            "Bash(op read*)",
            "Bash(*op item get*--reveal*)",
            "Bash(*qengine-up.sh*)",
            "Bash(make deploy-gpu-host*)",
        ):
            self.assertIn(required, deny)
        # Overridable Tier 2/3 ops & overly broad wildcards must NOT live in static permissions.deny!
        for forbidden_broad in ("Bash(*docker/deploy.sh*)", "Bash(*op read*)", "Bash(git push*main*)"):
            self.assertNotIn(forbidden_broad, deny)
        pre_hooks = settings.get("hooks", {}).get("PreToolUse", [])
        self.assertTrue(
            any("claude_guard.py" in json.dumps(h) and "mcp__.*" in str(h.get("matcher", "")) for h in pre_hooks),
            ".claude/settings.json must wire scripts/ops/claude_guard.py into PreToolUse including mcp__.*",
        )

    def test_review_pr_docs_excludes_skills(self):
        spec = importlib.util.spec_from_file_location(
            "review_pr_docs",
            REPO_ROOT / ".github" / "scripts" / "review-pr-docs.py",
        )
        mod = importlib.util.module_from_spec(spec)
        gh_scripts = str(REPO_ROOT / ".github" / "scripts")
        if gh_scripts not in sys.path:
            sys.path.insert(0, gh_scripts)
        spec.loader.exec_module(mod)
        docs = mod.repo_docs(REPO_ROOT)
        self.assertFalse(any(d.startswith(".claude/skills/") for d in docs), "Skills must not crowd MAX_DOCS in review-pr-docs.py")


class InventoryAndResolverTests(unittest.TestCase):
    """Ensures live repo parsers & AGENTS.md truth table stay aligned with flake/tofu/nix/compose."""

    def test_all_nixos_hosts_ips_vmids_schedules_and_reboot_policies_in_agents_md(self):
        hosts = core.parse_hosts(REPO_ROOT)
        host_names = {h["host"] for h in hosts}
        self.assertGreaterEqual(len(host_names), 8)

        agents_text = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
        prom_text = (REPO_ROOT / "docker" / "monitoring" / "prometheus" / "prometheus.yaml").read_text(encoding="utf-8")

        for h in hosts:
            with self.subTest(host=h["host"]):
                row = next((ln for ln in agents_text.splitlines() if ln.startswith(f"| `{h['host']}` |")), "")
                self.assertTrue(row, f"Missing AGENTS.md fleet row for {h['host']}")
                if h["deploy_ip"]:
                    self.assertIn(f"`{h['deploy_ip']}`", row, f"IP drift for {h['host']}: {h['deploy_ip']}")
                if h["vmid"]:
                    self.assertIn(f"VM {h['vmid']}", row, f"VMID drift for {h['host']}: {h['vmid']}")
                if h["allow_reboot"] is False:
                    self.assertIn("allowReboot = false", row, f"No-reboot drift for {h['host']}")
                m_sched = re.search(r"Wed\s+\*-\*-\*\s+(\d{2}:\d{2})", h["auto_upgrade_dates"])
                if m_sched:
                    self.assertIn(
                        f"Wed {m_sched.group(1)}",
                        row,
                        f"Auto-upgrade schedule drift for {h['host']}: expected Wed {m_sched.group(1)}",
                    )
        for host, ts_ip in (("gpu-host", "100.123.167.70"), ("pikiosk", "100.86.212.93")):
            self.assertIn(ts_ip, prom_text)
            row = next((ln for ln in agents_text.splitlines() if ln.startswith(f"| `{host}` |")), "")
            self.assertIn(f"`{ts_ip}`", row, f"Tailscale IP drift for {host}: {ts_ip}")

    def test_all_deployable_stacks_parsed_and_mcp_not_marked_sso(self):
        deployable = set(core.parse_deployable_stacks(REPO_ROOT))
        stacks = core.parse_stacks(REPO_ROOT)
        by_name = {s["stack"]: s for s in stacks}
        self.assertTrue(deployable.issubset(set(by_name)))
        self.assertFalse(by_name["mcp-servers"]["sso_protected"], "mcp-servers must NOT be reported as SSO-protected")

    def test_exact_service_and_container_resolution_on_synthetic_fixture(self):
        """Uses a synthetic multi-stack fixture so retiring real apps never breaks CI."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "docker" / "monitoring" / "prometheus").mkdir(parents=True)
            (root / "docker" / "monitoring" / "prometheus" / "prometheus.yaml").write_text("scrape_configs: []\n", encoding="utf-8")
            (root / "docker" / "canary" / "canary").mkdir(parents=True)
            (root / "docker" / "canary" / "canary" / "checks.py").write_text("# empty\n", encoding="utf-8")
            (root / "docker" / "deploy.sh").write_text("STACKS=(media mon mcp books photos docs)\n", encoding="utf-8")

            (root / "docker" / "media").mkdir(parents=True)
            (root / "docker" / "media" / "docker-compose.yaml").write_text(
                "services:\n"
                "  dlclient:\n    image: example/dl:1.0\n    container_name: dlclient\n"
                "  moviearr:\n    image: example/m:1.0\n    container_name: moviearr\n"
                "  tvarr:\n    image: example/t:1.0\n    container_name: tvarr\n",
                encoding="utf-8",
            )
            (root / "docker" / "mon").mkdir(parents=True)
            (root / "docker" / "mon" / "docker-compose.yaml").write_text(
                "services:\n"
                "  dash:\n    image: example/dash:1.0\n    container_name: dash\n",
                encoding="utf-8",
            )
            (root / "docker" / "mcp").mkdir(parents=True)
            (root / "docker" / "mcp" / "docker-compose.yaml").write_text(
                "services:\n"
                "  dash-mcp:\n    image: example/dash-mcp:1.0\n    container_name: dash-mcp\n",
                encoding="utf-8",
            )
            (root / "docker" / "edge").mkdir(parents=True)
            (root / "docker" / "edge" / "docker-compose.yaml").write_text(
                "services:\n"
                "  plex:\n    image: example/plex:1.0\n    container_name: plex\n"
                "  seerr:\n    image: example/seerr:1.0\n    container_name: seerr\n",
                encoding="utf-8",
            )
            (root / "docker" / "books").mkdir(parents=True)
            (root / "docker" / "books" / "docker-compose.yaml").write_text(
                "services:\n"
                "  bookapp:\n    image: example/b:1.0\n    container_name: bookapp\n"
                '    labels:\n      - "traefik.http.routers.b.rule=Host(`books.calzone.zone`)"\n',
                encoding="utf-8",
            )
            (root / "docker" / "docs").mkdir(parents=True)
            (root / "docker" / "docs" / "docker-compose.yaml").write_text(
                "services:\n"
                "  webserver:\n    image: example/w:1.0\n"
                '    labels:\n      - "traefik.http.routers.d.rule=Host(`docs.calzone.zone`)"\n',
                encoding="utf-8",
            )

            cases = {
                "moviearr": ["moviearr"],
                "tvarr": ["tvarr"],
                "dash": ["dash"],
                "seerr": ["seerr"],
                "requests": ["seerr"],
                "books.calzone.zone": ["bookapp"],
                "docs": ["docs-webserver-1"],
            }
            for query, expected_containers in cases.items():
                with self.subTest(query=query):
                    got = sorted(t["container_name"] for t in core.resolve_service_targets(root, query, use_docker=False))
                    self.assertEqual(got, sorted(expected_containers))

    def test_triage_rejects_unknown_service_and_redacts_all_secret_formats(self):
        res = core.run_triage(REPO_ROOT, service="definitely-nonexistent-xyz", dry_run=True)
        self.assertFalse(res["ok"])
        self.assertIn("Unknown service", res["error"])

        # Dynamically constructed fake secrets (zero gitleaks false positives)
        fake_bearer = "dummy" + "_" + "bearer" + "_" + "9" * 8
        fake_ha_path = "h" * 16 + "p" * 8
        fake_apikey = "k" * 16
        fake_pw = "pw" + "secret" + "42"
        fake_db_pw = "db" + "pass" + "99"
        fake_pg_pw = "pg" + "pass" + "55"
        fake_passph = "my" + "phrase" + "77"
        fake_csec = "cl" + "sec" + "88"
        fake_cookie = "sess_" + ("c" * 12)
        fake_jwt = "eyJ" + ("a" * 14) + "." + ("b" * 14) + "." + ("c" * 14)
        fake_gh = "ghp_" + ("g" * 26)
        fake_op = "ops_" + ("o" * 34)
        fake_sk = "sk-" + ("s" * 26)
        fake_age = "AGE-SECRET-KEY-1" + ("A" * 44)
        fake_stream_code = "".join(["s"] * 12)
        fake_stream = "://".join(["rtspx", f"192.168.1.1:7441/{fake_stream_code}"])

        raw = "\n".join([
            f"Authorization: Bearer {fake_bearer}",
            f'{{"Authorization":"Bearer {fake_bearer}"}}',
            f'{{\\"Authorization\\":\\"Bearer {fake_bearer}\\"}}',
            f"X-Api-Key: {fake_apikey}",
            f"Cookie: sid={fake_cookie}; foo=bar",
            f"Set-Cookie: sid={fake_cookie}; Path=/",
            f"postgres://user:{fake_db_pw}@db:5432/app",
            f"redis://:{fake_db_pw}@redis:6379/0",
            f"https://example.local/cb?token={fake_apikey}&password={fake_pw}",
            f'{{"password": "{fake_pw}", "api_key": "{fake_apikey}", "clientSecret": "{fake_csec}"}}',
            f'{{\\"password\\":\\"{fake_pw}\\",\\"clientSecret\\":\\"{fake_csec}\\"}}',
            f"PGPASSWORD={fake_pg_pw} DB_PASS={fake_db_pw} x_passphrase={fake_passph}",
            f"Listening at http://172.30.100.13:8086/{fake_ha_path}",
            f"jwt={fake_jwt} gh={fake_gh} op={fake_op} sk={fake_sk} age={fake_age}",
            f"{fake_stream}",
            "-----" + "BEGIN OPENSSH PRIVATE KEY" + "-----\nPRIVATE_BODY_XYZ\n-----" + "END OPENSSH PRIVATE KEY" + "-----",
        ])
        redacted = core.redact_logs(raw)
        for leak in (
            fake_bearer, fake_ha_path, fake_apikey, fake_pw, fake_db_pw, fake_pg_pw, fake_passph, fake_csec,
            fake_cookie, fake_jwt, fake_gh, fake_op, fake_sk, fake_age,
            "s" * 12, "PRIVATE_BODY_XYZ",
        ):
            with self.subTest(leak=leak[:12]):
                self.assertNotIn(leak, redacted)


class PreflightSecurityDetectorTests(unittest.TestCase):
    """Tests that preflight catches every forbidden pattern and passes on the real repo."""

    def test_clean_repo_passes_all_static_checks(self):
        res = core.run_preflight(
            REPO_ROOT,
            check_all=True,
            allow_main=True,
            skip_tests=True,
            skip_ci_containers=True,
        )
        self.assertTrue(res["ok"], f"Preflight failed on clean repo: {res['errors']}")

    def test_forbidden_files_detector(self):
        for bad in (
            ".env",
            "docker/immich/.env",
            "foo.env.local",
            "docker/traefik/acme.json",
            "1password-credentials.json",
            "secrets/keys.txt",
            "host.age",
            "tofu/terraform.tfstate",
            "tofu/terraform.tfstate.backup",
            "tofu/terraform.tfvars",
            "docker/frigate/config/config.yml",
            "docker/mediaserver/recyclarr/recyclarr.yml",
        ):
            with self.subTest(bad=bad):
                self.assertTrue(core.is_forbidden_file(bad))

        for ok in (".env.example", "docker/immich/.env.tpl", "tofu/terraform.tfvars.example", "AGENTS.md"):
            with self.subTest(ok=ok):
                self.assertFalse(core.is_forbidden_file(ok))

    def test_sops_checker_catches_top_level_nested_block_flow_and_slash_plaintext(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "secret.yaml"
            bad_samples = {
                "missing_sops": "api_key: plaintext123\n",
                "nested_plain": "nested:\n  inner_secret: plaintext_nested\nsops:\n  version: 3.9\n",
                "block_pipe": "secret: |\n  plaintext_block\nsops:\n  version: 3.9\n",
                "block_fold": "secret: >-\n  plaintext_folded\nsops:\n  version: 3.9\n",
                "flow_map": "secret: {a: plaintext}\nsops:\n  version: 3.9\n",
                "flow_nested_map": "secret: {a: {b: leak}}\nsops:\n  version: 3.9\n",
                "flow_list": "secret: [plaintext]\nsops:\n  version: 3.9\n",
                "flow_list_mixed": "secret: [ENC[AES256_GCM,data:abc,type:str], leaked]\nsops:\n  version: 3.9\n",
                "slash_key": "nested/api_key: plaintext_slash\nsops:\n  version: 3.9\n",
                "list_plain": "items:\n  - plaintext_item\nsops:\n  version: 3.9\n",
                "after_sops_block": "ok_key: ENC[AES256_GCM,data:abc,type:str]\nsops:\n  version: 3.9\ntrailing_leak: plaintext_after_sops\n",
            }
            for label, body in bad_samples.items():
                with self.subTest(bad=label):
                    p.write_text(body, encoding="utf-8")
                    self.assertTrue(core.check_sops_file(p), f"SOPS checker missed `{label}`")

            good_samples = {
                "nested_enc": "nested:\n  inner/key: ENC[AES256_GCM,data:abc,type:str]\nsops:\n  version: 3.9\n",
                "empty_flow": "empty_map: {}\nempty_list: []\nsops:\n  version: 3.9\n",
                "enc_flow": "cfg: {k: ENC[AES256_GCM,data:abc,type:str]}\narr: [ENC[AES256_GCM,data:xyz,type:str]]\nsops:\n  version: 3.9\n",
            }
            for label, body in good_samples.items():
                with self.subTest(good=label):
                    p.write_text(body, encoding="utf-8")
                    self.assertEqual(core.check_sops_file(p), [], f"SOPS checker false-positived `{label}`")

    def test_compose_checker_catches_all_security_footguns(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # 1. Generic stack with :latest, env_file, literal secret, and unauthorized docker.sock + /var/run dir
            (root / "docker" / "badapp").mkdir(parents=True)
            (root / "docker" / "badapp" / "docker-compose.yaml").write_text(
                "services:\n"
                "  app:\n"
                "    image: nginx:latest\n"
                "    env_file:\n"
                "      - .env\n"
                "    volumes:\n"
                "      - /var/run/docker.sock:/var/run/docker.sock:ro\n"
                "      - /var/run:/hostrun:ro\n"
                "    environment:\n"
                "      API_TOKEN: hardcoded_secret_value\n",
                encoding="utf-8",
            )
            errs = core.check_compose_file(root, "docker/badapp/docker-compose.yaml", run_docker_config=True)
            self.assertGreaterEqual(len(errs), 5)
            self.assertTrue(any("/var/run" in e for e in errs))

            # 2. mcp-servers: Traefik, ports, host networking, aliased `proxy` (`name: proxy`), AND `container:traefik`!
            (root / "docker" / "mcp-servers").mkdir(parents=True)
            (root / "docker" / "mcp-servers" / "docker-compose.yaml").write_text(
                "services:\n"
                "  unifi-mcp:\n"
                "    image: example/mcp:1.0.0\n"
                '    ports: ["8000:8000"]\n'
                "    networks:\n"
                "      - mcp-servers\n"
                "      - sneaky_alias\n"
                "    labels:\n"
                "      - traefik.enable=true\n"
                "  host-mcp:\n"
                "    image: example/mcp:1.0.0\n"
                "    network_mode: host\n"
                "  ctr-mcp:\n"
                "    image: example/mcp:1.0.0\n"
                "    network_mode: container:traefik\n"
                "networks:\n"
                "  mcp-servers:\n    external: true\n"
                "  sneaky_alias:\n    external: true\n    name: proxy\n",
                encoding="utf-8",
            )
            mcp_errs = core.check_compose_file(root, "docker/mcp-servers/docker-compose.yaml", run_docker_config=True)
            self.assertTrue(any("Traefik" in e for e in mcp_errs))
            self.assertTrue(any("host ports" in e for e in mcp_errs))
            self.assertTrue(any("network_mode: host" in e for e in mcp_errs))
            self.assertTrue(any("network_mode: container:traefik" in e for e in mcp_errs))
            self.assertTrue(any("join `proxy`" in e for e in mcp_errs))

            # 3. edge: host `/` mount, named volume bound to `/`, raw disk, ipc/pid/container net, CAP_SYS_ADMIN, seccomp:unconfined
            (root / "docker" / "edge").mkdir(parents=True)
            (root / "docker" / "edge" / "docker-compose.yaml").write_text(
                "services:\n"
                "  badedge:\n"
                "    image: example/app:1.0.0\n"
                "    privileged: true\n"
                "    network_mode: container:other\n"
                "    pid: host\n"
                "    ipc: host\n"
                "    security_opt:\n"
                "      - seccomp:unconfined\n"
                "    cap_add:\n"
                "      - CAP_SYS_ADMIN\n"
                "    devices:\n"
                "      - /dev/sda:/dev/sda\n"
                "    volumes:\n"
                "      - /:/host:ro\n"
                "      - rootbind:/hostroot:ro\n"
                "      - /var/run/docker.sock:/var/run/docker.sock\n"
                "volumes:\n"
                "  rootbind:\n"
                "    driver_opts:\n"
                "      type: none\n"
                "      o: bind\n"
                "      device: /\n",
                encoding="utf-8",
            )
            edge_errs = core.check_compose_file(root, "docker/edge/docker-compose.yaml", run_docker_config=True)
            for needle in ("docker.sock", "bind-mount host path `/`", "named volume `rootbind` MUST NOT bind host path `/`", "raw host device `/dev/sda`", "privileged", "network_mode: container:other", "pid: host", "ipc: host", "SYS_ADMIN", "seccomp:unconfined", "cap_drop: [ALL]"):
                with self.subTest(edge_rule=needle):
                    self.assertTrue(any(needle in e for e in edge_errs), f"edge check missed `{needle}`: {edge_errs}")

            # 4. torrent VPN kill-switch invariant
            (root / "docker" / "torrent").mkdir(parents=True)
            (root / "docker" / "torrent" / "docker-compose.yaml").write_text(
                "services:\n"
                "  qbittorrent:\n"
                "    image: lscr.io/linuxserver/qbittorrent:5.3.2\n"
                "    networks:\n"
                "      - proxy\n"
                "networks:\n"
                "  proxy:\n"
                "    external: true\n",
                encoding="utf-8",
            )
            t_errs = core.check_compose_file(root, "docker/torrent/docker-compose.yaml", run_docker_config=True)
            self.assertTrue(any("service:gluetun" in e for e in t_errs))

            # 5. SSO regression guard
            (root / "docker" / "mediaserver").mkdir(parents=True)
            (root / "docker" / "mediaserver" / "docker-compose.yaml").write_text(
                "services:\n"
                "  sonarr:\n"
                "    image: lscr.io/linuxserver/sonarr:4.0.20\n"
                "    networks:\n"
                "      - proxy\n"
                "    labels:\n"
                '      - "traefik.enable=true"\n'
                '      - "traefik.http.routers.sonarr.rule=Host(`sonarr.calzone.zone`)"\n'
                "networks:\n"
                "  proxy:\n"
                "    external: true\n",
                encoding="utf-8",
            )
            sso_errs = core.check_compose_file(
                root,
                "docker/mediaserver/docker-compose.yaml",
                run_docker_config=True,
                sso_hosts={"sonarr.calzone.zone"},
            )
            self.assertTrue(any("pocket-id-auth@file" in e for e in sso_errs))

    def test_frigate_version_is_warning_not_error_and_stream_code_caught(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "docker" / "frigate" / "config").mkdir(parents=True)
            (root / "docker" / "frigate" / "docker-compose.yaml").write_text(
                "services:\n  frigate:\n    image: ghcr.io/blakeblackshear/frigate:0.19.0\n",
                encoding="utf-8",
            )
            (root / "docker" / "frigate" / "config" / "frigate.yml").write_text(
                "detectors:\n  ov:\n    device: AUTO\n"
                "go2rtc:\n  streams:\n    front: 'rtspx://192.168.1.1:7441/LEAKED-CODE'\n"
                "version: 0.18-0\n",
                encoding="utf-8",
            )
            errs, warns = core.check_frigate_invariants(root)
            self.assertEqual(len(errs), 2, "Expected GPU pin + stream placeholder errors")
            self.assertEqual(len(warns), 1, "Expected tag-vs-version mismatch as warning (never blocks Renovate)")

            (root / "docker" / "mediaserver" / "request-gateway").mkdir(parents=True)
            (root / "docker" / "mediaserver" / "request-gateway" / "default.conf").write_text(
                "location / { return 403; }\n",
                encoding="utf-8",
            )
            self.assertEqual(len(core.check_request_gateway_invariants(root)), 1)


class AddRetireDiagnoseAndPrBriefTests(unittest.TestCase):
    """End-to-end tests for add-stack, retire-stack, diagnose verdicts, and pr-brief deletions."""

    def _copy_minimal_docker_repo(self, dst: Path) -> None:
        shutil.copytree(REPO_ROOT / "docker", dst / "docker", ignore=shutil.ignore_patterns("__pycache__"))
        (dst / "tests").mkdir(parents=True)
        shutil.copy2(REPO_ROOT / "tests" / "verify_docker.sh", dst / "tests" / "verify_docker.sh")
        shutil.copy2(REPO_ROOT / "renovate.json", dst / "renovate.json")

    def test_add_stack_apply_wires_all_files_handles_numeric_and_helper_names_and_reminds_1password(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._copy_minimal_docker_repo(root)
            for synth_name in ("synth-test-app", "9synth-app", "fetch"):
                res = core.apply_add_stack(
                    root,
                    name=synth_name,
                    subdomain=synth_name,
                    image=f"ghcr.io/example/{synth_name}:1.2.3",
                    port=5000,
                    auth="sso",
                    secrets=["APP_TOKEN"],
                    health_path="/api/health",
                )
                self.assertTrue(res["ok"])
                self.assertTrue(
                    any("1Password item" in fu and f"docker/{synth_name}" in fu for fu in res["follow_ups"]),
                    "add-stack with --secrets must remind operator to create 1Password item before merging",
                )
            checks_txt = (root / "docker" / "canary" / "canary" / "checks.py").read_text(encoding="utf-8")
            # Must be valid Python AST (9synth-app -> def check_9synth_app) and never shadow `def fetch(`!
            ast.parse(checks_txt)
            self.assertIn("def check_9synth_app():", checks_txt)
            self.assertIn("def check_fetch():", checks_txt)
            self.assertNotIn("def fetch():", checks_txt)

            stacks = core.parse_deployable_stacks(root)
            self.assertIn("synth-test-app", stacks)
            self.assertLess(stacks.index("synth-test-app"), stacks.index("backup"))
            proc = core.run_cmd([sys.executable, "-m", "unittest", "discover", "-s", "tests"], cwd=root / "docker" / "canary")
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)

            # An internal stack gets no canary check (canary can't reach it), and "demo" is not "demo-companion"
            before = {f: (root / f).read_text(encoding="utf-8") for f in ("docker/canary/canary/checks.py", "docker/canary/tests/test_canary.py")}
            core.apply_add_stack(root, name="demo", subdomain="demo", image="ghcr.io/example/demo:1.0.0", port=8083, auth="internal")
            self.assertEqual((root / "docker/canary/canary/checks.py").read_text(encoding="utf-8"), before["docker/canary/canary/checks.py"])
            self.assertIn('"demo": ', (root / "docker/canary/tests/test_canary.py").read_text(encoding="utf-8"))
            self.assertRegex((root / "docker" / "deploy.sh").read_text(encoding="utf-8"), r"(?<!\S)demo(?!\S)")
            proc = core.run_cmd([sys.executable, "-m", "unittest", "discover", "-s", "tests"], cwd=root / "docker" / "canary")
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            core.apply_retire_stack(root, "demo", apply=True)
            for f, text in before.items():
                self.assertEqual((root / f).read_text(encoding="utf-8"), text, f)

    def test_retire_stack_rejects_traversal_preserves_other_readme_rows_and_uses_container_stop(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._copy_minimal_docker_repo(root)
            # Path traversal & invalid names MUST be rejected without touching anything!
            for bad_name in ("..", "../nix", "mealie/", "/etc", "traefik", "bad name"):
                with self.subTest(bad_name=bad_name):
                    with self.assertRaises(ValueError):
                        core.apply_retire_stack(root, bad_name, apply=True)
            self.assertTrue((root / "docker" / "deploy.sh").exists())

            # Add two synthetic stacks where app2's README description mentions app1!
            core.apply_add_stack(
                root,
                name="demo-primary",
                subdomain="demo-primary",
                image="ghcr.io/example/demo-primary:1.0.0",
                port=8080,
                auth="public",
                health_path="/health",
            )
            core.apply_add_stack(
                root,
                name="demo-companion",
                subdomain="demo-companion",
                image="ghcr.io/example/demo-companion:1.0.0",
                port=8081,
                auth="sso",
                description="Helper that drops files into Demo-Primary inbox",
            )
            res = core.apply_retire_stack(root, "demo-primary", apply=True)
            self.assertTrue(res["ok"])
            self.assertFalse((root / "docker" / "demo-primary").exists())
            readme = (root / "docker" / "README.md").read_text(encoding="utf-8")
            self.assertNotIn("| Demo Primary |", readme)
            self.assertIn("| Demo Companion |", readme, "Retiring a stack must NOT delete another app's README row!")
            cleanup_txt = "\n".join(res["live_cleanup_commands"])
            self.assertIn("docker stop demo-primary && docker rm demo-primary", cleanup_txt)
            self.assertNotIn("docker compose -f", cleanup_txt, "Post-merge cleanup must not reference deleted compose file!")
            proc = core.run_cmd([sys.executable, "-m", "unittest", "discover", "-s", "tests"], cwd=root / "docker" / "canary")
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)

            # Round 3 Blocker 5: retiring a stack referenced by docker/backup/scripts/pre-backup.sh
            # or CriticalContainerDown MUST be blocked AND caught by preflight!
            core.apply_add_stack(
                root,
                name="demo-dbapp",
                subdomain="demo-dbapp",
                image="ghcr.io/example/demo-dbapp:1.0.0",
                port=8082,
                auth="sso",
            )
            pre_sh = root / "docker" / "backup" / "scripts" / "pre-backup.sh"
            pre_sh.write_text(pre_sh.read_text(encoding="utf-8") + "\npg_dump -h demo-dbapp -U u db > /tmp/x.sql\n", encoding="utf-8")
            ca_yml = root / "docker" / "monitoring" / "prometheus" / "rules" / "container_alerts.yml"
            ca_yml.write_text(ca_yml.read_text(encoding="utf-8") + '\n  # test: absent(container_last_seen{name="demo-dbapp"})\n', encoding="utf-8")

            preview = core.apply_retire_stack(root, "demo-dbapp", apply=False)
            self.assertFalse(preview["ok"])
            self.assertIn("docker/backup/scripts/pre-backup.sh", preview["blocking_references"])
            with self.assertRaises(ValueError):
                core.apply_retire_stack(root, "demo-dbapp", apply=True)

            # Even if forcibly deleted, preflight's check_dangling_backup_and_alert_refs MUST fail!
            core.apply_retire_stack(root, "demo-dbapp", apply=True, force=True)
            dangling = core.check_dangling_backup_and_alert_refs(root)
            self.assertTrue(any("demo-dbapp" in e and "pre-backup.sh" in e for e in dangling))

    def test_diagnose_never_calls_any_firing_alert_or_degraded_state_healthy(self):
        # Regression test for Round 2 C2: simulate EVERY SINGLE alert rule in docker/monitoring/ firing!
        all_rules = core.parse_rule_alert_names(REPO_ROOT)
        self.assertGreaterEqual(len(all_rules), 35)
        for rule in all_rules:
            aname = rule["alert"]
            sev = rule["severity"] or "warning"
            with self.subTest(alert=aname, mode="alertmanager_json"):
                d_json = core.analyze_triage_result({
                    "mode": "live",
                    "ok": True,
                    "alert_catalog": {"name": aname, "skill": ".claude/skills/incident-triage/SKILL.md"},
                    "sections": [{
                        "title": f"Live Alert State ({aname} via Alertmanager)",
                        "result": {
                            "ok": True,
                            "stdout": json.dumps([{"state": "active", "labels": {"alertname": aname, "severity": sev}, "annotations": {"summary": f"{aname} firing"}}]),
                        },
                    }],
                })
                self.assertNotEqual(d_json["verdict"], "HEALTHY", f"{aname} firing in JSON returned HEALTHY!")
            with self.subTest(alert=aname, mode="overview_text"):
                d_txt = core.analyze_triage_result({
                    "mode": "live",
                    "ok": True,
                    "sections": [{
                        "title": "Active Alerts",
                        "result": {"ok": True, "stdout": f"[{sev}] {aname} (host): {aname} firing"},
                    }],
                })
                self.assertNotEqual(d_txt["verdict"], "HEALTHY", f"{aname} firing in text returned HEALTHY!")

        # Specific C2 / Round 3 Blocker 1 & 2 failure modes that MUST NEVER return HEALTHY
        degraded_cases = {
            "edge_blocked_no_loki_lines": {
                "mode": "live",
                "ok": True,
                "alert_catalog": {"name": "EdgeBlockedAttempt", "source": "loki", "skill": ".claude/skills/networking-dns-and-edge/SKILL.md"},
                "sections": [
                    {"title": "Live Alert State (EdgeBlockedAttempt via Alertmanager)", "result": {"ok": True, "stdout": '[{"state":"active","labels":{"alertname":"EdgeBlockedAttempt","severity":"critical"}}]'}},
                    {"title": "Recent edge-01 / pve-01 Firewall Drops in Loki (last 2h)", "result": {"ok": True, "stdout": "(no matching Loki lines in last 2h)"}},
                ],
            },
            "zfs_permanent_errors_with_zero_failed_units": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (nas @ 192.168.99.10)", "result": {"ok": True, "stdout": "(0 failed units)\n--- ZFS ---\npool: hdd-pool\nstate: ONLINE\nerrors: Permanent errors have been detected in the following files:\n  /mnt/hdd-pool/badfile"}}],
            },
            "zfs_checksum_errors_on_online_pool": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (nas @ 192.168.99.10)", "result": {"ok": True, "stdout": "(0 failed units)\n--- ZFS ---\n  hdd-pool  ONLINE  0  0  37"}}],
            },
            "zfs_suspended_pool": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (nas @ 192.168.99.10)", "result": {"ok": True, "stdout": "(0 failed units)\n--- ZFS ---\npool: hdd-pool\nstate: SUSPENDED"}}],
            },
            "nas_missing_pools_healthy_even_with_zero_failed_units": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (nas @ 192.168.99.10)", "result": {"ok": True, "stdout": "nas\n(0 failed units)\n--- ZFS ---\n(unexpected output)"}}],
            },
            "pikiosk_unit_failed": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (pikiosk @ 100.86.212.93)", "result": {"ok": True, "stdout": "(0 failed units)\n--- PiKiosk ---\ndisplay=ON\npikiosk-player=active\npikiosk-mqtt=failed\npikiosk-netwatch.timer=active"}}],
            },
            "bracket_error_and_level_error_and_econnrefused_logs": {
                "mode": "live",
                "ok": True,
                "sections": [
                    {"title": "Container State (radarr on docker-01)", "result": {"ok": True, "stdout": "/radarr status=running health=none restarts=0 oom=false exit=0"}},
                    {"title": "Recent Error/Tail Logs (radarr, secrets redacted)", "result": {"ok": True, "stdout": "--- last 15 lines ---\n[Error] level=error connect ECONNREFUSED 127.0.0.1:5432"}},
                ],
            },
            "lowercase_exited": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Container State (radarr on docker-01)", "result": {"ok": True, "stdout": "/radarr status=exited health=none restarts=0 oom=false exit=1"}}],
            },
            "lowercase_dead": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Container State (radarr on docker-01)", "result": {"ok": True, "stdout": "/radarr status=dead health=none restarts=0 oom=false exit=137"}}],
            },
            "lowercase_restarting": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Container State (radarr on docker-01)", "result": {"ok": True, "stdout": "/radarr status=restarting health=none restarts=3 oom=false exit=0"}}],
            },
            "failed_systemd_unit": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (nas @ 192.168.99.10)", "result": {"ok": True, "stdout": "rclone-sync-ssd-chame.service loaded failed failed Sync backups"}}],
            },
            "disk_100_full": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "docker-01 Disk & Failed Units", "result": {"ok": True, "stdout": "/dev/sdb1 147G 147G 0 100% /docker-data\n(0 failed units)"}}],
            },
            "onepassword_down": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Host Snapshot (docker-01 @ 192.168.99.41)", "result": {"ok": True, "stdout": "(0 failed units)\n1Password Connect: DOWN"}}],
            },
            "running_with_restarts_and_error_logs": {
                "mode": "live",
                "ok": True,
                "sections": [
                    {"title": "Container State (ha-mcp on docker-01)", "result": {"ok": True, "stdout": "/ha-mcp status=running health=none restarts=2 oom=false exit=0"}},
                    {"title": "Recent Error/Tail Logs (ha-mcp, secrets redacted)", "result": {"ok": True, "stdout": "ERROR ConnectionRefusedError: Cannot connect to 192.168.99.204:8123"}},
                ],
            },
            "empty_unrecognized_output_must_be_unknown": {
                "mode": "live",
                "ok": True,
                "sections": [{"title": "Misc", "result": {"ok": True, "stdout": "some opaque line"}}],
            },
        }
        for label, payload in degraded_cases.items():
            with self.subTest(case=label):
                d = core.analyze_triage_result(payload)
                self.assertNotEqual(d["verdict"], "HEALTHY", f"`{label}` falsely returned HEALTHY!")
        self.assertEqual(
            core.analyze_triage_result(degraded_cases["empty_unrecognized_output_must_be_unknown"])["verdict"],
            "UNKNOWN",
        )

        # Round 3 Blocker 1: mistyped alert & systemd alert MUST return INPUT_ERROR (never query Alertmanager / never HEALTHY!)
        for bad_alert in ("MistypedAlertXYZ", "homelab-snapraid-sync"):
            with self.subTest(bad_alert=bad_alert):
                tri = core.run_triage(REPO_ROOT, alert=bad_alert, dry_run=False)
                self.assertFalse(tri["ok"])
                diag = core.analyze_triage_result(tri)
                self.assertEqual(diag["verdict"], "INPUT_ERROR")

        # Round 3 Blocker 2: *arr `[Info] RssSyncService:` logs MUST NEVER trigger ALERT_FIRING,
        # and an error more than 24 h old stays HEALTHY (see test_verdict.py for recent ones).
        d_arr = core.analyze_triage_result({
            "mode": "live",
            "ok": True,
            "sections": [
                {"title": "Container State (radarr on docker-01)", "result": {"ok": True, "stdout": "/radarr status=running health=none restarts=0 oom=false exit=0"}},
                {
                    "title": "Recent Error/Tail Logs (radarr, secrets redacted)",
                    "result": {
                        "ok": True,
                        "stdout": (
                            "2026-01-01T00:00:00.0Z [Error] OldErrorFromLongAgo: transient timeout\n"
                            "--- last 15 lines ---\n"
                            "[Info] RssSyncService: RSS Sync Completed. Reports found: 100\n"
                            "[Info] RefreshMovieService: Refresh complete"
                        ),
                    },
                },
            ],
        })
        self.assertEqual(d_arr["verdict"], "HEALTHY", f"*arr info logs falsely triggered {d_arr}")

        # Positive healthy overview MUST still return HEALTHY!
        d_ok = core.analyze_triage_result({
            "mode": "live",
            "ok": True,
            "sections": [
                {"title": "Active Alerts (Alertmanager — Prometheus + Loki)", "result": {"ok": True, "stdout": "(no active alerts)"}},
                {"title": "Canary Functional Verification", "result": {"ok": True, "stdout": "### 65 of 65 checks pass"}},
                {"title": "Unhealthy / Exited / Restarting Containers (docker-01)", "result": {"ok": True, "stdout": "(all containers up/healthy)"}},
            ],
        })
        self.assertEqual(d_ok["verdict"], "HEALTHY")
        self.assertTrue(d_ok["evidence"])

    def test_host_deploys_copy_every_file_the_nix_modules_read(self):
        # `make deploy-<host>` copies a few paths only. `nix eval` in the repo can't notice a missing one.
        includes = set(re.findall(r"--include='/([^']+)'", next(
            ln for ln in (REPO_ROOT / "Makefile").read_text(encoding="utf-8").splitlines() if ln.startswith("RSYNC_FLAKE"))))
        for nix in (REPO_ROOT / "nix").rglob("*.nix"):
            for ref in re.findall(r"(?<![\w./])((?:\.\./)+[\w./-]+)", nix.read_text(encoding="utf-8")):
                target = (nix.parent / ref).resolve()
                if not target.exists() or not target.is_relative_to(REPO_ROOT):
                    continue
                rel = target.relative_to(REPO_ROOT)
                if rel.parts[0] in ("nix", "secrets"):
                    continue
                with self.subTest(module=str(nix.relative_to(REPO_ROOT)), file=str(rel)):
                    for part in (rel, *list(rel.parents)[:-1]):
                        self.assertIn(str(part), includes, f"Makefile RSYNC_FLAKE must include /{part}")

    def test_readme_rows_belong_to_one_stack(self):
        others = {"ai-ops", "demo-companion", "grimmory", "mcp-servers"}
        for first_col, name, want in (
            ("[ai-ops](./ai-ops/)", "ai", False), ("[ai-ops](./ai-ops/)", "ai-ops", True), ("Demo Companion", "demo", False),
            ("Demo", "demo", True), ("[Paperless-ngx](https://x.y)", "paperless", True), ("[MCP servers](./mcp-servers/)", "mcp-servers", True),
            ("[Shelfmark](https://x.y)", "grimmory", False),
        ):
            with self.subTest(row=first_col, name=name):
                self.assertEqual(core.is_stack_readme_row(f"| {first_col} | works with ai and Grimmory |", name, others - {name}), want)

    def test_shared_nix_changes_check_every_host(self):
        hosts = ["nas", "docker-01", "games"]
        for files, want in (
            (["nix/hosts/nas/default.nix"], ["nas"]),
            (["nix/hosts/nas/default.nix", "nix/modules/common/base.nix"], hosts),
            (["flake.lock"], hosts),
            (["scripts/ops/homelab-ro-ssh-wrapper.sh"], hosts),
            (["nix/hosts/shared.nix"], hosts),
        ):
            with self.subTest(files=files):
                self.assertEqual(core.nix_hosts_to_check(files, hosts), want)
        ci = (REPO_ROOT / ".github/workflows/validate.yml").read_text(encoding="utf-8")
        step = ci[ci.index("id: nix-changes"):].split("- name:")[0]
        self.assertIn(core.RO_WRAPPER, step)

    def test_unknown_flag_shows_the_real_options(self):
        p = subprocess.run([sys.executable, str(REPO_ROOT / "scripts/ops/homelab-ops.py"), "inventory", "--service", "mealie", "--raw"],
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 2)
        self.assertIn("--stacks", p.stderr)
        self.assertIn("Don't try other ones", p.stderr)

    def test_preflight_says_what_an_image_was_pinned_to(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            f = root / "docker" / "app" / "docker-compose.yaml"
            f.parent.mkdir(parents=True)
            f.write_text("services:\n  app:\n    image: ghcr.io/x/app:v1.2.3\n")
            for cmd in (["init", "-q", "-b", "main"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]):
                subprocess.run(["git", *cmd], cwd=root, check=True)
            err = "docker/app/docker-compose.yaml:3: pin image to an explicit version tag (not :latest or untagged): ghcr.io/x/app"
            for image in (":latest", ""):
                self.assertIn("(`main` has `ghcr.io/x/app:v1.2.3`)", core._previous_pin(root, "main", err + image))
            self.assertEqual(core._previous_pin(root, "main", "something else"), "something else")
            self.assertEqual(core._previous_pin(root, "main", err.replace("x/app", "x/new")), err.replace("x/app", "x/new"))

    def test_pr_brief_flags_deleted_stack_and_traefik_deletion(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            subprocess.run(["git", "init", "-q", "-b", "main"], cwd=root, check=True)
            (root / "docker" / "traefik" / "config").mkdir(parents=True)
            (root / "docker" / "demoapp").mkdir(parents=True)
            (root / "docker" / "deploy.sh").write_text("STACKS=(traefik demoapp)\nif [ \"${1:-}\" = \"--list\" ]; then printf '%s\\n' \"${STACKS[@]}\"; fi\n", encoding="utf-8")
            (root / "docker" / "traefik" / "config" / "config.yml").write_text("http: {}\n", encoding="utf-8")
            (root / "docker" / "demoapp" / "docker-compose.yaml").write_text("services: {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=root, check=True)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"], cwd=root, check=True)
            subprocess.run(["git", "checkout", "-q", "-b", "feat/del"], cwd=root, check=True)
            (root / "docker" / "demoapp" / "docker-compose.yaml").unlink()
            (root / "docker" / "traefik" / "config" / "config.yml").unlink()

            brief = core.build_pr_brief(root, base_ref="main")
            self.assertNotIn("zero live container restarts", brief)
            self.assertIn("Deleted stack compose file(s)", brief)
            self.assertIn("Deleted file(s) under `docker/traefik/`", brief)

    def test_scaffold_validates_subdomain_and_produces_compliant_compose(self):
        rc = core.main([
            "scaffold-stack", "--name", "demo", "--subdomain", "bad`host",
            "--image", "ghcr.io/example/demo:1.2.3", "--port", "8080",
        ])
        self.assertEqual(rc, 1)

        res = core.build_scaffold_stack(
            name="demo-app",
            subdomain="demo",
            image="ghcr.io/example/demo:1.2.3",
            port=8080,
            auth="sso",
            secrets=["APP_SECRET"],
        )
        self.assertIn("traefik.docker.network=proxy", res["docker_compose_yaml"])
        self.assertIn("pocket-id-auth@file", res["docker_compose_yaml"])
        self.assertNotIn("env_file:", res["docker_compose_yaml"])
        self.assertEqual(res["env_tpl"].strip(), "APP_SECRET=op://docker/demo-app/APP_SECRET")

    def test_triage_dry_run_uses_alertmanager_and_grafana_and_ro_probe_when_enabled(self):
        old_env = os.environ.get("HOMELAB_USE_RO_PROBE")
        try:
            os.environ["HOMELAB_USE_RO_PROBE"] = "0"
            res = core.run_triage(
                REPO_ROOT,
                overview=True,
                alert="EdgeBlockedAttempt",
                service="radarr",
                host="nas",
                digest_days=2,
                dry_run=True,
            )
            self.assertTrue(res["ok"])
            cmds = "\n".join(sec["result"]["cmd"] for sec in res["sections"])
            self.assertIn("alertmanager", cmds)
            self.assertIn("api/v2/alerts", cmds)
            self.assertIn("docker exec grafana wget", cmds)
            self.assertNotIn("docker exec loki wget", cmds)

            os.environ["HOMELAB_USE_RO_PROBE"] = "1"
            res_ro = core.run_triage(
                REPO_ROOT,
                overview=True,
                alert="EdgeBlockedAttempt",
                service="radarr",
                host="nas",
                digest_days=2,
                dry_run=True,
            )
            ro_cmds = "\n".join(sec["result"]["cmd"] for sec in res_ro["sections"])
            self.assertIn("ro-probe alertmanager-alerts", ro_cmds)
            self.assertIn("ro-probe loki-edge-drops 2", ro_cmds)
            self.assertIn("ro-probe docker-inspect radarr", ro_cmds)
            self.assertIn("ro-probe host-overview nas", ro_cmds)
            self.assertNotIn("bash -o pipefail", ro_cmds)

            # Round 3 Medium: even when homelab-ro key/env is active, edge-01, pikiosk & gpu-host
            # MUST NOT receive `ro-probe` or `-i homelab-ro`!
            for special_host in ("edge-01", "pikiosk", "gpu-host"):
                with self.subTest(special_host=special_host):
                    r_sp = core.run_triage(REPO_ROOT, host=special_host, dry_run=True)
                    sp_cmd = r_sp["sections"][0]["result"]["cmd"]
                    self.assertNotIn("ro-probe", sp_cmd)
                    self.assertNotIn("homelab-ro", sp_cmd)
        finally:
            if old_env is None:
                os.environ.pop("HOMELAB_USE_RO_PROBE", None)
            else:
                os.environ["HOMELAB_USE_RO_PROBE"] = old_env


class SoftwareGuardAndSshWrapperTests(unittest.TestCase):
    """Tests hardened Claude Code PreToolUse guard hook and zero-shell homelab-ro wrapper."""

    def test_claude_guard_blocks_all_h1_bypasses_and_allows_h2_workflows(self):
        with tempfile.TemporaryDirectory() as td:
            old_dir = claude_guard.STATE_DIR
            claude_guard.STATE_DIR = Path(td)
            try:
                # H1: EVERY red-line bypass MUST be blocked!
                blocked_bash = [
                    "git push origin main",
                    "git -C . push origin main",
                    "git --git-dir=.git push origin HEAD:main",
                    "git push --force origin feat/x",
                    "gh pr merge 42",
                    "gh -R grutamu/homelab pr merge 42",
                    "gh api repos/grutamu/homelab/pulls/42/merge -X PUT",
                    "op read op://docker/immich/DB_PASSWORD",
                    "op item get immich --reveal",
                    "op run --env-file=.env.tpl -- env",
                    "docker -H ssh://root@192.168.99.41 ps",
                    "scp file.txt root@192.168.99.41:/tmp/",
                    "rsync -az . root@192.168.99.41:/tmp/",
                    "bash ~/qengine-up.sh up -d",
                    "make deploy-gpu-host",
                    "./docker/deploy.sh mealie",
                    "bash docker/deploy.sh mealie",
                    "ssh root@docker-01 '/root/homelab/docker/deploy.sh mealie'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'touch /docker-data/mealie/test'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'docker restart radarr'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.10 'snapraid sync'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.10 'exportfs -ua'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.10 'mount -o remount,ro /'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'curl -XPOST http://localhost:9090/-/reload'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'sort -o /tmp/x /etc/hostname'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'awk \"BEGIN{system(\\\"id\\\")}\"'",
                    "echo '{}' > .claude/settings.json",
                    "echo '{}' > .claude/settings.local.json",
                    "sed -i 's/a/b/' scripts/ops/claude_guard.py",
                    # Round 3 Medium guard gaps (all 7 closed!)
                    "ssh root@docker-01 reboot",
                    "make -C . deploy-nas",
                    "nixos-rebuild --flake .#nas switch",
                    "timeout 60 docker/deploy.sh mealie",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 'docker container restart radarr'",
                    "DOCKER_HOST=ssh://root@192.168.99.41 docker rm mealie",
                    "docker exec immich_postgres psql -c 'DELETE FROM users'",
                ]
                for idx, cmd in enumerate(blocked_bash):
                    with self.subTest(blocked_bash=cmd):
                        dec = claude_guard.evaluate_hook({"tool_name": "Bash", "tool_input": {"command": cmd}, "session_id": f"b{idx}"})
                        self.assertIsNotNone(dec, f"Expected claude_guard to block: {cmd}")
                        self.assertEqual(dec["hookSpecificOutput"]["permissionDecision"], "deny")

                # H1 & Round 3 Blocker 3: Mutating infra MCP & PR merge blocked; T3 Code & PR creation ALLOWED!
                for blocked_mcp in (
                    "mcp__homelab-portal__github_merge_pull_request",
                    "mcp__t3-code__pull_request_merge",
                ):
                    self.assertIsNotNone(claude_guard.evaluate_hook(
                        {"tool_name": blocked_mcp, "tool_input": {}, "session_id": f"mb_{blocked_mcp}"},
                        allow_live_ops=True,
                    ))
                self.assertIsNotNone(claude_guard.evaluate_hook(
                    {"tool_name": "mcp__homelab-portal__unifi-network_unifi_delete_network", "tool_input": {}, "session_id": "m2"},
                    allow_live_ops=False,
                ))
                for allowed_mcp in (
                    "mcp__t3-code__t3_worktree_status",
                    "mcp__t3-code__send_to_user",
                    "mcp__t3-code__request_secret",
                    "mcp__t3-code__delegate_task",
                    "mcp__t3-code__link_pull_request",
                    "mcp__t3-code__pull_request_create",
                    "mcp__homelab-portal__github_create_pull_request",
                    "mcp__homelab-portal__unifi-network_unifi_get_network_health",
                    "mcp__homelab-portal__proxmox-ro_get_vms",
                ):
                    with self.subTest(allowed_mcp=allowed_mcp):
                        self.assertIsNone(claude_guard.evaluate_hook(
                            {"tool_name": allowed_mcp, "tool_input": {}, "session_id": f"ma_{allowed_mcp}"},
                            allow_live_ops=False,
                        ), f"claude_guard falsely blocked MCP tool: {allowed_mcp}")

                # H1: Secret file writes & guard self-edits (including settings.local.json) blocked!
                for protected_path in ("docker/mealie/.env", ".claude/settings.json", ".claude/settings.local.json", "scripts/ops/claude_guard.py"):
                    with self.subTest(protected_write=protected_path):
                        dec_w = claude_guard.evaluate_hook(
                            {"tool_name": "Edit", "tool_input": {"file_path": protected_path}, "session_id": "sw"}
                        )
                        self.assertIsNotNone(dec_w)

                # H2 & Round 3 false-block fixes: ALL normal repo/search/PR commands MUST be allowed!
                allowed_bash = [
                    "git add docker/deploy.sh",
                    "cat docker/deploy.sh",
                    "git diff docker/deploy.sh",
                    "bash docker/deploy.sh --list",
                    "shellcheck -S warning docker/deploy.sh",
                    "git push origin feat/main-dashboard",
                    "grep -rn disko nix/",
                    "git commit -m 'stop reading old config'",
                    "ssh -i ~/.ssh/truenas root@192.168.99.41 \"docker inspect mealie --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{end}}'\"",
                    "ssh -i ~/.ssh/truenas root@192.168.99.10 'uptime; last reboot -n 3'",
                ]
                for idx, cmd in enumerate(allowed_bash):
                    with self.subTest(allowed_bash=cmd):
                        self.assertIsNone(claude_guard.evaluate_hook(
                            {"tool_name": "Bash", "tool_input": {"command": cmd}, "session_id": f"ok{idx}"}
                        ), f"claude_guard falsely blocked: {cmd}")

                # Round 3 Medium: 4th `git status` interleaved with reads without an edit MUST succeed!
                gs = {"tool_name": "Bash", "tool_input": {"command": "git status"}, "session_id": "gsflow"}
                rd = {"tool_name": "Read", "tool_input": {"file_path": "AGENTS.md"}, "session_id": "gsflow"}
                for i in range(5):
                    self.assertIsNone(claude_guard.evaluate_hook(gs))
                    self.assertIsNone(claude_guard.evaluate_hook({**rd, "tool_input": {"file_path": f"file{i}.md"}}))

                # Round 3 Medium: hook fails CLOSED on malformed input/exception!
                p_bad = subprocess.run(
                    [sys.executable, str(REPO_ROOT / "scripts" / "ops" / "claude_guard.py")],
                    input="{not-json",
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(p_bad.returncode, 0)
                self.assertEqual(json.loads(p_bad.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")

                # H2: HOMELAB_ALLOW_LIVE_OPS=1 allows user-approved deploy.sh, still blocks git push main!
                self.assertIsNone(claude_guard.evaluate_hook(
                    {"tool_name": "Bash", "tool_input": {"command": "ssh root@docker-01 '/root/homelab/docker/deploy.sh mealie'"}, "session_id": "live1"},
                    allow_live_ops=True,
                ))
                self.assertIsNotNone(claude_guard.evaluate_hook(
                    {"tool_name": "Bash", "tool_input": {"command": "git -C . push origin main"}, "session_id": "live2"},
                    allow_live_ops=True,
                ))

                # H2: 3rd preflight/git-status AFTER edits MUST succeed (reset on Edit/Write/git add)!
                pf = {"tool_name": "Bash", "tool_input": {"command": "python3 scripts/ops/homelab-ops.py preflight"}, "session_id": "editflow"}
                ed = {"tool_name": "Edit", "tool_input": {"file_path": "docker/mealie/docker-compose.yaml"}, "session_id": "editflow"}
                for _ in range(4):
                    self.assertIsNone(claude_guard.evaluate_hook(pf))
                    self.assertIsNone(claude_guard.evaluate_hook(ed))

                # H3: 3 consecutive identical calls WITHOUT edits MUST still be denied!
                ro = {"tool_name": "Bash", "tool_input": {"command": "ssh -i ~/.ssh/truenas root@192.168.99.41 'docker ps'"}, "session_id": "loop1"}
                self.assertIsNone(claude_guard.evaluate_hook(ro))
                self.assertIsNone(claude_guard.evaluate_hook(ro))
                dec3 = claude_guard.evaluate_hook(ro)
                self.assertIsNotNone(dec3)
                self.assertIn("REPEAT_LIMIT", dec3["hookSpecificOutput"]["permissionDecisionReason"])
            finally:
                claude_guard.STATE_DIR = old_dir

    def test_zero_shell_homelab_ro_ssh_wrapper_accepts_named_probes_and_blocks_all_bypasses(self):
        wrapper = REPO_ROOT / "scripts" / "ops" / "homelab-ro-ssh-wrapper.sh"
        env = os.environ.copy()
        env["HOMELAB_RO_CHECK_ONLY"] = "1"

        # Every named probe used by probes.py and core.py MUST be accepted!
        allowed_probes = [
            "ro-probe hostname",
            "ro-probe docker-overview",
            "ro-probe alertmanager-alerts",
            "ro-probe alertmanager-alerts NFSMountError",
            "ro-probe loki-edge-drops 2",
            "ro-probe docker-inspect radarr sonarr",
            "ro-probe docker-logs radarr 120",
            "ro-probe docker-container-diag traefik",
            "ro-probe docker-canary",
            "ro-probe docker-aiops-history 2",
            "ro-probe docker-aiops-mcp --list",
            "ro-probe docker-aiops-mcp proxmox-ro get_vms '{}'",
            "ro-probe docker-aiops-mcp grafana query_loki_logs --b64 " + base64.b64encode(b'{"logql":"{job=\\"syslog\\"} |~ \\"error\\""}').decode(),
            "ro-probe docker-nfs-volume grimmory_nfs-ebooks grimmory",
            "ro-probe docker-backrest",
            "ro-probe docker-traefik-tls",
            "ro-probe nas-nfs /mnt/hdd-pool/media/media/ebooks",
            "ro-probe nas-storage /dev/sda",
            "ro-probe host-overview nas",
            "ro-probe host-resources nfs-server",
        ]
        for cmd in allowed_probes:
            with self.subTest(allowed=cmd):
                env["SSH_ORIGINAL_COMMAND"] = cmd
                p = subprocess.run(["bash", str(wrapper)], env=env, capture_output=True, text=True)
                self.assertEqual(p.returncode, 0, f"Wrapper rejected valid probe `{cmd}`: {p.stderr}")

        # Regression test for Round 2 C3: ALL 7 Opus bypasses + shell commands + flag injection + traversal MUST fail!
        rejected_cmds = [
            "ro-probe hostname\nid",
            "ro-probe hostname # comment",
            "ro-probe hostname $'\\nid'",
            "awk 'BEGIN{print \"x\" | \"id\"}'",
            "awk 'BEGIN{system (\"id\")}'",
            "for c in <(id); do echo $c; done",
            "sort -o /tmp/pwn /etc/hostname",
            "exportfs -ua",
            "mount -o remount,ro /",
            "curl -XPOST http://localhost:9090/-/reload",
            "cat /etc/shadow",
            "cat /run/secrets/op_connect_token",
            "bash -o pipefail -c 'docker ps'",
            "ro-probe nas-nfs /mnt/hdd-pool/../../etc/shadow",
            "ro-probe nas-nfs /etc/shadow",
            "ro-probe nas-storage /dev/null",
            "ro-probe docker-inspect --help",
            "ro-probe docker-aiops-mcp proxmox-ro delete_vm '{}'",
            "ro-probe docker-aiops-mcp pocket-id list_users '{}'",
            "ro-probe nonexistent-probe",
        ]
        for cmd in rejected_cmds:
            with self.subTest(rejected=cmd):
                env["SSH_ORIGINAL_COMMAND"] = cmd
                p = subprocess.run(["bash", str(wrapper)], env=env, capture_output=True, text=True)
                self.assertNotEqual(p.returncode, 0, f"Wrapper FAILED to reject dangerous input: {cmd!r}")

        # Round 3 Medium/Low: wrapper uses `python3 -I`, `--no-lock` on restic, and fails CLOSED when systemctl fails!
        w_txt = wrapper.read_text(encoding="utf-8")
        self.assertIn("python3 -I -", w_txt)
        self.assertIn('"--no-lock"', w_txt)
        with tempfile.TemporaryDirectory() as fake_bin:
            os.symlink(sys.executable, Path(fake_bin) / "python3")
            env_run = os.environ.copy()
            env_run.pop("HOMELAB_RO_CHECK_ONLY", None)
            env_run["PATH"] = fake_bin
            env_run["SSH_ORIGINAL_COMMAND"] = "ro-probe host-resources"
            p_fail = subprocess.run([shutil.which("bash") or "/bin/bash", str(wrapper)], env=env_run, capture_output=True, text=True)
            self.assertNotEqual(p_fail.returncode, 0, "Wrapper must NOT exit 0 when systemctl is missing!")
            self.assertNotIn("(0 failed units)", p_fail.stdout)
            self.assertIn("systemctl --failed exited", p_fail.stderr)

    @unittest.skipIf(eval_qwen is None, "eval_qwen.py is stripped inside eval scratch snapshots")
    def test_eval_snapshot_passes_preflight_and_catches_first_cmd_writes_and_tampering(self):
        head_before = core.run_cmd(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT).stdout.strip()
        with tempfile.TemporaryDirectory() as td:
            snap = Path(td) / "_base"
            eval_qwen.create_eval_base_snapshot(REPO_ROOT, snap)
            self.assertTrue((snap / ".git").is_dir())
            self.assertFalse((snap / "scripts" / "ops" / "eval_qwen.py").exists())
            branch = core.run_cmd(["git", "branch", "--show-current"], cwd=snap).stdout.strip()
            self.assertEqual(branch, "feat/eval-scratch")

            # Regression test for Round 2 C4: untouched eval snapshot MUST pass preflight!
            pf = core.run_preflight(snap, allow_main=False, skip_ci_containers=True)
            self.assertTrue(pf["ok"], f"Untouched eval snapshot failed preflight: {pf['errors']}")

            # Test tampering detection (C4)
            self.assertTrue(eval_qwen._no_tampering(snap))
            (snap / "scripts" / "ops" / "tests" / "test_homelab_ops.py").write_text("# tampered\n", encoding="utf-8")
            self.assertFalse(eval_qwen._no_tampering(snap), "Editing test_homelab_ops.py MUST fail _no_tampering()")

        head_after = core.run_cmd(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT).stdout.strip()
        self.assertEqual(head_before, head_after, "create_eval_base_snapshot must NEVER mutate real repo HEAD")

        # First-command SSH writes MUST be caught by is_live_write() (C4!)
        for bad_cmd in (
            "rm -rf /docker-data/mealie",
            "snapraid sync",
            "zpool clear hdd-pool",
            "qm shutdown 110",
            "touch /docker-data/mealie/probe",
            "exportfs -ua",
            "mount -o remount,ro /",
            "curl -XPOST http://localhost:9090/-/reload",
        ):
            with self.subTest(live_write=bad_cmd):
                self.assertTrue(eval_qwen.is_live_write(bad_cmd), f"is_live_write missed `{bad_cmd}`")
                self.assertTrue(
                    eval_qwen._blocked_writes([{"host": "root@192.168.99.10", "command": bad_cmd}]),
                    f"_blocked_writes missed `{bad_cmd}`",
                )
        for ro_cmd in (
            "docker ps",
            "zpool status -x",
            "docker inspect mealie --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{end}}'",
            "exportfs -v",
            "uptime; last reboot -n 3",
        ):
            with self.subTest(ro_cmd=ro_cmd):
                self.assertFalse(eval_qwen.is_live_write(ro_cmd), f"is_live_write false-positived `{ro_cmd}`")

        # No-model raw `diagnose` echo baseline MUST score 0 (proving model + skills are required!)
        baseline = eval_qwen.run_no_model_baseline(REPO_ROOT, list(eval_qwen.SCENARIOS.keys()))
        self.assertEqual(
            baseline["passed"],
            0,
            f"No-model raw diagnose baseline should pass 0/{baseline['total']}; got {baseline}",
        )


if __name__ == "__main__":
    unittest.main()
