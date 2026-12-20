#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for the production NixOS CubeCoders AMP VM (games).
# Verifies OS/network, split disks, Docker, AMP (ampinstmgr + ADS01),
# nginx/ACME TLS (games.calzone.zone), Tailscale, node_exporter, syslog
# forwarding, UPS monitoring, and Discord alert secrets.
#
# Usage: make test-games

GAMES_IP="${GAMES_IP:-192.168.99.30}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
TAILSCALE_IP="${TAILSCALE_IP:-100.109.158.28}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
EXPECTED_HOSTKEY_FP="${EXPECTED_HOSTKEY_FP:-SHA256:/kGq4zQYRzCYM+l7lCSbMyegmv7JYiOVn2yYurUanjw}"
AMP_DOMAIN="${AMP_DOMAIN:-games.calzone.zone}"

SSH_G=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${GAMES_IP}")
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
  [[ $(hostname) == games ]]
  [[ $(hostname -f) == games.calzone.zone ]]
  ip -4 -o addr show | grep -q " ${EXPECT_IP}/24 "
  ip -4 route show default | grep -q "via 192.168.99.1 "
  findmnt -n /home/amp >/dev/null
  test -d /home/amp/.ampdata/instances/ADS01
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
  grep -Eq 'tcp dport (\{[^}]*\b80\b[^}]*\}|80) accept' <<<"$rules"
  grep -Eq 'tcp dport (\{[^}]*\b443\b[^}]*\}|443) accept' <<<"$rules"
  grep -Eq 'tcp dport (\{[^}]*\b2223\b[^}]*\}|2223) accept' <<<"$rules"
  grep -Eq 'tcp dport (\{[^}]*\b2224\b[^}]*\}|2224) accept' <<<"$rules"
  grep -Eq 'tcp dport (\{[^}]*\b25565\b[^}]*\}|25565) accept' <<<"$rules"
  grep -Eq 'udp dport (\{[^}]*\b25565\b[^}]*\}|25565) accept' <<<"$rules"
  grep -Eq 'udp dport (\{[^}]*\b41641\b[^}]*\}|41641) accept' <<<"$rules"
  grep -Eq 'iifname (\{[^}]*"tailscale0"[^}]*\}|"tailscale0") accept' <<<"$rules"
  grep -q '192.168.99.0/24 tcp dport 9100 accept' <<<"$rules"
}

t_docker() {
  systemctl is-active --quiet docker.service
  [[ $(docker info --format '{{.Driver}}') == overlay2 ]]
  [[ $(docker info --format '{{.LoggingDriver}}') == json-file ]]
  id -nG amp | tr ' ' '\n' | grep -qx docker
  docker image inspect cubecoders/ampbase:java >/dev/null
}

t_amp_service() {
  systemctl is-active --quiet ampinstmgr.service
  systemctl is-active --quiet amptasks.timer
  test -L /opt/cubecoders/amp
  test -x /opt/cubecoders/amp/ampinstmgr
  local status_out
  status_out=$(su - amp -c 'ampinstmgr status')
  grep -Eq 'ADS01.*8080.*✓' <<<"$status_out"
  grep -Eq 'Minecraft01.*8081.*✓' <<<"$status_out"
  docker inspect --format '{{.State.Running}}' AMP_Minecraft01 | grep -qx 'true'
  ss -H -tlnp | grep -q ':8080 '
  ss -H -tlnp | grep -q ':8081 '
  ss -H -tlnp | grep -q ':2223 '
  ss -H -tlnp | grep -q ':2224 '
  ss -H -tlnp | grep -q ':25565 '
  ss -H -ulnp | grep -q ':12820 '
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/)
  [[ $code == 200 || $code == 302 ]]
}

t_nginx_acme() {
  systemctl is-active --quiet nginx.service
  ss -H -tlnp | grep -q ':80 '
  ss -H -tlnp | grep -q ':443 '
  test -s "/var/lib/acme/${AMP_DOMAIN}/fullchain.pem"
  test -s "/var/lib/acme/${AMP_DOMAIN}/key.pem"
}

t_tailscale() {
  systemctl is-active --quiet tailscaled.service
  local st prefs
  st=$(tailscale status --json)
  [[ $(jq -r '.BackendState' <<<"$st") == Running ]]
  jq -e --arg ip "$TAILSCALE_IP" '.Self.TailscaleIPs | index($ip)' <<<"$st" >/dev/null
  prefs=$(tailscale debug prefs)
  jq -e '.RunSSH == true' <<<"$prefs" >/dev/null
  jq -e '.AutoUpdate.Apply == false' <<<"$prefs" >/dev/null
  systemctl is-active --quiet tailscaled-set.service || [[ $(systemctl show -p Result --value tailscaled-set.service) == success ]]
}

t_monitoring() {
  systemctl is-active --quiet prometheus-node-exporter.service
  local metrics
  metrics=$(curl -fsS --max-time 5 http://127.0.0.1:9100/metrics)
  grep -q '^node_uname_info{' <<<"$metrics"
  systemctl is-active --quiet syslog.service
  logger -t games-verify "verify_games"
}

t_ups_and_alerts() {
  systemctl is-active --quiet upsmon.service
  upsc rack-ups@192.168.99.204:3493 ups.status | grep -q 'OL'
  test -s /run/secrets/discord_webhook_url
  test -s /run/secrets/nut_observer_password
  test -s /run/secrets/cloudflare_dns_api_token
  test -s /run/secrets/rendered/acme-cloudflare.env
  command -v homelab-notify >/dev/null
}

t_guest_agent() {
  systemctl is-active --quiet qemu-guest-agent.service
}
EOF

PRELUDE=$(printf 'EXPECT_IP=%q\nTAILSCALE_IP=%q\nEXPECTED_HOSTKEY_FP=%q\nAMP_DOMAIN=%q\n' \
  "$GAMES_IP" "$TAILSCALE_IP" "$EXPECTED_HOSTKEY_FP" "$AMP_DOMAIN")

remote() {
  local fn="$1"
  {
    printf '%s\n%s\n%s\n' "$PRELUDE" "$LIB" "$fn"
  } | "${SSH_G[@]}" bash -s
}

echo "Verifying games (IP=$GAMES_IP)"
echo "=== 1. OS, networking, host key ==="
run_test "Hostname, static IP $GAMES_IP, /home/amp mount, DNS" remote t_os_network
run_test "SSH ed25519 host key matches expected fingerprint ($EXPECTED_HOSTKEY_FP)" remote t_hostkey
run_test "Zero failed systemd units" remote t_failed_units
run_test "QEMU guest agent active" remote t_guest_agent

echo "=== 2. Firewall, Docker, AMP, Nginx/ACME, Tailscale ==="
run_test "nftables allows 80/443/2223/2224/25565 TCP, 25565/41641 UDP, tailscale0, VLAN 99 :9100" remote t_firewall
run_test "Docker Engine active (overlay2, json-file) and ampbase:java image present" remote t_docker
run_test "AMP ampinstmgr + ADS01 + Minecraft01 Docker active (:8080/:8081/:2223/:2224/:25565)" remote t_amp_service
run_test "nginx + ACME TLS certificate present for ${AMP_DOMAIN}" remote t_nginx_acme
run_test "tailscaled healthy ($TAILSCALE_IP, --ssh)" remote t_tailscale

echo "=== 3. Monitoring, syslog, UPS, alerts ==="
run_test "node_exporter (:9100) and rsyslog forwarding active" remote t_monitoring
run_test "upsmon talking to rack-ups and SOPS secrets present" remote t_ups_and_alerts
run_test "docker-01 can scrape http://${GAMES_IP}:9100/metrics" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 http://${GAMES_IP}:9100/metrics >/tmp/.games-metrics && grep -q '^node_systemd_unit_state{' /tmp/.games-metrics && rm -f /tmp/.games-metrics"

echo "=== 4. End-to-end production integrations ==="
run_test "HTTPS proxy reaches https://${AMP_DOMAIN}/ with valid TLS" \
  bash -c "code=\$(curl -fsS -o /dev/null -w '%{http_code}' --max-time 10 https://${AMP_DOMAIN}/); [[ \$code == 200 || \$code == 302 ]]"
run_test "Tailscale SSH reaches games at $TAILSCALE_IP" \
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o StrictHostKeyChecking=accept-new "root@${TAILSCALE_IP}" '[ "$(hostname)" = games ]'

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
