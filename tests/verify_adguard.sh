#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for the NixOS AdGuard Home DNS VM (adguard).
#
#   MODE=staging     The staged VM (192.168.99.59) while Alpine LXC 100 still serves
#                    192.168.99.5 and the adguard Tailnet identity (100.95.31.52).
#   MODE=production  After cutover (192.168.99.5 / 100.95.31.52): verifies DNS,
#                    rewrites, web UI, Traefik proxy, Tailscale Split DNS & SSH,
#                    node_exporter, syslog forwarding, UPS monitoring, and alerts.
#
# Usage: make test-adguard-staging | make test-adguard

MODE="${MODE:-staging}"
case "$MODE" in
  staging) DEFAULT_IP=192.168.99.59 ;;
  production) DEFAULT_IP=192.168.99.5 ;;
  *) echo "MODE must be staging or production" >&2; exit 2 ;;
esac
ADGUARD_IP="${ADGUARD_IP:-$DEFAULT_IP}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
TAILSCALE_IP="${TAILSCALE_IP:-100.95.31.52}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
# Alpine LXC 100's ed25519 host key, carried over at install time.
EXPECTED_HOSTKEY_FP="${EXPECTED_HOSTKEY_FP:-SHA256:PhvZSDCV6mMsEvRqRccKOpS34RcJPj0y1VHJtLcNqR0}"

SSH_A=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${ADGUARD_IP}")
SSH_DOCKER=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${DOCKER_HOST_IP}")

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

run_test() {
  local name="$1"
  shift
  if "$@"; then
    pass "$name"
  else
    fail "$name"
  fi
}

read -r -d '' LIB <<'EOF' || true
set -euo pipefail

t_os_network() {
  [[ $(hostname) == adguard ]]
  [[ $(hostname -f) == adguard.calzone.zone ]]
  ip -4 -o addr show | grep -q " ${EXPECT_IP}/24 "
  ip -4 route show default | grep -q "via 192.168.99.1 "
  # Host OS must use Cloudflare resolvers (not itself or Google) so nixos-rebuild/Tailscale/alerts survive restarts.
  grep -Eq '^nameserver 1\.1\.1\.1$' /etc/resolv.conf
  grep -Eq '^nameserver 1\.0\.0\.1$' /etc/resolv.conf
  ! grep -Eq '^nameserver (127\.|192\.168\.99\.5|100\.100\.100\.100|8\.8\.)' /etc/resolv.conf
  getent hosts cloudflare.com >/dev/null
}

t_hostkey() {
  local fp
  fp=$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')
  [[ $fp == "$EXPECTED_HOSTKEY_FP" ]]
}

t_failed_units() {
  local failed
  failed=$(systemctl list-units --state=failed --no-legend --no-pager)
  if [[ -n $failed ]]; then
    echo "$failed" >&2
    return 1
  fi
}

t_firewall() {
  local rules
  rules=$(nft list table inet nixos-fw)
  grep -Eq 'tcp dport (\{[^}]*\b53\b[^}]*\}|53) accept' <<<"$rules"
  grep -Eq 'udp dport (\{[^}]*\b53\b[^}]*\}|53) accept' <<<"$rules"
  grep -Eq 'tcp dport (\{[^}]*\b80\b[^}]*\}|80) accept' <<<"$rules"
  grep -Eq 'udp dport (\{[^}]*\b41641\b[^}]*\}|41641) accept' <<<"$rules"
  grep -Eq 'iifname (\{[^}]*"tailscale0"[^}]*\}|"tailscale0") accept' <<<"$rules"
  grep -q '192.168.99.0/24 tcp dport 9100 accept' <<<"$rules"
}

t_adguard_service() {
  systemctl is-active --quiet adguardhome.service
  ss -H -tlnp | grep -q ':80 '
  ss -H -ulnp | grep -q ':53 '
  ss -H -tlnp | grep -q ':53 '
  # HTTP login page responds on port 80
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:80/)
  [[ $code == 200 || $code == 302 ]]
  # External DNS resolution works through AdGuard
  [[ -n $(dig +short +time=3 +tries=1 @127.0.0.1 cloudflare.com A) ]]
  # Declarative config check: 30d querylog retention and upstream DoH/DoT
  local cfg=/var/lib/private/AdGuardHome/AdGuardHome.yaml
  grep -q 'interval: 30d' "$cfg"
  grep -q 'https://dns.cloudflare.com/dns-query' "$cfg"
  if [[ $MODE == production ]]; then
    # Migrated users and rewrites must survive NixOS yaml-merge
    grep -q 'name: zbardwell' "$cfg"
    [[ $(dig +short +time=3 +tries=1 @127.0.0.1 nas.calzone.zone A | tail -n1) == "192.168.99.10" ]]
    [[ $(dig +short +time=3 +tries=1 @127.0.0.1 docker-01.calzone.zone A | tail -n1) == "192.168.99.41" ]]
    [[ $(dig +short +time=3 +tries=1 @127.0.0.1 grafana.calzone.zone A | tail -n1) == "192.168.99.41" ]]
    # Migrated querylog + stats present
    test -s /var/lib/private/AdGuardHome/data/querylog.json
    test -s /var/lib/private/AdGuardHome/data/stats.db
  fi
}

t_tailscale() {
  systemctl is-active --quiet tailscaled.service
  if [[ $MODE == production ]]; then
    local st prefs
    st=$(tailscale status --json)
    [[ $(jq -r '.BackendState' <<<"$st") == Running ]]
    jq -e --arg ip "$TAILSCALE_IP" '.Self.TailscaleIPs | index($ip)' <<<"$st" >/dev/null
    prefs=$(tailscale debug prefs)
    jq -e '.RunSSH == true' <<<"$prefs" >/dev/null
    jq -e '.CorpDNS == false' <<<"$prefs" >/dev/null
    jq -e '.AutoUpdate.Apply == false' <<<"$prefs" >/dev/null
    systemctl is-active --quiet tailscaled-set.service || [[ $(systemctl show -p Result --value tailscaled-set.service) == success ]]
  fi
}

t_monitoring() {
  systemctl is-active --quiet prometheus-node-exporter.service
  local metrics
  metrics=$(curl -fsS --max-time 5 http://127.0.0.1:9100/metrics)
  grep -q '^node_uname_info{' <<<"$metrics"
  systemctl is-active --quiet syslog.service
  logger -t adguard-verify "verify_adguard mode=${MODE}"
}

t_ups_and_alerts() {
  systemctl is-active --quiet upsmon.service
  upsc rack-ups@192.168.99.204:3493 ups.status | grep -q 'OL'
  local cfg=/etc/nut/upsmon.conf
  if [[ $MODE == staging ]]; then
    grep -q 'DRY-RUN' "$cfg"
  else
    ! grep -q 'DRY-RUN' "$cfg"
  fi
  test -s /run/secrets/discord_webhook_url
  test -s /run/secrets/nut_observer_password
  command -v homelab-notify >/dev/null
}

t_guest_agent() {
  systemctl is-active --quiet qemu-guest-agent.service
}
EOF

PRELUDE=$(printf 'MODE=%q\nEXPECT_IP=%q\nTAILSCALE_IP=%q\nEXPECTED_HOSTKEY_FP=%q\n' \
  "$MODE" "$ADGUARD_IP" "$TAILSCALE_IP" "$EXPECTED_HOSTKEY_FP")

remote() {
  local fn="$1"
  {
    printf '%s\n%s\n%s\n' "$PRELUDE" "$LIB" "$fn"
  } | "${SSH_A[@]}" bash -s
}

echo "Verifying adguard (MODE=$MODE, IP=$ADGUARD_IP)"
echo "=== 1. OS, networking, host key ==="
run_test "Hostname, static IP $ADGUARD_IP, default route, external host DNS" remote t_os_network
run_test "SSH ed25519 host key matches LXC 100 ($EXPECTED_HOSTKEY_FP)" remote t_hostkey
run_test "Zero failed systemd units" remote t_failed_units
run_test "QEMU guest agent active" remote t_guest_agent

echo "=== 2. Firewall, AdGuard Home, Tailscale ==="
run_test "nftables allows 53 TCP/UDP, 80 TCP, 41641 UDP, tailscale0, VLAN 99 :9100" remote t_firewall
run_test "AdGuard Home active, listening :53/:80, resolving DNS$([[ $MODE == production ]] && echo " + rewrites + state")" remote t_adguard_service
run_test "tailscaled healthy$([[ $MODE == production ]] && echo " ($TAILSCALE_IP, --ssh, --accept-dns=false)")" remote t_tailscale

echo "=== 3. Monitoring, syslog, UPS, alerts ==="
run_test "node_exporter (:9100) and rsyslog forwarding active" remote t_monitoring
run_test "upsmon talking to rack-ups and SOPS secrets present" remote t_ups_and_alerts
run_test "docker-01 can scrape http://${ADGUARD_IP}:9100/metrics" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 http://${ADGUARD_IP}:9100/metrics >/tmp/.ag-metrics && grep -q '^node_systemd_unit_state{' /tmp/.ag-metrics && rm -f /tmp/.ag-metrics"

if [[ $MODE == production ]]; then
  echo "=== 4. End-to-end production integrations ==="
  run_test "LAN DNS query from docker-01 to $ADGUARD_IP resolves nas.calzone.zone -> 192.168.99.10" \
    "${SSH_DOCKER[@]}" "getent ahostsv4 nas.calzone.zone | grep -q '^192\.168\.99\.10 '"
  run_test "Tailscale Split DNS query directly to $TAILSCALE_IP resolves nas.calzone.zone -> 192.168.99.10" \
    bash -c "[[ \$(dig +short +time=3 +tries=1 @${TAILSCALE_IP} nas.calzone.zone A | tail -n1) == 192.168.99.10 ]]"
  run_test "Tailscale SSH reaches adguard at $TAILSCALE_IP" \
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o StrictHostKeyChecking=accept-new "root@${TAILSCALE_IP}" '[ "$(hostname)" = adguard ]'
  run_test "Traefik proxy reaches https://adguard.calzone.zone" \
    bash -c "code=\$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 https://adguard.calzone.zone/); [[ \$code == 200 || \$code == 302 ]]"
  run_test "adguard-sync container healthy on docker-01" \
    "${SSH_DOCKER[@]}" "docker inspect --format '{{.State.Running}}' adguard-sync | grep -q '^true$'"
fi

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
