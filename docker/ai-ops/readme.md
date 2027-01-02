# ai-ops

Puts the gpu-host model (`:8090`, OpenAI-compatible) to work on monitoring
data that docker-01 already collects. One container, three jobs:

| Job | When | Reads | Posts |
|-----|------|-------|-------|
| **Alert triage** | every firing `critical`/`warning` alert (Alertmanager webhook) | the alert, 2h trend, related metrics, Loki lines, matching homelab skill + `alert_catalog.py`, AND live read-only checks via local MCP (`proxmox-ro`, `unifi`, `adguard`, `netbox`) + optional forced-command read-only SSH (`homelab-ro`) | a follow-up Discord embed: verdict, likely cause, **Live checks** (real probe output lines, plus a GAP for each check that failed), verbatim evidence, and only remaining remedial next steps |
| **Log digest** | daily 07:00 | 24h of error-ish lines from every Loki stream, AND live read-only checks on the machines behind the top entries | ranked list of *new* and *spiked* error signatures, with what the live check showed (🔎) |
| **Network digest** | daily 07:10 | 24h AdGuard query log, UniFi client list, reverse DNS | new devices, query/NXDOMAIN/blocked spikes, new domains per client, each with the device it is (🔎) |

The PR doc-staleness check is separate: `.github/workflows/pr-doc-review.yml`
on the self-hosted runner.

## Design: Python decides what's unusual; the model only explains it

The model is a 35B MoE with ~3B active parameters: quick and good at grounded
summarising, weaker at finding a needle in 50k raw lines. So:

- **Log digest.** Loki gives exact per-stream counts. Up to 3000 lines per
  stream are sampled and collapsed into templates (timestamps, numbers,
  durations, IPs, UUIDs, hex, paths, disk names → placeholders; quoted
  messages kept). Signatures are keyed by `(host, template)`: a line shipped
  twice (container stdout + syslog) or the same message about three disks is
  one signature, counted once, with the streams and disks listed. Each is
  compared with its own 7-day history in `/state`, and the **new**, **≥3×
  spiked** and no-history candidates get an 8-day per-day count straight from
  Loki, so "has this been here all week at this rate?" is answered even when
  `/state` is empty or the host only recently started shipping logs. The top
  ~35 go to the model with that trend, when they were last seen, and two
  sample lines each.
- **Log digest guardrails.** A 🔴 entry needs a verbatim quote from its own
  signatures and a named consequence of waiting a day; an entry that is
  essentially signatures unchanged for ≥2 days is shown under 🟡 Watch with
  "unchanged for Nd". The digest reports what changed; long-standing problems
  stay visible in Watch, and Prometheus alerts stay the paging channel.
- **Log digest live checks (`digest_checks.py`).** The first 5 entries (red
  before yellow, `AI_OPS_DIGEST_MAX_CHECKS`) are looked at on the machine the
  lines came from, with the same read-only probes as alert triage. Python picks
  the probe from the stream's labels: container state and logs, pools and SMART,
  host resources and the unit's journal, Proxmox or UniFi. A second model call
  says whether it is still happening. A finding without a real quote from the
  output is not shown, a host `ai-ops` can't log in to is listed as "not
  checked", and something that also appeared on earlier days is never called
  over. The checks don't change what is red. If they fail, the digest is posted
  without them.
- **Network digest identities.** Before the model rates a flagged client, Python
  adds its UniFi name, switch port or access point, when it was online, or its
  Tailscale name from reverse DNS.
- **Network digest.** Every anomaly is a fixed statistical rule (see
  `aiops/dns_digest.py`). The model is told most items are benign CDN /
  telemetry / IoT noise and must cite the specific detail behind any
  "investigate" rating. It sees full hostnames, the AdGuard rule that blocked
  them and what else the client was doing. Averages cover only the days a
  client was seen. A client allowlist suggestion is dropped if it matches a
  client the digest didn't judge benign.
- **Alert triage.** Memory, CPU and disk alerts rarely have a log line that
  explains them, so `aiops/metrics.py` adds the metrics someone would look up
  next, chosen by the metric in the alert's expression (container memory: process
  memory, file cache, limit, OOM kills). To cover a new kind of alert, add a
  set to `RELATED` there. The trend is the alert's expression without its
  threshold and guard clauses, so it shows the quiet points too. For an alert
  raised by a Loki rule, triage also reads the exact lines the rule counted.
  Other log lines are only fetched if they contain an error-like word, except
  that a container with fewer than 20 of those also gets its last 30 lines.
- **Alert triage live read-only investigation (`knowledge.py`, `mcp_client.py`, `probes.py`).** Every firing alert looks up its matching entry in `scripts/ops/alert_catalog.py` and `.claude/skills/<skill>/SKILL.md` (bind-mounted read-only from `/root/homelab/`), then Python — never the LLM — runs alert-specific read-only probes over local MCP (`172.30.100.0/24`, zero WAN dependency, hard-coded read-only tool allowlist; excludes `pocket-id-mcp` and `ha-mcp`) and optional forced-command read-only SSH (`/run/secrets/aiops/id_ed25519` authorized via `homelab-ro-ssh-wrapper` on target NixOS hosts; never SSHes directly into `edge-01`). All probe outputs are secret-redacted, wrapped as `<untrusted_probe_output>`, and verified by `check_evidence()`.
- **Alert triage guardrails.** Every "evidence" quote the model returns is
  checked against the log, metric, and live probe lines it was given; quotes that aren't
  there are removed and counted in a "Guardrails" field, and if none survive,
  confidence is forced to low.
- **Thinking.** Alert triage lets the model think (`xhigh`), which takes about
  5-20 seconds. QEngine turns thinking off for any request that sets
  `response_format: json_object`, even if it also sets an effort, so triage
  relies on the prompt for JSON and retries in JSON mode if the reply can't be
  parsed. The digests still use JSON mode, so they run without thinking.

Logs, hostnames, DNS names and alert annotations are wrapped as untrusted data
in every prompt (prompt-injection framing as in the Renovate reviewer).

## Failure behaviour

| What's down | Effect |
|-------------|--------|
| gpu-host / model (or booted into Windows) | Alerts still reach Discord unchanged through `alertmanager-discord`; no triage follow-up. Digests retry every 30 min, 6 times, then post an unranked version. |
| ai-ops itself | Alertmanager retries its second webhook and logs the failure; the Discord alert is unaffected (each webhook in a receiver is delivered independently). |
| UniFi login | Network digest runs on DNS data alone. |
| Baseline missing (first ~2 days, or volume lost) | Digests label themselves "baseline warming up": the log digest ranks by content alone, and the network digest turns off its spike, new-DNS-client and new-domain checks. |

Rate limits: alert triage is deduplicated per alert fingerprint for 6h, capped
at 3 alerts per notification group and 20 per hour.

## Tuning

- `digest-ignore.txt`: regexes for log lines that should never appear in the
  digest. The digest suggests candidates; review before adding. Prefer
  pairing an ignore with a Prometheus alert on the underlying metric (as the
  SMART error-log lines are paired with `SmartErrorLogGrew`).
- `dns-allowlist.json`: client and domain regexes to exclude from the network
  digest.
- Environment (compose): `AI_OPS_LOG_DIGEST_AT` / `AI_OPS_DNS_DIGEST_AT`
  (`HH:MM` local, or `off`), `LLM_MODEL` to pin a model instead of taking the
  first one in `/v1/models`, `AI_OPS_ENRICH_EFFORT` (thinking for alert triage:
  `low`, `high`, `xhigh` (default) or `off`), `AI_OPS_ENRICH_MAX_PER_HOUR`,
  `AI_OPS_DIGEST_MAX_CHECKS` (live checks per log digest, default 5, `0` = off),
  `AI_OPS_DIGEST_SAMPLE_PER_STREAM`, `AI_OPS_DIGEST_TREND_CANDIDATES` (Loki
  trend lookups per run, default 50) and `AI_OPS_DIGEST_TREND_BUDGET_S`
  (time cap for them, default 180).

Both tuning files are baked into the image, so a change deploys like any other
stack change.

## Message history

Every message ai-ops posts is also kept in `/state/history/YYYY-MM.jsonl` for
12 months, with the evidence behind it: all findings including the ones judged
benign, the model's full reply, and for triage the alert, metrics and log lines
it read.

```bash
# The last 7 days as they read in Discord.
ssh root@docker-01 'docker exec ai-ops python -m aiops history'
# One JSON record per line, with the evidence.
ssh root@docker-01 'docker exec ai-ops python -m aiops history --days 2 --kind dns-digest --json'
```

Kinds: `log-digest`, `dns-digest`, `triage`. Dry runs aren't recorded. A
message Discord rejected is recorded with an `error`.

This covers only what ai-ops posts. Raw alerts come from `alertmanager-discord`
(query `ALERTS` in Prometheus for their history), and the NixOS hosts post
their own failure notices (look in Loki or the host's journal).

## Running by hand

```bash
# Print instead of posting; /state untouched.
ssh root@docker-01 'docker exec ai-ops python -m aiops log-digest --dry-run'
ssh root@docker-01 'docker exec ai-ops python -m aiops dns-digest --dry-run'

# Replay an Alertmanager payload (JSON file inside the container).
ssh root@docker-01 'docker exec ai-ops python -m aiops enrich /tmp/alert.json --dry-run'

# Call one allowlisted read-only MCP tool locally (zero Cloudflare/WAN needed).
ssh root@docker-01 'docker exec ai-ops python -m aiops mcp --list'
ssh root@docker-01 'docker exec ai-ops python -m aiops mcp proxmox-ro get_vms'
```

Offline tests (no Loki, no model): `cd docker/ai-ops && python3 -m unittest discover -s tests`.

## Secrets

`.env.tpl` reuses existing 1Password items: the monitoring Discord webhook,
and the AdGuard and UniFi credentials from the `mcp-servers` item. Both are
used read-only (AdGuard query log; UniFi client lists), but both accounts are
admin-level because neither product has scoped read-only tokens. A UniFi
**View Only** local admin would be a good swap.

The UniFi login skips TLS verification by default, as `unifi-mcp` does, because
the UDM serves a self-signed certificate. To verify it, set `UNIFI_CA_FILE`
(mount the UDM's certificate) or `UNIFI_VERIFY_SSL=true`.
