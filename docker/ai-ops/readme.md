# ai-ops

Puts the gpu-host model (`:8090`, OpenAI-compatible) to work on monitoring
data that docker-01 already collects. One container, three jobs:

| Job | When | Reads | Posts |
|-----|------|-------|-------|
| **Alert triage** | every firing alert (Alertmanager webhook) | the alert, its PromQL trend, Loki lines from the matching container/host | a follow-up Discord embed: verdict, likely cause, verified log evidence, next steps |
| **Log digest** | daily 07:00 | 24h of error-ish lines from every Loki stream | ranked list of *new* and *spiked* error signatures |
| **Network digest** | daily 07:10 | 24h AdGuard query log, UniFi client list | new devices, query/NXDOMAIN/blocked spikes, new domains per client |

The PR doc-staleness check is separate: `.github/workflows/pr-doc-review.yml`
on the self-hosted runner.

## Design: Python decides what's unusual; the model only explains it

The model is a 35B MoE with ~3B active parameters: quick and good at grounded
summarising, weaker at finding a needle in 50k raw lines. So:

- **Log digest.** Loki gives exact per-stream counts. Up to 3000 lines per
  stream are sampled and collapsed into templates (timestamps, numbers, IPs,
  UUIDs, hex, paths → placeholders; quoted messages kept). Each
  `(host, source, template)` signature is compared with its own 7-day history
  in `/state`. Only the top ~35 **new** or **≥3× spiked** signatures go to the
  model, with two sample lines each.
- **Network digest.** Every anomaly is a fixed statistical rule (see
  `aiops/dns_digest.py`). The model is told most items are benign CDN /
  telemetry / IoT noise and must cite the specific detail behind any
  "investigate" rating.
- **Alert triage.** Every "evidence" quote the model returns is checked
  against the log lines it was given; quotes that aren't there are removed and
  counted in a "Guardrails" field, and if none survive, confidence is forced
  to low.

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
  digest. The digest suggests candidates; review before adding.
- `dns-allowlist.json`: client and domain regexes to exclude from the network
  digest.
- Environment (compose): `AI_OPS_LOG_DIGEST_AT` / `AI_OPS_DNS_DIGEST_AT`
  (`HH:MM` local, or `off`), `LLM_MODEL` to pin a model instead of taking the
  first one in `/v1/models`, `AI_OPS_ENRICH_MAX_PER_HOUR`,
  `AI_OPS_DIGEST_SAMPLE_PER_STREAM`.

Both tuning files are baked into the image, so a change deploys like any other
stack change.

## Running by hand

```bash
# Print instead of posting; /state untouched.
ssh root@docker-01 'docker exec ai-ops python -m aiops log-digest --dry-run'
ssh root@docker-01 'docker exec ai-ops python -m aiops dns-digest --dry-run'

# Replay an Alertmanager payload (JSON file inside the container).
ssh root@docker-01 'docker exec ai-ops python -m aiops enrich /tmp/alert.json --dry-run'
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
