---
name: monitoring-and-aiops
description: Edit and test Prometheus configs/rules (with mandatory promtool unit tests), Alertmanager routing, Grafana provisioned dashboards, Loki/Alloy logging, Blackbox probes, canary checks, and ai-ops digests/triage.
---

# Monitoring, Logging, Canary & `ai-ops`

Use this skill for adding or fixing Prometheus/Loki alert rules, Alertmanager routes, Grafana dashboards, Alloy/Loki pipelines, Blackbox targets, `docker/canary/` checks, or `docker/ai-ops/` tuning.

## 1. Pre-Flight Ground Truth

```bash
# Inspect all configured alerts and monitoring stack details
python3 scripts/ops/homelab-ops.py inventory --alerts
python3 scripts/ops/homelab-ops.py inventory --service monitoring

# Run all offline monitoring / canary / ai-ops test suites
cd docker/canary && python3 -m unittest discover -s tests -v
cd docker/ai-ops && python3 -m unittest discover -s tests -v
```

## 2. Hard Footguns & Invariants

1. **NEVER use `SIGHUP` to reload Prometheus, Alertmanager, or Blackbox.** `SIGHUP` before handler install kills the process and marks the container manually-stopped! Always reload via `POST /-/reload` (automated in `docker/deploy.sh`).
2. **Every Prometheus alert rule edit MUST have `promtool` unit tests (`docker/monitoring/prometheus/tests/*.yml`).**
   - Watch the **lazy-counter `increase()` trap**: a counter that resets to absent on restart (`backrest_tasks_run_total`) appears at `1` on first event → `increase() == 0` (blind to first failure, false-fires on stale checks!). Use gauges for last-run state and `count_over_time` presence guards.
   - Verify `rule_files` paths in test files actually match! (`validate.yml` fails if `no file match pattern` appears.)
3. **Never add alert rules to `gpu-host-llama` or `gpu-host-qengine`.** Both targets flap by design during model swaps and Windows dual-boot.
4. **Never label Prometheus scrape targets `device:` when scraping `node_*`, `zfs_*`, or `smartctl_*`.** Those metrics already carry `device` (interface/disk); a target `device` label renames them to `exported_device` and breaks dashboards! Use `host:` instead (only legacy `pikiosk` uses `device: pikiosk`).
5. **Backrest scrape target MUST be `backrest-metrics:9898`** (network alias), NOT `backrest:9898` (collides with `backrest.calzone.zone` CNAME).
6. **Loki rule directory MUST be `docker/monitoring/loki/rules/fake/`** (`fake` is Loki's tenant name when `auth_enabled: false`; rules elsewhere are silently ignored!).
7. **Loki label contract:** `ai-ops` depends on `container`, `host`, `job`, `app`, `unit`. Renaming any Alloy label requires updating `docker/ai-ops/aiops/`.
8. **Syslog intake ports on `docker-01` (`192.168.99.41`):**
   - `1514` (UDP RFC3164 / TCP RFC5424): NixOS hosts, `pve-firewall-loki.service`, `pikiosk`.
   - `1515`: UniFi UDM Pro SIEM syslog (sends priority-less messages rejected by `1514`).
9. **Canary error messages go to a PUBLIC repo's CI logs and Discord.** Never include secrets, IPs, URLs with tokens, or personal data in `canary/checks.py` return/error strings!
10. **Keep `scripts/ops/alert_catalog.py` in sync!** Whenever you add/remove/rename a Prometheus or Loki alert rule, update `scripts/ops/alert_catalog.py` (enforced by `scripts/ops/tests/test_homelab_ops.py`).

## 3. Procedure A — Adding or Editing a Prometheus Alert Rule

These are all the files. Read the rules file and its test file, then start editing. Don't read `core.py`, Alertmanager's config or the Python tests, and for a new alert don't search the dashboards: `preflight` names a missing catalog entry, probe or test, and an old number left behind. It can't read a threshold written as a sum or over several lines, so check those by hand.

| File | New alert | Changed threshold |
|---|---|---|
| `docker/monitoring/prometheus/rules/<group>.yml` | the rule | `expr`, comment and `description` |
| `docker/monitoring/prometheus/tests/<group>_test.yml` | one firing and one quiet test | the values around the new limit |
| `scripts/ops/alert_catalog.py` | an entry | `summary` |
| `docker/ai-ops/aiops/probes.py` | the name in one set (`HOST_RESOURCE_ALERTS`, `CONTAINER_ALERTS`, `NAS_STORAGE_ALERTS`, ...) | — |
| `.claude/skills/*/SKILL.md` | — | lines that give the old number |
| `docker/monitoring/grafana/dashboards/*.json` | — | only the panel that shows the same metric |

**Changing one:** `python3 scripts/ops/homelab-ops.py alert-map <Alert>` lists every file and line that names it. Edit those, then find the matching panel with `grep -n '"value": 0.85' docker/monitoring/grafana/dashboards/<dashboard>.json` (percentages are stored as fractions). Leave other alerts and panels that happen to use the same number alone.

**Adding one:** copy these and change the names.

1. Rule. Keep the unit in the description, and guard against dividing by zero:
   ```yaml
     - alert: ExampleHigh
       expr: (1 - example_free_bytes / (example_total_bytes > 0)) * 100 > 80
       for: 15m
       labels:
         severity: warning
       annotations:
         summary: "Example high ({{ $labels.instance }})"
         description: "Example usage is {{ $value | humanize }}%"
   ```
2. Tests. `exp_labels` needs every label of the series plus `severity`, but not `alertname`. `exp_annotations` must be the exact final text. `eval_time` must be later than `for`:
   ```yaml
     - interval: 1m
       name: ExampleHigh fires above 80% for 15m
       input_series:
         - series: 'example_total_bytes{instance="a:9100",job="node-exporter"}'
           values: '100x30'
         - series: 'example_free_bytes{instance="a:9100",job="node-exporter"}'
           values: '10x30'
       alert_rule_test:
         - eval_time: 10m
           alertname: ExampleHigh
           exp_alerts: []
         - eval_time: 20m
           alertname: ExampleHigh
           exp_alerts:
             - exp_labels: {severity: warning, instance: "a:9100", job: node-exporter}
               exp_annotations:
                 summary: "Example high (a:9100)"
                 description: "Example usage is 90%"
   ```
   Add a second one with a value just under the limit and `exp_alerts: []`.
3. Catalog entry:
   ```python
       "ExampleHigh": AlertEntry(
           name="ExampleHigh",
           source="prometheus",
           severity="warning",
           skill="performance-and-capacity",
           summary="Example usage >80% for >=15m.",
           diagnose=("`python3 scripts/ops/homelab-ops.py diagnose --host <host>`",),
           likely_causes=("...",),
           remediation=("...",),
           stop_trigger="Escalate before ...",
           keywords=("example", "high"),
       ),
   ```
4. Add the name to the right set in `probes.py`.
5. Run `python3 scripts/ops/homelab-ops.py preflight`. It runs the pinned `promtool` on rules and tests, so there is no need to call `promtool` yourself. When a test fails it prints `exp:` and `got:`; copy `got:` if it is what you meant.

## 4. Procedure B — Editing Alertmanager Routing (`docker/monitoring/alertmanager/config.yml`)

- Keep `null` silence routes FIRST (e.g., `pikiosk` `HighMemoryLoad|UnusualMemoryGrowth`).
- Severity routing: `critical` (10s wait / 1h repeat → `discord` + `ai-ops`), `warning` (2m / 4h → `discord` + `ai-ops`), `info` (5m / 12h → `discord-info`, skips `ai-ops`).
- Validate with `amtool` from the pinned Alertmanager image:
  ```bash
  VERSION=$(sed -n 's|^[[:space:]]*image:[[:space:]]*prom/alertmanager:||p' docker/monitoring/docker-compose.yaml)
  docker run --rm -v "$PWD/docker/monitoring/alertmanager:/etc/am:ro" -w /etc/am \
    --entrypoint amtool "prom/alertmanager:$VERSION" check-config config.yml
  ```

## 5. Procedure C — Adding a Canary Check & Blackbox Target

1. Add target URL to `docker/monitoring/prometheus/prometheus.yaml` (`blackbox_sso` if behind `pocket-id-auth@file`, `blackbox_http` otherwise).
2. Add `@check("service", "what", stack="...", container="...")` to `docker/canary/canary/checks.py`:
   - `LIGHT` (120s) for cheap reads; `DEEP` (1800s) for login/heavy tests.
   - If credentials are needed, add to `needs=("VAR",)`, `docker/canary/.env.tpl`, and `docker/canary/docker-compose.yaml` `environment:`.
3. Add a unit test in `docker/canary/tests/test_canary.py` if the check has non-trivial logic, and run:
   ```bash
   cd docker/canary && python3 -m unittest discover -s tests -v
   ```

## 6. Procedure D — Tuning `ai-ops` (`docker/ai-ops/`)

- **Live read-only troubleshooting (`knowledge.py`, `mcp_client.py`, `probes.py`):** On every firing alert, `ai-ops` loads the matching skill + `alert_catalog.py` (mounted read-only from `/root/homelab/`), runs alert-specific read-only probes via local MCP (`proxmox-ro`, `unifi`, `adguard`, `netbox` on `172.30.100.0/24` — zero WAN dependency, hard-coded read-only allowlist, NEVER `pocket-id`/`ha-mcp`) and optional forced-command read-only SSH (`/run/secrets/aiops/id_ed25519` — NEVER SSHes to `edge-01`), and renders what it checked in Discord's **Live checks** field!
- **Live checks in the daily digests (`digest_checks.py`):** the log digest looks at the machines behind its first 5 entries with the same probes and shows the result after 🔎; the network digest names each flagged device. To send a log source to a different probe, edit `probe_for()` there.
- **Ignore noisy known-benign log patterns:** Add regex to `docker/ai-ops/digest-ignore.txt` (prefer pairing with a Prometheus metric alert first).
- **Allowlist benign DNS/client noise:** Edit `docker/ai-ops/dns-allowlist.json`.
- **Give alert triage extra metrics or read-only probes for a new alert type:** Add metric group to `RELATED` in `docker/ai-ops/aiops/metrics.py` and/or read-only probe in `docker/ai-ops/aiops/probes.py`.
- **Test offline:** `cd docker/ai-ops && python3 -m unittest discover -s tests -v`
- **Dry-run live (read-only, touches neither Discord nor `/state`):**
  ```bash
  ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec ai-ops python -m aiops log-digest --dry-run'
  ssh -i ~/.ssh/truenas root@192.168.99.41 'docker exec ai-ops python -m aiops dns-digest --dry-run'
  python3 scripts/ops/homelab-ops.py mcp --list
  ```

## 7. Procedure E — Grafana Dashboards

- Provisioned JSON dashboards live in `docker/monitoring/grafana/dashboards/`.
- Start hub: `homelab-overview.json` (`https://grafana.calzone.zone/d/homelab-overview`), linking Compute, Storage, Network, Services, App Health, NAS, GPU Host, PiKiosk.
- Validate JSON syntax before committing: `python3 -m json.tool docker/monitoring/grafana/dashboards/<file>.json >/dev/null`.

## 8. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
```
Plus `promtool` / `amtool` checks above whenever Prometheus or Alertmanager files changed.

## 9. Stop & Escalate Triggers

STOP and ask the user if:
- Silencing or lowering severity of a `critical` alert (`Backup*`, `EdgeBlockedAttempt`, `ZfsPoolUnhealthy`, `SmartDriveUnhealthy`, `NFSMountError`, `TLSCertExpired`, `CriticalContainerDown`).
- Changing `ai-ops` prompt-injection defenses or removing evidence verification guardrails.
