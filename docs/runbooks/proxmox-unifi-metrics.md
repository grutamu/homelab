# Proxmox and UniFi metrics

Two containers in the `monitoring` stack ask Proxmox and the UniFi gateway for
their numbers. Prometheus collects them for the **Homelab** Grafana dashboards.

| Container | Asks | Login | Prometheus job |
|---|---|---|---|
| `pve-exporter` | `192.168.10.10:8006` | API token of `prometheus@pve`, role PVEAuditor | `pve` |
| `unpoller` | `https://192.168.99.1` | API key made on the gateway | `unifi` |

They are separate from the logins the MCP servers use, so either can be replaced
without touching the other. The Proxmox token can only read. A UniFi key may
carry the rights of the admin who made it, so make it as a view-only admin if
the gateway allows that. `unpoller` itself only reads.

## Set up the logins

Do this **before** deploying. `deploy.sh` cannot start the monitoring stack
while a field named in `.env.tpl` is missing from 1Password.

1. **Proxmox.** This prints the token once:

   ```bash
   ssh root@pve-01 'pveum user add prometheus@pve --comment "Grafana metrics, read only" && pveum acl modify / --users prometheus@pve --roles PVEAuditor && pveum user token add prometheus@pve grafana-metrics --privsep 1 && pveum acl modify / --tokens "prometheus@pve!grafana-metrics" --roles PVEAuditor'
   ```

   With `--privsep 1` the token can do only what both it and the user are
   allowed, so both get the role. It stays read-only if the user ever gets more.

2. **UniFi.** Make an API key on the gateway itself (`https://192.168.99.1`), in
   the Network app's Integrations settings. A Site Manager key from
   `unifi.ui.com` is a different kind and is not for the gateway.

3. **1Password.** Add these fields to the `monitoring` item in the `docker` vault:

   | Field | Value |
   |---|---|
   | `PVE_USER` | `prometheus@pve` |
   | `PVE_TOKEN_NAME` | the token's name: `grafana-metrics` |
   | `PVE_TOKEN_VALUE` | the token from step 1 |
   | `UNIFI_API_KEY` | the key from step 2 |

   1Password refuses to change this item while its built-in `password` field is
   empty. Nothing uses that field, so it holds a placeholder.

## Check that it works

```bash
ssh root@docker-01 'docker exec prometheus wget -qO- "http://localhost:9090/api/v1/query?query=pve_up"'
ssh root@docker-01 'docker logs --tail 30 unpoller'
```

Two alerts cover this from then on. Both wait 10 minutes.

| Alert | When | Look at |
|---|---|---|
| `ProxmoxMetricsMissing` | `pve-exporter` is down, or Proxmox refuses it or does not answer | `docker logs pve-exporter` |
| `UnifiMetricsMissing` | `unpoller` is down, or the gateway refuses it or does not answer | `docker logs unpoller` |

`up{job="pve"}` is 0 when the Proxmox login fails. `up{job="unifi"}` stays 1
when the UniFi login fails, because `unpoller` still answers with numbers about
itself. The alert therefore looks for the UniFi numbers, not at `up`. The
dashboard tiles turn grey with "No data" in both cases.

`unpoller` asks the gateway on every scrape (`UP_PROMETHEUS_INTERVAL: "0"`). Do
not remove that: by default it repeats its last good answer for as long as the
gateway is unreachable, and every tile stays green.

## What is left out

Prometheus drops the series UniFi reports per phone, laptop and camera,
including which access point or switch port each one is on. They are personal,
there are many, and no dashboard uses them.

`unpoller` does not read UniFi's device tags. Reading them leaks memory on the
gateway ([unpoller#1119](https://github.com/unpoller/unpoller/issues/1119)).
