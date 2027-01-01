# Proxmox and UniFi metrics

Two containers in the `monitoring` stack ask Proxmox and the UniFi gateway for
their numbers. Prometheus collects them for the **Homelab** Grafana dashboards.

| Container | Asks | Login | Prometheus job |
|---|---|---|---|
| `pve-exporter` | `192.168.10.10:8006` | API token of `prometheus@pve`, role PVEAuditor | `pve` |
| `unpoller` | `https://192.168.99.1` | Local UniFi admin `unpoller`, view only | `unifi` |

Both logins can only read. They are separate from the ones the MCP servers use,
so either can be replaced without touching the other.

## Set up the logins

Do this **before** deploying. `deploy.sh` cannot start the monitoring stack
while a field named in `.env.tpl` is missing from 1Password.

1. **Proxmox.** This prints the token once:

   ```bash
   ssh root@pve-01 'pveum user add prometheus@pve --comment "Grafana metrics, read only" && pveum acl modify / --users prometheus@pve --roles PVEAuditor && pveum user token add prometheus@pve exporter --privsep 0'
   ```

2. **UniFi.** In the gateway's admin settings, add an admin limited to local
   access, with View Only for Network and nothing for the other apps.

3. **1Password.** Add these fields to the `monitoring` item in the `docker` vault:

   | Field | Value |
   |---|---|
   | `PVE_USER` | `prometheus@pve` |
   | `PVE_TOKEN_NAME` | `exporter` |
   | `PVE_TOKEN_VALUE` | the token from step 1 |
   | `UNIFI_USERNAME` | the admin from step 2 |
   | `UNIFI_PASSWORD` | its password |

## Check that it works

```bash
ssh root@docker-01 'docker exec prometheus wget -qO- "http://localhost:9090/api/v1/query?query=pve_up"'
ssh root@docker-01 'docker logs --tail 30 unpoller'
```

`up{job="pve"}` is 0 when the Proxmox login fails. `unpoller` stays up when its
login fails, so look at its log, or for a grey **UniFi offline** tile.

## What is left out

Prometheus drops the series UniFi reports per phone, laptop and camera. They
are personal, there are many, and no dashboard uses them.
