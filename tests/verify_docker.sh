#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for the NixOS Docker host (docker-01).
#
#   MODE=staging     The staged VM (192.168.99.49) while Ubuntu docker01 still
#                    runs production. Checks host plumbing with throwaway
#                    containers, networks and volumes, removes them afterwards,
#                    and never starts a homelab-docker stack.
#   MODE=production  After cutover (192.168.99.41): the same plumbing checks
#                    plus the GPU, the migrated Tailscale identity, and every
#                    deployed stack, endpoint, scrape target and log stream.
#
# Usage: make test-docker-01-staging | make test-docker-01
# Uses file keys only (no 1Password agent): ~/.ssh/truenas is the
# claude-truenas key authorized for root in nix/modules/common/base.nix.

MODE="${MODE:-staging}"
case "$MODE" in
  staging) DEFAULT_IP=192.168.99.49 ;;
  production) DEFAULT_IP=192.168.99.41 ;;
  *) echo "MODE must be staging or production" >&2; exit 2 ;;
esac
DOCKER_HOST_IP="${DOCKER_HOST_IP:-$DEFAULT_IP}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
PVE_HOST="${PVE_HOST:-192.168.99.210}"
PVE_KEY="${PVE_KEY:-$HOME/.ssh/pve01}"
TAILSCALE_IP="${TAILSCALE_IP:-100.79.25.97}"
TEST_IMAGE="${TEST_IMAGE:-alpine:3.21}"
# Ubuntu docker01's ed25519 host key, carried over at install time.
EXPECTED_HOSTKEY_FP="${EXPECTED_HOSTKEY_FP:-SHA256:PncHwUfU6KVzrJQY/o4k9S8PBk2ygvTqQ4lOsdmUhEA}"
# Identities that must survive the move (baseline in ~/docker01-before.txt, 2026-12-13).
EXPECTED_PLEX_ID="${EXPECTED_PLEX_ID:-ab89139b5031c29fa8676e95e53d77faae7d0014}"
EXPECTED_SYNCTHING_ID="${EXPECTED_SYNCTHING_ID:-VRBCD3V-CMVEJG5-I2DTPVG-ECMBTU3-IRVDPO5-2C4JTPD-67TD3WD-CISBRQ2}"

SSH_D=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "root@${DOCKER_HOST_IP}")
SSH_PVE=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$PVE_KEY" "root@${PVE_HOST}")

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

# Remote test functions. The whole library is sent with every call and one
# function is invoked, so each check runs in its own shell on docker-01.
read -r -d '' LIB <<'EOF' || true
set -euo pipefail

ENDPOINTS="
https://photos.calzone.zone/api/server/ping
https://mealie.calzone.zone/api/app/about
https://audiobookshelf.calzone.zone/healthcheck
https://grafana.calzone.zone/api/health
https://requests.calzone.zone/api/v1/status
https://books.calzone.zone/api/v1/healthcheck
https://paperless.calzone.zone/accounts/login/
https://netbox.calzone.zone/login/
https://auth.calzone.zone/
https://sonarr.calzone.zone/ping
https://radarr.calzone.zone/ping
https://radarr-4k.calzone.zone/ping
https://prowlarr.calzone.zone/ping
https://bazarr.calzone.zone/ping
https://sabnzbd.calzone.zone/
https://qbittorrent.calzone.zone/
https://bookrequests.calzone.zone/
https://frigate.calzone.zone/api/version
https://tautulli.calzone.zone/
https://alertmanager.calzone.zone/
https://portainer.calzone.zone/
https://backrest.calzone.zone/
https://maintainerr.calzone.zone/
https://traefik-dashboard.calzone.zone/
https://syncthing.calzone.zone/
https://scrutiny.calzone.zone/
https://invite.calzone.zone/
https://minio.calzone.zone/
https://cliproxy.calzone.zone/
"

on_proxy() { docker run --rm --network proxy "$TEST_IMAGE" wget -qO- "$1"; }

t_identity() {
  [[ "$(hostname)" == docker-01 ]]
  . /etc/os-release
  [[ "$VERSION_ID" == 26.11 ]]
  ifs=$(ip -o -4 addr show | awk -v ip="${EXPECT_IP}/24" '$4 == ip { print $2 }')
  [[ "$ifs" == en* && $(wc -l <<< "$ifs") -eq 1 ]] || { echo "address ${EXPECT_IP}/24 on: ${ifs:-nothing}" >&2; return 1; }
  ip route show default | grep -q 'via 192.168.99.1'
}

t_units() {
  failed=$(systemctl --failed --no-legend --plain)
  [[ -z "$failed" ]] || { echo "$failed" >&2; return 1; }
}

t_disks() {
  [[ "$(findmnt -no FSTYPE /)" == ext4 && "$(findmnt -no FSTYPE /docker-data)" == ext4 ]]
  [[ "$(findmnt -no SOURCE /docker-data)" != "$(findmnt -no SOURCE /)" ]]
  [[ "$(readlink -f /dev/disk/by-partlabel/disk-data-docker-data)" == "$(findmnt -no SOURCE /docker-data)" ]]
  systemctl show docker.service -p RequiresMountsFor | grep -q /docker-data
  swapon --show=NAME --noheadings | grep -q zram
  swapon --show=NAME --noheadings | grep -qx /var/lib/swapfile
}

t_secrets() {
  for s in discord_webhook_url nut_observer_password op_connect_token github_deploy_key onepassword_credentials_json; do
    [[ -s "/run/secrets/$s" ]] || { echo "missing secret $s" >&2; return 1; }
  done
  c=/root/homelab-docker/1password/1password-credentials.json
  [[ -L "$c" && "$(stat -L -c %a "$c")" == 444 ]]
  jq -e '.verifier and .encCredentials and .deviceUuid' "$c" >/dev/null
  env=/run/secrets/rendered/op-connect.env
  [[ "$(stat -c %a "$env")" == 400 ]]
  grep -qx 'OP_CONNECT_HOST=http://localhost:7070' "$env"
  grep -qE '^OP_CONNECT_TOKEN=[A-Za-z0-9._-]{100,}$' "$env"
  bash -lc '[[ -n "$OP_CONNECT_TOKEN" && "$OP_CONNECT_HOST" == http://localhost:7070 ]]'
  command -v op >/dev/null
}

t_github() {
  for f in id_ed25519_homelab_docker config known_hosts_github; do
    [[ -f "/root/.ssh/$f" && ! -L "/root/.ssh/$f" ]] || { echo "/root/.ssh/$f is not a regular file" >&2; return 1; }
  done
  [[ "$(stat -c %a /root/.ssh/id_ed25519_homelab_docker)" == 600 ]]
  out=$(ssh -o BatchMode=yes -T git@github.com 2>&1 || true)
  [[ "$out" == *grutamu/homelab-docker* ]] || { echo "$out" >&2; return 1; }
  git ls-remote git@github.com:grutamu/homelab-docker.git HEAD >/dev/null
}

t_github_in_container() {
  # Same view the github-runner container gets: /root/.ssh bind-mounted read-only.
  docker run --rm -v /root/.ssh:/root/.ssh:ro "$TEST_IMAGE" sh -c \
    'apk add -q --no-cache git openssh-client >/dev/null && git ls-remote git@github.com:grutamu/homelab-docker.git HEAD' >/dev/null
}

t_docker_engine() {
  systemctl is-active --quiet docker.service
  info=$(docker info --format '{{.Driver}}|{{.LoggingDriver}}|{{.CgroupDriver}}|{{.LiveRestoreEnabled}}|{{.DockerRootDir}}')
  [[ "$info" == "overlay2|json-file|systemd|true|/var/lib/docker" ]] || { echo "docker info: $info" >&2; return 1; }
  [[ -S /run/containerd/containerd.sock ]] || { echo "/run/containerd/containerd.sock is not a live socket" >&2; return 1; }
  docker compose version >/dev/null
  docker buildx version >/dev/null
  systemctl is-active --quiet docker-prune.timer
}

t_bridges() {
  docker network rm verify-br >/dev/null 2>&1 || true
  docker network create verify-br >/dev/null
  trap 'docker rm -f verify-veth >/dev/null 2>&1 || true; docker network rm verify-br >/dev/null 2>&1 || true' EXIT
  docker run -d --name verify-veth --network verify-br "$TEST_IMAGE" sleep 60 >/dev/null
  sleep 2
  # networkd must leave Docker's veths alone (the NIC is matched by Name=en*).
  bad=$(networkctl list --no-legend | awk '$2 ~ /^veth/ && $5 != "unmanaged" { print $2, $5 }')
  [[ -z "$bad" ]] || { echo "networkd manages: $bad" >&2; return 1; }
  if ip -o -4 addr show | awk '$2 ~ /^veth/ { print $4 }' | grep -q '^192\.168\.'; then
    echo "a veth was given a LAN address" >&2
    return 1
  fi
  # Prometheus' path to the native node_exporter: container -> host-gateway:9100.
  n=$(docker run --rm --network verify-br --add-host=node-exporter:host-gateway "$TEST_IMAGE" \
        sh -c 'wget -qO- http://node-exporter:9100/metrics | grep -c ^node_uname_info')
  [[ "$n" == 1 ]]
}

t_nfs_volume() {
  docker rm -f verify-nfs >/dev/null 2>&1 || true
  docker volume rm -f verify-nfs >/dev/null 2>&1 || true
  # Same driver_opts as the stacks, plus ro.
  docker volume create --driver local --opt type=nfs \
    --opt o=addr=truenas.calzone.zone,nolock,soft,nfsvers=4.2,nconnect=4,noatime,ro \
    --opt device=:/mnt/hdd-pool/media verify-nfs >/dev/null
  trap 'docker rm -f verify-nfs >/dev/null 2>&1 || true; docker volume rm -f verify-nfs >/dev/null 2>&1 || true' EXIT
  docker run -d --name verify-nfs -v verify-nfs:/media:ro "$TEST_IMAGE" sleep 120 >/dev/null
  mp=/var/lib/docker/volumes/verify-nfs/_data
  opts=$(findmnt -no OPTIONS "$mp")
  [[ "$opts" == *vers=4.2* && "$opts" == *nconnect=4* ]] || { echo "NFS options: $opts" >&2; return 1; }
  [[ -n "$(docker exec verify-nfs ls /media)" ]]
  # node_exporter must statfs() it through /var/lib/docker (0710): series present, no error.
  sleep 1
  curl -s localhost:9100/metrics | grep '^node_filesystem_device_error' | grep -F "mountpoint=\"$mp\"" | grep -q ' 0$'
}

t_hostnet_listener_start() {
  docker rm -f verify-hostnet >/dev/null 2>&1 || true
  docker run -d --name verify-hostnet --network host "$TEST_IMAGE" \
    sh -c 'apk add -q --no-cache busybox-extras >/dev/null && exec httpd -f -p 17070' >/dev/null
  for _ in $(seq 1 30); do
    curl -s -o /dev/null http://127.0.0.1:17070/ && return 0
    sleep 1
  done
  return 1
}

t_hostnet_listener_stop() {
  docker rm -f verify-hostnet >/dev/null 2>&1 || true
}

t_ups() {
  upsc rack-ups@192.168.99.204:3493 ups.status 2>/dev/null | grep -qE 'OL|OB'
  systemctl is-active --quiet upsmon.service
  if [[ "$MODE" == staging ]]; then
    grep -q DRY-RUN /etc/nut/upsmon.conf
  elif grep -q DRY-RUN /etc/nut/upsmon.conf; then
    echo "upsmon is still in dry-run (isStaging = true?)" >&2
    return 1
  fi
}

t_alerts() {
  command -v homelab-notify >/dev/null
  [[ "$(systemctl show docker.service -p OnFailure --value)" == *homelab-notify-failure@* ]]
  if [[ "${SEND_TEST_ALERT:-0}" == 1 ]]; then
    homelab-notify info "docker-01 verification" "Test alert from tests/verify_docker.sh (MODE=$MODE)"
  fi
}

t_tailscale() {
  systemctl is-active --quiet tailscaled.service
  [[ "$MODE" == production ]] || return 0
  st=$(tailscale status --json)
  jq -e --arg ip "$TAILSCALE_IP" '.Self.TailscaleIPs | index($ip)' <<< "$st" >/dev/null
  [[ "$(jq -r .Self.HostName <<< "$st")" == docker-01 ]]
  tailscale debug prefs | jq -e '.RunSSH == true' >/dev/null
}

t_gpu_host() {
  local pci dm va
  pci=$(lspci -nnk -d 8086:56a6)
  grep -q 'Kernel driver in use: i915' <<< "$pci"
  [[ "$(stat -c %g /dev/dri/renderD128)" == 993 && "$(getent group render | cut -d: -f3)" == 993 ]]
  dm=$(dmesg)
  grep -q 'GuC firmware' <<< "$dm"
  if grep -i i915 <<< "$dm" | grep -qiE 'wedged|failed to load|initialization failed'; then
    grep -i i915 <<< "$dm" | grep -iE 'wedged|failed to load|initialization failed' >&2
    return 1
  fi
  va=$(vainfo --display drm --device /dev/dri/renderD128 2>&1)
  grep -q VAProfileHEVCMain <<< "$va"
}

t_gpu_containers() {
  # Runs as uid 1000 with group_add 993: proves the pinned render GID.
  docker exec immich_server sh -c 'test -r /dev/dri/renderD128 && test -w /dev/dri/renderD128'
  docker exec plex test -e /dev/dri/renderD128
  # Frigate pins its OpenVINO detector to GPU and fails loudly without one.
  docker exec frigate curl -fsS http://127.0.0.1:5000/api/stats \
    | jq -e '[.detectors[] | .inference_speed] | length > 0 and all(. > 0)' >/dev/null
}

t_connect() {
  curl -fsS -m 5 http://localhost:7070/heartbeat >/dev/null
  bash -lc 'curl -fsS -m 5 -H "Authorization: Bearer $OP_CONNECT_TOKEN" http://localhost:7070/v1/vaults' | jq -e 'length > 0' >/dev/null
  bash -lc 'op run --env-file=/root/homelab-docker/backup/.env.tpl -- sh -c '\''test -n "$RESTIC_PASSWORD"'\''' >/dev/null
}

t_stacks() {
  missing=()
  for s in $(/root/homelab-docker/deploy.sh --list) github-runner; do
    n=$(docker ps -q --filter "label=com.docker.compose.project=$s" | wc -l)
    (( n > 0 )) || missing+=("$s")
  done
  (( ${#missing[@]} == 0 )) || { echo "no running containers: ${missing[*]}" >&2; return 1; }
}

t_container_health() {
  bad=$( (docker ps -a --filter status=restarting --format '{{.Names}} restarting'; docker ps --filter health=unhealthy --format '{{.Names}} unhealthy') )
  [[ -z "$bad" ]] || { echo "$bad" >&2; return 1; }
  exited=$(docker ps -a --filter status=exited --format '{{.Names}} {{.Status}}' | grep -v 'Exited (0)' || true)
  [[ -z "$exited" ]] || { echo "$exited" >&2; return 1; }
}

t_networks() {
  [[ "$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' proxy)" == 172.19.0.0/16 ]]
  [[ "$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' mcp-servers)" == 172.30.100.0/24 ]]
}

t_nfs_mounts() {
  mounts=$(findmnt -rn -t nfs4,nfs -o TARGET,OPTIONS | grep '^/var/lib/docker/volumes/' || true)
  n=$(grep -c . <<< "$mounts" || true)
  (( n >= 10 )) || { echo "only $n NFS volume mounts:" >&2; echo "$mounts" >&2; return 1; }
  if grep -v 'vers=4.2' <<< "$mounts" | grep -q .; then
    echo "NFS mounts not on 4.2:" >&2
    grep -v 'vers=4.2' <<< "$mounts" >&2
    return 1
  fi
  m=$(curl -s localhost:9100/metrics | grep '^node_filesystem_device_error' | grep '/var/lib/docker/volumes/' || true)
  (( $(grep -c . <<< "$m" || true) >= 10 )) || { echo "node_exporter sees too few NFS mounts" >&2; return 1; }
  if grep -q ' 1$' <<< "$m"; then
    echo "node_exporter reports NFS mount errors:" >&2
    grep ' 1$' <<< "$m" >&2
    return 1
  fi
}

t_endpoints() {
  fails=()
  for u in $ENDPOINTS; do
    h=${u#https://}
    h=${h%%/*}
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' --resolve "$h:443:$EXPECT_IP" "$u" || true)
    [[ "$code" =~ ^(2|3)[0-9][0-9]$ || "$code" == 401 || "$code" == 403 ]] || fails+=("$u -> ${code:-000}")
  done
  curl -fsS -m 10 "http://$EXPECT_IP:32400/identity" | grep -q machineIdentifier || fails+=("plex :32400/identity")
  (( ${#fails[@]} == 0 )) || { printf '%s\n' "${fails[@]}" >&2; return 1; }
}

t_prometheus() {
  json=$(on_proxy 'http://prometheus:9090/api/v1/targets?state=active')
  # gpu-host-llama/qengine flap by design (prometheus.yaml).
  down=$(jq -r '.data.activeTargets[] | select(.health != "up")
    | select(.labels.job | test("^gpu-host-(llama|qengine)$") | not)
    | "\(.labels.job) \(.scrapeUrl) \(.lastError)"' <<< "$json")
  [[ -z "$down" ]] || { echo "$down" >&2; return 1; }
  [[ "$(on_proxy 'http://prometheus:9090/api/v1/query?query=node_uname_info%7Bjob%3D%22node-exporter%22%7D' \
        | jq -r '.data.result[0].metric.nodename')" == docker-01 ]]
  probes=$(on_proxy 'http://prometheus:9090/api/v1/query?query=probe_success%3D%3D0' | jq -r '.data.result[].metric.instance')
  [[ -z "$probes" ]] || { echo "failing blackbox probes: $probes" >&2; return 1; }
}

t_loki() {
  # {host="docker-01",job="journal"}, {host="docker-01",stack=~".+"}, {job="syslog",host="nas"}
  for sel in '%7Bhost%3D%22docker-01%22%2Cjob%3D%22journal%22%7D' \
             '%7Bhost%3D%22docker-01%22%2Cstack%3D~%22.%2B%22%7D' \
             '%7Bjob%3D%22syslog%22%2Chost%3D%22nas%22%7D'; do
    n=$(on_proxy "http://loki:3100/loki/api/v1/query_range?query=$sel&since=30m&limit=1" | jq '.data.result | length')
    (( n > 0 )) || { echo "no Loki logs in the last 30m for $sel" >&2; return 1; }
  done
}

t_identities() {
  plex=$(curl -fsS -m 10 http://127.0.0.1:32400/identity | grep -oE 'machineIdentifier="[^"]*"' | cut -d'"' -f2)
  [[ "$plex" == "$EXPECTED_PLEX_ID" ]] || { echo "Plex machineIdentifier $plex, expected $EXPECTED_PLEX_ID" >&2; return 1; }
  st=$(docker exec syncthing syncthing device-id 2>/dev/null || docker exec syncthing syncthing --device-id 2>/dev/null || true)
  [[ "$st" == "$EXPECTED_SYNCTHING_ID" ]] || { echo "Syncthing device ID ${st:-unreadable}, expected $EXPECTED_SYNCTHING_ID" >&2; return 1; }
}

t_runner() {
  docker ps -q --filter name=^github_runner$ --filter status=running | grep -q .
  docker logs --tail 300 github_runner 2>&1 | grep -q 'Listening for Jobs'
  docker exec github_runner git -C /root/homelab-docker fetch --dry-run origin
}
EOF

remote() {
  local prelude
  prelude=$(printf 'MODE=%q\nEXPECT_IP=%q\nTAILSCALE_IP=%q\nTEST_IMAGE=%q\nSEND_TEST_ALERT=%q\nEXPECTED_PLEX_ID=%q\nEXPECTED_SYNCTHING_ID=%q\n' \
    "$MODE" "$DOCKER_HOST_IP" "$TAILSCALE_IP" "$TEST_IMAGE" "${SEND_TEST_ALERT:-0}" "$EXPECTED_PLEX_ID" "$EXPECTED_SYNCTHING_ID")
  "${SSH_D[@]}" "${prelude}"$'\n'"${LIB}"$'\n'"$1"
}

on_pve() {
  "${SSH_PVE[@]}" "$(printf 'set -euo pipefail\nTARGET=%q\n' "$DOCKER_HOST_IP")"$'\n'"$1"
}

host_key_matches() {
  local fp
  fp=$(ssh-keyscan -T 5 -t ed25519 "$DOCKER_HOST_IP" 2>/dev/null | ssh-keygen -lf - | awk '{print $2}')
  [[ "$fp" == "$EXPECTED_HOSTKEY_FP" ]] || { echo "host key $fp, expected $EXPECTED_HOSTKEY_FP" >&2; return 1; }
}

echo "=== docker-01 verification (MODE=$MODE, host $DOCKER_HOST_IP) ==="

echo "=== 1. Host identity, disks, units ==="
run_test "SSH host key is Ubuntu docker01's (carried over)" host_key_matches
run_test "Hostname docker-01, NixOS 26.11, $DOCKER_HOST_IP on the en* NIC only" remote t_identity
run_test "No failed systemd units" remote t_units
run_test "Split disks: / and /docker-data on separate ext4 devices; docker requires the mount; zram + swapfile" remote t_disks

echo "=== 2. Secrets and deploy plumbing ==="
run_test "sops-nix secrets, 1Password Connect credentials (0444), OP_CONNECT_* in root login shells, op CLI" remote t_secrets
run_test "GitHub deploy key authenticates as grutamu/homelab-docker (real files in /root/.ssh)" remote t_github
run_test "Deploy key works inside a container with /root/.ssh:ro (github-runner's view)" remote t_github_in_container

echo "=== 3. Docker Engine, networking and firewall ==="
run_test "Docker: overlay2 (no containerd snapshotter), json-file logs, systemd cgroups, live-restore, compose + buildx, weekly prune" remote t_docker_engine
run_test "networkd leaves veths unmanaged; bridge container reaches node_exporter via host-gateway:9100" remote t_bridges
run_test "node_exporter :9100 reachable from VLAN 99 (pve-01)" on_pve 'curl -sf -m 5 "http://$TARGET:9100/metrics" | grep -q ^node_uname_info'
if [[ "$MODE" == staging ]]; then
  run_test "Host-network listener starts (stand-in for 1Password Connect)" remote t_hostnet_listener_start
  run_test "Host-network ports are firewalled from the LAN (pve-01 cannot reach :17070)" on_pve '! curl -s -m 3 -o /dev/null "http://$TARGET:17070/"'
  remote t_hostnet_listener_stop || true
else
  run_test "1Password Connect :7070 is firewalled from the LAN" on_pve '! curl -s -m 3 -o /dev/null "http://$TARGET:7070/heartbeat"'
fi

echo "=== 4. NFSv4.2 Docker volumes ==="
run_test "local-driver NFS volume from nas mounts with vers=4.2,nconnect=4 and node_exporter can statfs it" remote t_nfs_volume

echo "=== 5. UPS, alerts, Tailscale ==="
run_test "NUT reads rack-ups; upsmon $([[ $MODE == staging ]] && echo 'in dry-run' || echo 'armed')" remote t_ups
run_test "homelab-notify present and wired to docker.service OnFailure" remote t_alerts
run_test "tailscaled running$([[ $MODE == production ]] && echo ", node is docker-01 at $TAILSCALE_IP with Tailscale SSH")" remote t_tailscale

if [[ "$MODE" == production ]]; then
  echo "=== 6. Intel Arc A310 ==="
  run_test "Arc A310 on i915 with GuC firmware, render GID 993, VA-API HEVC" remote t_gpu_host
  run_test "immich (uid 1000 + group 993), plex and frigate (OpenVINO detector) can use the GPU" remote t_gpu_containers

  echo "=== 7. Stacks ==="
  run_test "1Password Connect heartbeat and op vault list" remote t_connect
  run_test "Every deploy.sh stack (and github-runner) has running containers" remote t_stacks
  run_test "No restarting, unhealthy or non-zero-exited containers" remote t_container_health
  run_test "proxy is 172.19.0.0/16 (cliproxyapi trusts it) and mcp-servers is 172.30.100.0/24" remote t_networks
  run_test "All 10 NFS volume mounts are NFSv4.2 and healthy in node_exporter" remote t_nfs_mounts
  run_test "Every Traefik route answers with a valid certificate; Plex :32400 answers" remote t_endpoints
  run_test "Plex server identity and Syncthing device ID unchanged from the Ubuntu baseline" remote t_identities
  run_test "Prometheus: all targets up (except flapping gpu-host-llama/qengine), node_exporter is docker-01, no failing probes" remote t_prometheus
  run_test "Loki receiving docker-01 journal + container logs and nas syslog" remote t_loki
  run_test "GitHub runner listening and able to fetch the repo" remote t_runner
  run_test "Tailscale SSH reaches docker-01 at $TAILSCALE_IP" \
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o IdentityAgent=none "root@$TAILSCALE_IP" '[ "$(hostname)" = docker-01 ]'
fi

echo ""
echo "========================================"
echo "Verification complete (MODE=$MODE): ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
echo "========================================"
(( FAIL_COUNT == 0 ))
