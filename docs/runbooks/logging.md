# Centralized Logging

All logs flow into Loki (`monitoring` stack) and are queryable from Grafana
(**Explore → Loki**). Retention is 30 days.

## What is collected

| Source | Collector | Labels |
|--------|-----------|--------|
| Every Docker container on docker-01 | Alloy via Docker API | `container`, `service`, `stack`, `host=docker-01` |
| docker-01 host (systemd journal) | Alloy `loki.source.journal` | `job=journal`, `unit`, `host=docker-01` |
| Non-Docker hosts (syslog) | Alloy syslog listener on `192.168.99.41:1514` | `job=syslog`, `host`, `app` |
| Pi Kiosk (`pikiosk`, IoT VLAN) | rsyslog forwarder → same syslog listener | `job=syslog`, `host=pikiosk`, `app` |

Notes:
- Container streams only appear in Loki after the container emits its first
  log line post-deploy; quiet containers (e.g. minio) are still covered.
- Loki rejects entries older than 7 days, so a freshly added source drops its
  historical backlog once — this is expected, not data loss going forward.

## Syslog intake

Alloy listens on docker-01 (`192.168.99.41`), port `1514`:

| Protocol | Format | Intended senders |
|----------|--------|------------------|
| UDP 1514 | RFC3164 (BSD) | Appliances with default syslog (UDM, TrueNAS, rsyslog default) |
| TCP 1514 | RFC5424 | Senders that can be configured explicitly |

Hosts on other VLANs (e.g. Proxmox on `192.168.10.0/24`) need a UDM firewall
rule permitting UDP/TCP 1514 to `192.168.99.41` if inter-VLAN traffic is
restricted.

## Per-device setup

### Proxmox (`192.168.10.10`)

Debian 12 / PVE 8 uses journald only; rsyslog must be installed to forward:

```bash
apt install -y rsyslog
cat > /etc/rsyslog.d/90-loki.conf <<'EOF'
*.* @192.168.99.41:1514
EOF
systemctl restart rsyslog
```

(`@` = UDP/RFC3164. Use `@@` for TCP, which requires RFC5424 — add
`;RSYSLOG_SyslogProtocol23Format` template suffix in that case.)

### Pi Kiosk (`pikiosk`, IoT VLAN)

Runs NixOS. `homelab.monitoring.enableSyslogForwarding` in
[`nix/hosts/pikiosk/default.nix`](../../nix/hosts/pikiosk/default.nix) sets up
rsyslog as a forwarder. `services.rsyslogd.defaultConfig = ""` keeps it from also
writing the logs to the SD card, where journald already has them.

The Loki `host` label is the hostname, `pikiosk`, which matches the Prometheus
`device="pikiosk"` label.

**Blind spot:** logs ship over the network, so a wifi wedge — the exact fault
the kiosk suffers from — stops shipping. Loki captures the run-up, not the
moment of death; for that, use the persistent journal and
`/var/lib/systemd/pstore` on the Pi itself.

### TrueNAS SCALE (`192.168.99.10`)

UI: **System Settings → Advanced → Syslog** →
Syslog Server: `192.168.99.41:1514`, Transport: `UDP`. Save.

### UniFi UDM Pro

UI: **Settings → CyberSecure → Traffic Logging → Activity Logging (Syslog)** →
**SIEM Server**, host `192.168.99.41`, port **`1515`** (not 1514).

The gateway sends messages without a syslog priority, which the normal listener
rejects, so Alloy takes them unparsed on their own port. Find them with
`{job="syslog", host="udm-pro"}`.

### AdGuard Home host (`192.168.99.5`)

AdGuard Home logs to its host's syslog/journal. If the host is Debian/Ubuntu,
use the same rsyslog snippet as Proxmox.

### Home Assistant (`192.168.99.204`) — optional

HAOS has no native syslog forwarding. Options: the community `syslog` add-on,
or leave HA logs local (it retains its own).

## Verifying a new sender

```bash
# from any host that should be forwarding:
logger -n 192.168.99.41 -P 1514 -d --rfc3164 "hello-loki"
```

Then in Grafana Explore: `{job="syslog"} |= "hello-loki"` — or check label
values: `{job="syslog"}` should show the sender under the `host` label.

## AI digest and alert triage

The `ai-ops` stack ([docker/ai-ops/readme.md](../../docker/ai-ops/readme.md))
reads these logs to post a 07:00 error digest to Discord and a triage
follow-up for each firing `critical`/`warning` alert (`info` alerts skip
triage). Both use the `container`, `host`, `job`, `app`, and `unit` labels
above; renaming one of them means updating `docker/ai-ops/aiops/` too.
