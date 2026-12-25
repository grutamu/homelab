#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for edge-01, the VM for public-facing apps. Besides the
# usual health checks it proves the isolation: each address the VM must not
# reach is first shown to be up from docker-01, so "blocked" cannot just mean
# "that service was down".
#
# The blocked attempts set off the EdgeBlockedAttempt alert on Discord. That is
# the alarm working, not a problem.
#
# Usage: make test-edge-01

EDGE_01_IP="${EDGE_01_IP:-192.168.30.10}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
NAS_IP="${NAS_IP:-192.168.99.10}"

# Reachable from docker-01, and must not be from edge-01.
FORBIDDEN=(
  "${NAS_IP}:22"          # nas SSH
  "${NAS_IP}:445"         # nas SMB
  "${DOCKER_HOST_IP}:22"  # docker-01 SSH
  "${DOCKER_HOST_IP}:443" # Traefik, so every internal app
  "192.168.99.5:53"       # AdGuard
  "192.168.1.1:443"       # Router
  "192.168.99.20:22"      # Tailscale router
  "192.168.99.204:8123"   # Home Assistant
  "192.168.10.10:8006"    # Proxmox
)

# One shared connection per host: the router's intrusion prevention treats a
# burst of new SSH connections between networks as a scan and drops them.
CONTROL_DIR=$(mktemp -d /tmp/verify-edge.XXXXXX)
cleanup() {
  ssh -o ControlPath="$CONTROL_DIR/%h" -O exit "root@${EDGE_01_IP}" 2>/dev/null || true
  ssh -o ControlPath="$CONTROL_DIR/%h" -O exit "root@${DOCKER_HOST_IP}" 2>/dev/null || true
  rm -rf "$CONTROL_DIR"
}
trap cleanup EXIT

SSH_OPTS=(-o ControlMaster=auto -o ControlPersist=5m -o ControlPath="$CONTROL_DIR/%h" -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY")
SSH_E=(ssh "${SSH_OPTS[@]}" "root@${EDGE_01_IP}")
SSH_DOCKER=(ssh "${SSH_OPTS[@]}" "root@${DOCKER_HOST_IP}")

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

read -r -d '' LIB <<'EOS' || true
set -euo pipefail

# can_reach <host:port>
can_reach() {
  timeout 4 bash -c "exec 3<>/dev/tcp/${1%:*}/${1##*:}" 2>/dev/null
}

t_os_network() {
  [[ $(hostname) == edge-01 ]]
  ip -4 -o addr show | grep -q " ${EXPECT_IP}/24 "
  ip -4 route show default | grep -q "via 192.168.30.1 "
  [[ -z $(ip -6 -o addr show dev "$(ip -4 route show default | awk '{print $5; exit}')") ]]
  findmnt -n /docker-data >/dev/null
  getent hosts cloudflare.com >/dev/null
}

t_failed_units() {
  local failed
  failed=$(systemctl list-units --state=failed --no-legend --no-pager)
  if [[ -n $failed ]]; then
    echo "$failed" >&2
    return 1
  fi
}

t_guest_agent() {
  systemctl is-active --quiet qemu-guest-agent.service
}

t_no_way_around() {
  # Not `! cmd`: bash's errexit ignores negated commands.
  if systemctl cat tailscaled.service >/dev/null 2>&1; then return 1; fi
  if ip link show tailscale0 >/dev/null 2>&1; then return 1; fi
  if command -v op >/dev/null; then return 1; fi
  [[ $(find -L /run/secrets -type f | wc -l) -eq 2 ]]
}

t_firewall() {
  systemctl is-active --quiet nftables.service
  nft list table inet edge-containers | grep -q '8444 accept'
}

t_alarm() {
  nft list table inet edge-containers | grep -q 'log prefix "edge-blocked-out: "'
  systemctl is-active --quiet edge-alarm-test.timer
}

t_docker() {
  systemctl is-active --quiet docker.service
  [[ -S /run/docker/containerd/containerd.sock ]]
  systemctl is-active --quiet edge-stack.timer
  [[ $(systemctl show -p Result --value edge-stack.service) == success ]]
}

# Containers use the host's DNS stub over loopback, so this breaks if the
# firewall ever blocks `lo`.
t_containers_online() {
  local id bad=0
  resolvectl query --cache=no cloudflare.com >/dev/null
  for id in $(docker ps -q); do
    # cloudflared's image has no shell to look anything up with.
    docker exec "$id" sh -c true >/dev/null 2>&1 || continue
    if ! timeout 8 docker exec "$id" sh -c 'getent hosts cloudflare.com || nslookup cloudflare.com' >/dev/null 2>&1; then
      echo "No DNS in $(docker inspect "$id" --format '{{.Name}}')" >&2
      bad=1
    fi
  done
  return "$bad"
}

t_containers_confined() {
  local id bad=0
  for id in $(docker ps -q); do
    if docker inspect "$id" --format '{{range .Mounts}}{{println .Source}}{{end}}' | grep -q 'docker\.sock'; then
      echo "Docker socket mounted in $id" >&2
      bad=1
    fi
    if [[ $(docker inspect "$id" --format '{{.HostConfig.Privileged}} {{.HostConfig.NetworkMode}}') =~ ^true|\ host$ ]]; then
      echo "Privileged or host networking: $id" >&2
      bad=1
    fi
  done
  return "$bad"
}

t_media() {
  can_reach "${NAS_IP}:2049" || return 1
  local mnt
  mnt=$(docker inspect plex --format '{{range .Mounts}}{{if eq .Destination "/media/media"}}{{.Source}}{{end}}{{end}}')
  [[ -n $(ls -A "$mnt") ]]
  ! touch "$mnt/.edge-write-test" 2>/dev/null
}

t_blocked() {
  ! can_reach "$1"
}

# The same from inside a container, which takes a different path out.
t_blocked_from_containers() {
  local id pid target reached
  reached=$(
    for id in $(docker ps -q); do
      pid=$(docker inspect "$id" --format '{{.State.Pid}}')
      for target in "$@"; do
        if timeout 4 nsenter -t "$pid" -n bash -c "exec 3<>/dev/tcp/${target%:*}/${target##*:}" 2>/dev/null; then
          echo "$(docker inspect "$id" --format '{{.Name}}') reached $target"
        fi &
      done
    done
    wait
  )
  [[ -z $reached ]] || { echo "$reached" >&2; return 1; }
}

# 401: the gateway passed it on and the app wants its key. 405: refused.
t_gateway() {
  local app code
  for app in radarr radarr-4k sonarr; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://192.168.99.41:8444/$app/api/v3/system/status")
    [[ $code == 401 ]] || { echo "$app: expected 401, got $code" >&2; return 1; }
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://192.168.99.41:8444/$app/api/v3/config/host")
    [[ $code == 405 ]] || { echo "$app settings: expected 405, got $code" >&2; return 1; }
  done
}

t_monitoring() {
  systemctl is-active --quiet prometheus-node-exporter.service
  systemctl is-active --quiet syslog.service
  command -v homelab-notify >/dev/null
  test -s /run/secrets/discord_webhook_url
  ! grep -q REPLACE_ME /run/secrets/discord_webhook_url
}
EOS

PRELUDE=$(printf 'EXPECT_IP=%q\nNAS_IP=%q\n' "$EDGE_01_IP" "$NAS_IP")

remote() {
  {
    printf '%s\n%s\n' "$PRELUDE" "$LIB"
    printf '%q ' "$@"
    echo
  } | "${SSH_E[@]}" bash -s
}

isolated() {
  local target="$1"
  if ! "${SSH_DOCKER[@]}" "timeout 4 bash -c 'exec 3<>/dev/tcp/${target%:*}/${target##*:}'" 2>/dev/null; then
    echo "    $target does not answer docker-01 either, so this proves nothing" >&2
    return 1
  fi
  remote t_blocked "$target"
}

echo "Verifying edge-01 (IP=$EDGE_01_IP)"
echo "=== 1. OS and services ==="
run_test "Hostname, static IP $EDGE_01_IP, no IPv6, /docker-data mount, DNS" remote t_os_network
run_test "Zero failed systemd units" remote t_failed_units
run_test "QEMU guest agent active" remote t_guest_agent
run_test "Docker Engine active, last edge-stack run succeeded" remote t_docker
run_test "Containers can look up names on the internet" remote t_containers_online
run_test "node_exporter, syslog forwarding and Discord alerts configured" remote t_monitoring
run_test "docker-01 can scrape http://${EDGE_01_IP}:9100/metrics" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 http://${EDGE_01_IP}:9100/metrics | grep -c '^node_uname_info{' >/dev/null"

echo "=== 2. Isolation ==="
run_test "No Tailscale, no 1Password CLI, only the two expected secrets" remote t_no_way_around
run_test "nftables container rules loaded" remote t_firewall
run_test "Blocked attempts are logged, daily alarm test is scheduled" remote t_alarm
run_test "No container has the Docker socket, privileged mode or host networking" remote t_containers_confined
for target in "${FORBIDDEN[@]}"; do
  run_test "Blocked: edge-01 -> $target" isolated "$target"
done
if [[ -n $("${SSH_E[@]}" docker ps -q) ]]; then
  run_test "Blocked: every container -> the same addresses and the NAS" \
    remote t_blocked_from_containers "${FORBIDDEN[@]}" "${NAS_IP}:2049"
else
  echo "  [SKIP] No containers running yet; run this again after moving the first app"
fi

echo "=== 3. Public sites ==="
for url in https://requests.calzone.zone/api/v1/status https://invite.calzone.zone/; do
  run_test "Answers through Cloudflare: $url" \
    curl -fsSL --max-time 15 -o /dev/null "$url"
done
run_test "docker-01 can reach Seerr for Maintainerr" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 -o /dev/null http://${EDGE_01_IP}:5055/api/v1/status"
run_test "Seerr can reach Radarr and Sonarr, and only through the gateway" remote t_gateway

echo "=== 4. Media ==="
if "${SSH_E[@]}" docker inspect plex >/dev/null 2>&1; then
  run_test "Media share is mounted and refuses writes" remote t_media
  run_test "Plex answers on 127.0.0.1, which the nightly update relies on" \
    "${SSH_E[@]}" "curl -fsS --max-time 5 http://127.0.0.1:32400/identity >/dev/null"
else
  echo "  [SKIP] Plex is not running here yet"
fi

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
