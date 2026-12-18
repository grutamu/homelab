#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for the NixOS Tailscale subnet router / exit node (tailscale-home).
#
#   MODE=staging     The staged VM (192.168.99.29) while Debian VM 103 still serves
#                    192.168.99.20 and the tailscale-home Tailnet identity.
#   MODE=production  After cutover (192.168.99.20 / 100.83.201.23): verifies
#                    subnet routing, exit node, Tailscale SSH, node_exporter,
#                    syslog forwarding, UPS monitoring, and alerts.
#
# Usage: make test-tailscale-home-staging | make test-tailscale-home

MODE="${MODE:-staging}"
case "$MODE" in
  staging) DEFAULT_IP=192.168.99.29 ;;
  production) DEFAULT_IP=192.168.99.20 ;;
  *) echo "MODE must be staging or production" >&2; exit 2 ;;
esac
TAILSCALE_HOME_IP="${TAILSCALE_HOME_IP:-$DEFAULT_IP}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
TAILSCALE_IP="${TAILSCALE_IP:-100.83.201.23}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
# Debian VM 103's ed25519 host key, carried over at install time.
EXPECTED_HOSTKEY_FP="${EXPECTED_HOSTKEY_FP:-SHA256:/0QjZmRE2l2qa9LtlPE3FOoeFb9rY5jPiOFEhktD/Hk}"

SSH_T=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${TAILSCALE_HOME_IP}")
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
  [[ $(hostname) == tailscale-home ]]
  [[ $(hostname -f) == tailscale-home.calzone.zone ]]
  ip -4 -o addr show | grep -q " ${EXPECT_IP}/24 "
  ip -4 route show default | grep -q "via 192.168.99.1 "
  getent hosts nas.calzone.zone >/dev/null || getent hosts cloudflare.com >/dev/null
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

t_forwarding_and_gro() {
  [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]
  [[ $(sysctl -n net.ipv4.conf.all.forwarding) == 1 ]]
  [[ $(sysctl -n net.ipv6.conf.all.forwarding) == 1 ]]
  local dev gro
  dev=$(ip -o route show default | awk 'NR==1 {print $5}')
  [[ -n $dev ]]
  systemctl is-active --quiet tailscale-gro-forwarding.service
  gro=$(ethtool -k "$dev")
  grep -Eq '^rx-udp-gro-forwarding: on' <<<"$gro"
  grep -Eq '^rx-gro-list: off' <<<"$gro"
}

t_firewall() {
  local rules
  rules=$(nft list table inet nixos-fw)
  grep -q 'udp dport 41641 accept' <<<"$rules"
  grep -q '"tailscale0"' <<<"$rules"
  grep -q '192.168.99.0/24 tcp dport 9100 accept' <<<"$rules"
  grep -q 'fib saddr . mark check exists accept' <<<"$rules"
}

t_tailscale() {
  systemctl is-active --quiet tailscaled.service
  if [[ $MODE == production ]]; then
    local st prefs
    st=$(tailscale status --json)
    [[ $(jq -r '.BackendState' <<<"$st") == Running ]]
    jq -e --arg ip "$TAILSCALE_IP" '.Self.TailscaleIPs | index($ip)' <<<"$st" >/dev/null
    jq -e '.Self.ExitNodeOption == true' <<<"$st" >/dev/null
    jq -e '.Self.PrimaryRoutes | index("192.168.10.0/24")' <<<"$st" >/dev/null
    jq -e '.Self.PrimaryRoutes | index("192.168.99.0/24")' <<<"$st" >/dev/null
    prefs=$(tailscale debug prefs)
    jq -e '.RunSSH == true' <<<"$prefs" >/dev/null
    jq -e '.AutoUpdate.Apply == false' <<<"$prefs" >/dev/null
    systemctl is-active --quiet tailscaled-set.service || [[ $(systemctl show -p Result --value tailscaled-set.service) == success ]]
  fi
}

t_monitoring() {
  systemctl is-active --quiet prometheus-node-exporter.service
  local metrics cfg
  metrics=$(curl -fsS --max-time 5 http://127.0.0.1:9100/metrics)
  grep -q '^node_uname_info{' <<<"$metrics"
  systemctl is-active --quiet syslog.service
  cfg=$(systemctl cat syslog.service | grep -oE '/nix/store/[^ ]+syslog\.conf' | head -1)
  [[ -n $cfg ]] && grep -q '192.168.99.41:1514' "$cfg"
  # Emit a synthetic syslog line so Alloy/Loki receives a verifiable entry.
  logger -t tailscale-home-verify "verify_tailscale_home mode=${MODE}"
}

t_ups_and_alerts() {
  systemctl is-active --quiet upsmon.service
  upsc rack-ups@192.168.99.204:3493 ups.status | grep -q 'OL'
  if [[ $MODE == staging ]]; then
    grep -q 'DRY-RUN' /etc/nut/upsmon.conf
  else
    ! grep -q 'DRY-RUN' /etc/nut/upsmon.conf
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
  "$MODE" "$TAILSCALE_HOME_IP" "$TAILSCALE_IP" "$EXPECTED_HOSTKEY_FP")

remote() {
  local fn="$1"
  {
    printf '%s\n%s\n%s\n' "$PRELUDE" "$LIB" "$fn"
  } | "${SSH_T[@]}" bash -s
}

echo "Verifying tailscale-home (MODE=$MODE, IP=$TAILSCALE_HOME_IP)"
echo "=== 1. OS, networking, host key ==="
run_test "Hostname, static IP $TAILSCALE_HOME_IP, default route, DNS" remote t_os_network
run_test "SSH ed25519 host key matches VM 103 ($EXPECTED_HOSTKEY_FP)" remote t_hostkey
run_test "Zero failed systemd units" remote t_failed_units
run_test "QEMU guest agent active" remote t_guest_agent

echo "=== 2. Routing, GRO, firewall, Tailscale ==="
run_test "IPv4/IPv6 forwarding and UDP GRO forwarding enabled" remote t_forwarding_and_gro
run_test "nftables allows UDP 41641, tailscale0, and VLAN 99 :9100" remote t_firewall
run_test "tailscaled healthy$([[ $MODE == production ]] && echo " ($TAILSCALE_IP, routes .10/.99, exit node, SSH)")" remote t_tailscale

echo "=== 3. Monitoring, syslog, UPS, alerts ==="
run_test "node_exporter (:9100) and rsyslog forwarding active" remote t_monitoring
run_test "upsmon talking to rack-ups and SOPS secrets present" remote t_ups_and_alerts
run_test "docker-01 can scrape http://${TAILSCALE_HOME_IP}:9100/metrics" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 http://${TAILSCALE_HOME_IP}:9100/metrics > /tmp/ts_metrics.\$\$ && grep -q '^node_systemd_unit_state{' /tmp/ts_metrics.\$\$ && rm -f /tmp/ts_metrics.\$\$"

if [[ $MODE == production ]]; then
  echo "=== 4. End-to-end workstation checks ==="
  run_test "Tailscale SSH reaches tailscale-home at $TAILSCALE_IP" \
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none "root@${TAILSCALE_IP}" '[ "$(hostname)" = tailscale-home ]'
  run_test "Subnet routing reaches VLAN 99 (nas 192.168.99.10)" \
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes -i "$SSH_KEY" root@192.168.99.10 '[ "$(hostname)" = nas ]'
  run_test "Subnet routing reaches VLAN 10 (pve-01 192.168.10.10)" \
    ping -c 1 -W 3000 192.168.10.10 >/dev/null
  run_test "Syslog from tailscale-home is ingested into Loki on docker-01" \
    "${SSH_DOCKER[@]}" 'LOKI_IP=$(docker inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}" loki | awk "{print \$1}"); curl -fsSG "http://${LOKI_IP}:3100/loki/api/v1/query_range" --data-urlencode "query={host=\"tailscale-home\"}" --data-urlencode "limit=1" | jq -e ".data.result | length > 0" >/dev/null'
fi

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
