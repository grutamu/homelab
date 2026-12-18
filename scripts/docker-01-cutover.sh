#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote script bodies are single-quoted on purpose: they expand on the target
#
# Unattended cutover: Ubuntu docker01 (VM 102) -> NixOS docker-01 (VM 106).
# Runbook: docs/docker-01-cutover-plan.md (sections 5-7).
#
#   scripts/docker-01-cutover.sh status      where things stand (read-only)
#   scripts/docker-01-cutover.sh preflight   every go/no-go check (read-only)
#   scripts/docker-01-cutover.sh run         preflight -> prepare -> cutover -> verify
#   scripts/docker-01-cutover.sh rollback    production back on VM 102, from any state
#
# Options:
#   --dry-run        run every read-only check and remote script for real, but only
#                    print the changes (rsync --dry-run, nixos-rebuild build, ...)
#   --yes            skip the "type cutover" confirmation before the downtime starts
#   --force-window   allow starting inside the vzdump (21:00) / Backrest (03:00) windows
#   --allow-busy     start despite active Plex streams or a running Backrest backup
#
# How it stays safe:
#   - It runs from this workstation with file keys only (~/.ssh/pve01,
#     ~/.ssh/truenas, the sops age key): no 1Password prompts, and nothing it
#     needs lives on docker01 (cliproxyapi, the MCP portal and Pocket-ID all go
#     down with it). Under caffeinate, so the Mac does not sleep mid-cutover.
#   - `run` changes nothing until preflight passes and causes no downtime until
#     prepare passes and you confirm.
#   - During the downtime every step is gated. A failed hard gate rolls
#     production back to VM 102 automatically; soft failures are reported.
#   - `rollback` reads live state (VM power, GPU, who answers on .41) instead of
#     trusting a log, so it is safe at any point and safe to repeat.
#   - Every remote script refuses to run unless the host's name matches
#     (docker01 and docker-01 both own 192.168.99.41 at different times).
#   - Every external effect goes through the transport functions below;
#     tests/cutover_sim.sh replaces them with a simulated pve01 and hosts.
#
# Exit codes: 0 done, 3 done with warnings, 1 stopped before any downtime,
#             4 failed during downtime and rolled back, 5 needs attention, 130 interrupted.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash; do [ -x "$b" ] && exec "$b" "$0" "$@"; done
  echo "bash >= 4 is required (macOS /bin/bash is 3.2)" >&2
  exit 2
fi
set -Eeuo pipefail

if [[ -n ${CUTOVER_LIB:-} ]]; then
  # tests/cutover_live.sh sources the script like this to call single functions
  # against the real hosts. Nothing below the function definitions runs.
  MODE=lib DRY=${DRY:-1} ASSUME_YES=0 FORCE_WINDOW=0 ALLOW_BUSY=0
else
  ORIG_ARGS=("$@")
  MODE=${1:-}
  [ $# -gt 0 ] && shift
  DRY=0 ASSUME_YES=0 FORCE_WINDOW=0 ALLOW_BUSY=0
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) DRY=1 ;;
      --yes) ASSUME_YES=1 ;;
      --force-window) FORCE_WINDOW=1 ;;
      --allow-busy) ALLOW_BUSY=1 ;;
      *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
  done
  case $MODE in
    status | preflight | run | rollback) ;;
    *) sed -n '4,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
  esac
fi

# ---------------------------------------------------------------- settings
REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# pve01's VLAN 99 leg, not 192.168.10.10: this workstation reaches the homelab through the
# tailscale-home subnet router (192.168.99.20), so .10.10 crosses the UDM-Pro, whose IPS
# blocked the burst of SSH logins a preflight makes ("Threat Detected and Blocked",
# 2026-12-13 18:02). .99.210 is on the router's own segment, like the API endpoint tofu uses.
PVE_ADDR=${PVE_ADDR:-192.168.99.210}
PVE_KEY=${PVE_KEY:-$HOME/.ssh/pve01}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/truenas}
SOPS_AGE_KEY_FILE=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}
LOG_ROOT=${LOG_ROOT:-$HOME/docker01-cutover}

OLD_VM=102 NEW_VM=106
OLD_HOST=docker01 NEW_HOST=docker-01
PROD_IP=192.168.99.41 STAGING_IP=192.168.99.49 TS_IP=100.79.25.97
GPU_MAPPING=intel-arc-a310 GPU_PCI=0000:3f:00.0
VZDUMP_JOB=backup-c2a1f609-f386
PROXY_SUBNET=172.19.0.0/16
EXPECT_NFS=10
MIN_UBUNTU_CONTAINERS=50
RETIRED="jobtracker node-exporter"
CRITICAL="onepassword-connect-api traefik cf-tunnel cliproxyapi pocket-id-pocket-id-1"
TF_COMMON=(-var=enable_docker_01=true -var=docker_01_attach_iso=false -var=docker_01_agent_enabled=true)
TF_STAGING=("${TF_COMMON[@]}" -var=docker_01_attach_gpu=false -var=docker_01_started=true)
TF_PROD=("${TF_COMMON[@]}" -var=docker_01_attach_gpu=true -var=docker_01_started=true)
TF_PARKED=("${TF_COMMON[@]}" -var=docker_01_attach_gpu=false -var=docker_01_started=false)

# ---------------------------------------------------------------- caffeinate + logging
if [[ $MODE == run || $MODE == rollback ]] && [[ -z ${CUTOVER_CAFFEINATED:-} && -z ${CUTOVER_SHIM:-} ]] \
  && command -v caffeinate >/dev/null 2>&1; then
  CUTOVER_CAFFEINATED=1 exec caffeinate -dimsu "$BASH" "$0" "$MODE" "${ORIG_ARGS[@]:1}"
fi

RUN_ID=$(date +%Y%m%d-%H%M%S)-$MODE
LOG_DIR=$LOG_ROOT/$RUN_ID
mkdir -p "$LOG_DIR"
ln -sfn "$LOG_DIR" "$LOG_ROOT/latest-$MODE"
RUNNING_LIST_FILE=$LOG_ROOT/ubuntu-running.txt # what Ubuntu ran before the cutover stopped it
[[ $MODE == lib ]] || exec > >(tee -a "$LOG_DIR/output.log") 2>&1

WARNINGS=()
STAGE=start
ts() { date +%H:%M:%S; }
say() { printf '%s  %s\n' "$(ts)" "$*"; }
step() { # dry runs are not recorded: `status` reports the last real stage
  STAGE=$1
  printf '\n%s  == %s\n' "$(ts)" "$2"
  ((DRY)) || echo "$1 $(date +%FT%T)" >>"$LOG_ROOT/stages"
}
ok() { printf '%s     ok  %s\n' "$(ts)" "$*"; }
bad() { printf '%s   FAIL  %s\n' "$(ts)" "$*"; }
warn() { printf '%s   warn  %s\n' "$(ts)" "$*"; WARNINGS+=("$*"); }
kv() { sed -n "s/^$1=//p" <<<"$2" | head -1; }
num() { [[ $1 =~ ^[0-9]+$ ]] && echo "$((10#$1))" || echo -1; } # non-numbers compare as -1
in_list() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# ---------------------------------------------------------------- transport
# The only functions that touch the outside world. tests/cutover_sim.sh
# replaces them (CUTOVER_SHIM) to drive every path against a simulated world.
SSH_BASE=(ssh -o BatchMode=yes -o IdentityAgent=none -o ConnectTimeout=10
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=accept-new)

pve_q() { # pve_q LABEL 'command'   read-only, always runs
  "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$PVE_KEY" "root@$PVE_ADDR" "$2"
}
pve_do() { # pve_do LABEL 'command'  makes a change
  if ((DRY)); then say "    [dry-run] pve01: $2"; return 0; fi
  "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$PVE_KEY" "root@$PVE_ADDR" "$2"
}

_script() { # _script HOSTNAME [VAR=value ...] <body : the complete remote script
  local host=$1 a
  shift
  # The whole script is one { } block, so the remote bash parses all of it before
  # running any of it. Without that, bash -s reads its script from stdin as it
  # goes, and any command that reads stdin (ssh, docker save, deploy.sh) would
  # swallow every line after it; a script cut off in transit would half-run.
  printf '{\nset -euo pipefail\nDRY=%q\nEXPECT_HOST=%q\n' "$DRY" "$host"
  for a in "$@"; do printf '%s=%q\n' "${a%%=*}" "${a#*=}"; done
  cat <<'EOF'
if [ "$(hostname)" != "$EXPECT_HOST" ]; then echo "refusing to run on $(hostname): expected $EXPECT_HOST" >&2; exit 97; fi
mut() { if [ "$DRY" = 1 ]; then echo "    [dry-run] $(hostname): $*"; else "$@"; fi; }
lines() { { "$@" 2>/dev/null || true; } | wc -l | tr -d ' '; }
nfs_mounts() { lines findmnt -rn -t nfs4,nfs; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" = true ]; }
RS_DRY=(); [ "$DRY" = 1 ] && RS_DRY=(--dry-run)
staging_next_boot() { # NixOS: make the newest generation built for 192.168.99.49 the default boot entry
  local g n best=""
  for g in /nix/var/nix/profiles/system-*-link; do
    grep -q '^Address=192.168.99.49/' "$g/etc/systemd/network/10-vlan99.network" 2>/dev/null || continue
    n=${g##*/system-}; n=${n%-link}
    if [ -z "$best" ] || [ "$n" -gt "$best" ]; then best=$n; fi
  done
  if [ -z "$best" ]; then echo "    no staging generation left to boot" >&2; return 1; fi
  if [ "$DRY" = 1 ]; then echo "    [dry-run] $(hostname): next boot -> generation $best (staging)"; return 0; fi
  nix-env -p /nix/var/nix/profiles/system --switch-generation "$best" >/dev/null 2>&1 || { echo "    nix-env --switch-generation $best failed" >&2; return 1; }
  /nix/var/nix/profiles/system/bin/switch-to-configuration boot >/tmp/docker01-boot-revert.log 2>&1 \
    || { tail -5 /tmp/docker01-boot-revert.log >&2; return 1; }
}
EOF
  cat
  printf '\n}\n'
}

vm() { # vm IP HOSTNAME LABEL [VAR=value ...] <<'EOF' script EOF
  local ip=$1 host=$2
  shift 3
  _script "$host" "$@" | "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$ip" bash -s
}

ub() { # ub LABEL [VAR=value ...]: Ubuntu docker01 over the LAN (rollback key), else Tailscale SSH
  shift
  local script rc=0 err
  script=$(_script "$OLD_HOST" "$@")
  err=$(mktemp)
  "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$PROD_IP" bash -s <<<"$script" 2>"$err" || rc=$?
  if ((rc == 255)); then # no LAN login (key not installed yet, or unreachable): Tailscale SSH
    rc=0
    "${SSH_BASE[@]}" "root@$TS_IP" bash -s <<<"$script" || rc=$?
  else
    cat "$err" >&2
  fi
  rm -f "$err"
  return "$rc"
}

ub_lan_hostname() { # direct LAN login only (no Tailscale fallback): proves the rollback path
  "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$PROD_IP" hostname 2>/dev/null || true
}

probe() { # probe IP -> "hostname" or "unreachable"
  "${SSH_BASE[@]}" -o IdentitiesOnly=yes -o ConnectTimeout=5 -i "$SSH_KEY" "root@$1" hostname 2>/dev/null || echo unreachable
}

tf() {
  local cmd
  printf -v cmd '%q ' tofu -chdir=tofu "$@"
  (cd "$REPO_DIR" && SOPS_AGE_KEY_FILE="$SOPS_AGE_KEY_FILE" sops exec-env secrets/tofu.yaml "$cmd")
}

tf_plan() { # tf_plan LABEL PLANFILE VARS... -> prints exact|nochange|other (details in the log dir)
  local label=$1 planfile=$2 out
  shift 2
  if ! out=$(tf plan -no-color -input=false -out="$planfile" "$@" 2>&1); then
    printf '%s\n' "$out" >"$LOG_DIR/$label.plan.txt"
    echo other
    return 0
  fi
  printf '%s\n' "$out" >"$LOG_DIR/$label.plan.txt"
  if grep -q "No changes." <<<"$out"; then
    echo nochange
  elif grep -q "Plan: 0 to add, 1 to change, 0 to destroy." <<<"$out" \
    && [ "$(grep -c ' will be ' <<<"$out")" = 1 ] \
    && grep -q 'module.docker_01\[0\].proxmox_virtual_environment_vm.this will be updated in-place' <<<"$out"; then
    echo exact
  else
    echo other
  fi
}

tf_apply() { # tf_apply LABEL PLANFILE
  if ((DRY)); then say "    [dry-run] tofu apply ($1)"; rm -f "$2"; return 0; fi
  local rc=0
  tf apply -no-color -input=false "$2" >"$LOG_DIR/$1.apply.txt" 2>&1 || rc=$?
  rm -f "$2"
  tail -2 "$LOG_DIR/$1.apply.txt" | sed 's/^/      /'
  return "$rc"
}

push_flake() { # push_flake IP DEST
  if ((DRY)) && [[ $2 == /etc/* ]]; then say "    [dry-run] rsync flake -> $1:$2"; return 0; fi
  rsync -a --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
    -e "ssh -o BatchMode=yes -o IdentityAgent=none -o IdentitiesOnly=yes -i $SSH_KEY" \
    "$REPO_DIR/" "root@$1:$2/"
}

gh_busy() { # in-progress homelab-docker workflow runs, or "unknown"
  gh run list --repo grutamu/homelab-docker --status in_progress --json databaseId --jq length 2>/dev/null || echo unknown
}
run_verify_suite() { MODE=production DOCKER_HOST_IP=$PROD_IP "$REPO_DIR/tests/verify_docker.sh"; }
clock_hm() { date +%H%M; }
nap() { sleep "$1"; }
ask() { # ask PROMPT EXPECTED
  ((ASSUME_YES)) && return 0
  local a
  read -r -p "$1" a </dev/tty || return 1
  [[ $a == "$2" ]]
}

if [[ -n ${CUTOVER_SHIM:-} ]]; then
  # shellcheck source=/dev/null
  source "$CUTOVER_SHIM"
fi

wait_for() { # wait_for DESCRIPTION TIMEOUT_S INTERVAL_S command...
  local desc=$1 interval=$3 tries i
  tries=$((($2 + $3 - 1) / $3))
  shift 3
  for ((i = 0; i <= tries; i++)); do
    "$@" && return 0
    ((i < tries)) && nap "$interval"
  done
  say "    gave up after ${tries} tries: $desc"
  return 1
}

# ---------------------------------------------------------------- shared queries
vm_state() { # vm_state VMID -> "running|stopped gpu=<0|1> onboot=<0|1> mem=<MiB>"
  pve_q "vm_state_$1" "s=\$(qm status $1 | awk '{print \$2}'); c=\$(qm config $1);
    g=\$(grep -cE '^hostpci[0-9]+: .*($GPU_MAPPING|$GPU_PCI)' <<<\"\$c\" || true);
    o=\$(sed -n 's/^onboot: //p' <<<\"\$c\"); m=\$(sed -n 's/^memory: //p' <<<\"\$c\");
    echo \"\$s gpu=\$g onboot=\${o:-0} mem=\$m\""
}
field() { sed -n "s/.*$1=\([^ ]*\).*/\1/p" <<<"$2"; } # field NAME "$(vm_state N)"

# ---------------------------------------------------------------- remote steps
d01_facts() { # d01_facts IP LABEL : read-only facts about docker-01 at IP
  vm "$1" "$NEW_HOST" "$2" PROD_IP="$PROD_IP" <<'EOF'
cur=/run/current-system/etc/systemd/network/10-vlan99.network
nxt=/nix/var/nix/profiles/system/etc/systemd/network/10-vlan99.network
echo "cur_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' "$cur" | head -1)"
echo "next_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' "$nxt" | head -1)"
echo "live_ips=$(ip -o -4 addr show scope global | awk '$2 ~ /^en/ {print $4}' | tr '\n' ' ')"
echo "containers=$(lines docker ps -q)"
echo "docker=$(systemctl is-active docker || true)"
echo "datadir=$(findmnt -no TARGET /docker-data || true)"
echo "root_free_g=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)"
echo "data_free_g=$(df -BG --output=avail /docker-data | tail -1 | tr -dc 0-9)"
echo "ts_active=$(systemctl is-active tailscaled || true)"
echo "ts_state=$(test -s /var/lib/tailscale/tailscaled.state && echo present || echo none)"
echo "migration=$(ssh -i /root/migration_ed25519 -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "root@$PROD_IP" hostname </dev/null 2>/dev/null || echo fail)"
echo "nfs_port=$(timeout 3 bash -c '</dev/tcp/192.168.99.10/2049' 2>/dev/null && echo open || echo closed)"
echo "flake=$(test -f /etc/nixos-flake/flake.nix && echo present || echo none)"
# the weekly `docker system prune --all` deletes every image no container uses, i.e. all
# of them on an idle staging host: it must not run between the image check and the deploy
nxt_prune=$(systemctl show docker-prune.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)
echo "prune_in_min=$(if [ -n "$nxt_prune" ] && t=$(date -d "$nxt_prune" +%s 2>/dev/null); then echo $(((t - $(date +%s)) / 60)); else echo none; fi)"
EOF
}

d01_sync() { # d01_sync LABEL ALLOW_VANISHED : pull Ubuntu state onto staging docker-01
  vm "$STAGING_IP" "$NEW_HOST" "$1" ALLOW_VANISHED="$2" PROD_IP="$PROD_IP" <<'EOF'
RSH="ssh -i /root/migration_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
UB=root@$PROD_IP
rs() {
  local rc=0
  rsync -aHAX --numeric-ids --delete "${RS_DRY[@]}" --stats -e "$RSH" "$@" >/tmp/docker01-sync.log 2>&1 || rc=$?
  grep -E 'Number of regular files transferred|Total transferred file size' /tmp/docker01-sync.log | sed 's/^/      /' || true
  if [ "$rc" = 24 ] && [ "$ALLOW_VANISHED" = 1 ]; then echo "      (files vanished while copying live data; expected online)"; return 0; fi
  [ "$rc" = 0 ] || { tail -5 /tmp/docker01-sync.log | sed 's/^/      /'; echo "      rsync exit $rc"; }
  return "$rc"
}
echo "    /docker-data"
rs "$UB:/docker-data/" /docker-data/
echo "    /root/homelab-docker"
rs --exclude=/1password/1password-credentials.json --exclude=/jobtracker/ "$UB:/root/homelab-docker/" /root/homelab-docker/
for spec in monitoring/prometheus-data monitoring/loki-data immich/model-cache 1password/data; do
  p=${spec%%/*} v=${spec#*/}
  docker volume inspect "${p}_${v}" >/dev/null 2>&1 \
    || mut docker volume create --label "com.docker.compose.project=$p" --label "com.docker.compose.volume=$v" "${p}_${v}" >/dev/null
done
docker volume inspect portainer_data >/dev/null 2>&1 || mut docker volume create portainer_data >/dev/null
for v in monitoring_prometheus-data monitoring_loki-data immich_model-cache 1password_data portainer_data; do
  echo "    volume $v"
  if [ -d "/var/lib/docker/volumes/$v/_data" ]; then
    rs "$UB:/var/lib/docker/volumes/$v/_data/" "/var/lib/docker/volumes/$v/_data/"
  else
    echo "      [dry-run] would sync into the new volume"
  fi
done
test -L /root/homelab-docker/1password/1password-credentials.json && echo "sops_link=ok" || echo "sops_link=missing"
EOF
}

d01_images() {
  vm "$STAGING_IP" "$NEW_HOST" d01_images PROD_IP="$PROD_IP" <<'EOF'
UB="ssh -i /root/migration_ed25519 -o BatchMode=yes root@$PROD_IP"
failed=0
imgs=$($UB "docker ps --format '{{.Image}}'" </dev/null | sort -u) || { echo "    could not list Ubuntu's images over the migration key"; exit 1; }
[ -n "$imgs" ] || { echo "    Ubuntu reports no running containers to take images from"; echo "images_failed=unknown"; exit 0; }
for img in $imgs; do
  case "${img%%:*}" in jobtracker | prom/node-exporter) continue ;; esac
  docker image inspect "$img" >/dev/null 2>&1 && continue
  echo "    missing on docker-01: $img"
  if [ "$DRY" = 1 ]; then echo "    [dry-run] pull or copy $img"; continue; fi
  if docker pull -q "$img" >/dev/null 2>&1; then echo "      pulled"; continue; fi
  if $UB "docker save '$img'" </dev/null | docker load >/dev/null; then echo "      copied from docker01"; continue; fi
  echo "      FAILED"; failed=$((failed + 1))
done
echo "images_failed=$failed"
EOF
}

d01_prod_generation() { # build #docker-01 and make it the next boot (dry run: build only)
  vm "$STAGING_IP" "$NEW_HOST" d01_prod_generation FLAKE="$1" <<'EOF'
cd /tmp
if [ "$DRY" = 1 ]; then
  nixos-rebuild build --flake "$FLAKE#docker-01" >/tmp/docker01-prod.log 2>&1 || { tail -20 /tmp/docker01-prod.log; exit 1; }
  sys=$(readlink -f /tmp/result)
  echo "    [dry-run] built $sys (boot entry unchanged)"
else
  nixos-rebuild boot --flake "$FLAKE#docker-01" >/tmp/docker01-prod.log 2>&1 || { tail -20 /tmp/docker01-prod.log; exit 1; }
  sys=$(readlink -f /nix/var/nix/profiles/system)
fi
echo "built_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' "$sys/etc/systemd/network/10-vlan99.network" | head -1)"
# etc/nut/upsmon.conf points at the runtime copy in /run/nut (the running system's), so
# read the template in the build's closure: staging's carries the DRY-RUN shutdown command
ups=$(nix-store -qR "$sys" | grep -E -- '-upsmon\.conf$' || true)
echo "built_ups_conf=$(printf '%s\n' "$ups" | grep -c . || true)"
echo "built_ups_dry=$(if [ -n "$ups" ]; then xargs cat <<<"$ups" | grep -c 'DRY-RUN' || true; else echo 0; fi)"
echo "built_host=$(cat "$sys/etc/hostname" 2>/dev/null || true)"
echo "next_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' /nix/var/nix/profiles/system/etc/systemd/network/10-vlan99.network | head -1)"
echo "cur_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' /run/current-system/etc/systemd/network/10-vlan99.network | head -1)"
rm -f /tmp/result
EOF
}

d01_revert_boot() { # d01_revert_boot IP LABEL : next boot back to staging if it points at production
  # Not `nixos-rebuild boot --rollback`: that picks the numerically previous
  # generation, which is an older production build after a second prepare.
  vm "$1" "$NEW_HOST" "$2" <<'EOF'
nxt=/nix/var/nix/profiles/system/etc/systemd/network/10-vlan99.network
if grep -q '^Address=192.168.99.41/' "$nxt"; then staging_next_boot || exit 1; fi
echo "next_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' "$nxt" | head -1)"
EOF
}

ub_facts() {
  ub ub_facts <<'EOF'
echo "containers=$(lines docker ps -q)"
echo "nfs=$(nfs_mounts)"
echo "ts_active=$(systemctl is-active tailscaled || true)"
echo "ts_ip=$(tailscale ip -4 2>/dev/null | head -1 || true)"
s=$(docker exec tautulli sh -c 'k=$(sed -n "s/^api_key *= *//p" /config/config.ini | head -1); curl -s -m 5 "http://127.0.0.1:8181/api/v2?apikey=$k&cmd=get_activity"' 2>/dev/null | jq -r '.response.data.stream_count' 2>/dev/null || true)
echo "plex_streams=${s:-unknown}"
echo "restic=$(docker exec backrest sh -c 'ps aux 2>/dev/null | grep -v grep | grep -c restic || true' 2>/dev/null || echo unknown)"
echo "deploy_list=$(/root/homelab-docker/deploy.sh --list | tr '\n' ' ')"
echo "rollback_key=$(grep -c 'docker-01-cutover rollback' /root/.ssh/authorized_keys 2>/dev/null || true)"
EOF
}

# ---------------------------------------------------------------- status
cmd_status() {
  step status "Where things stand"
  local s102 s106 a41 a49
  if ! { s102=$(vm_state $OLD_VM) && s106=$(vm_state $NEW_VM); }; then bad "pve01 unreachable"; return 1; fi
  say "    VM $OLD_VM (Ubuntu docker01):  $s102"
  say "    VM $NEW_VM (NixOS docker-01):  $s106"
  a41=$(probe $PROD_IP) a49=$(probe $STAGING_IP)
  say "    $PROD_IP answers as: $a41    $STAGING_IP answers as: $a49"
  if [[ $a49 == "$NEW_HOST" ]]; then
    local f
    f=$(d01_facts $STAGING_IP st_d01 2>/dev/null) || true
    say "    docker-01 (staging): running=$(kv cur_ip "$f") next-boot=$(kv next_ip "$f") containers=$(kv containers "$f") tailscale=$(kv ts_active "$f")"
  fi
  if [[ $a41 == "$NEW_HOST" ]]; then
    local f
    f=$(d01_facts $PROD_IP st_d01p 2>/dev/null) || true
    say "    docker-01 (production): containers=$(kv containers "$f") next-boot=$(kv next_ip "$f") tailscale=$(kv ts_active "$f")"
  fi
  if [[ $a41 != "$NEW_HOST" ]]; then
    local u
    u=$(ub_facts 2>/dev/null) || true
    [[ -n $u ]] && say "    Ubuntu docker01: containers=$(kv containers "$u") nfs=$(kv nfs "$u") tailscale=$(kv ts_active "$u") rollback-key=$(kv rollback_key "$u")"
  fi
  [[ -f $LOG_ROOT/stages ]] && say "    last recorded stage: $(tail -1 "$LOG_ROOT/stages")"
  return 0
}

# ---------------------------------------------------------------- preflight
PF_FAIL=()
pf_bad() { bad "$*"; PF_FAIL+=("$*"); }
pf_check() { if [ "$1" = 0 ]; then ok "$2"; else pf_bad "$2"; fi; } # pf_check STATUS MESSAGE

cmd_preflight() {
  step preflight "Preflight (read-only)"
  PF_FAIL=()

  # workstation
  local t missing=""
  for t in ssh rsync jq sops tofu; do command -v "$t" >/dev/null 2>&1 || missing+=" $t"; done
  for t in "$PVE_KEY" "$SSH_KEY" "$SSH_KEY.pub" "$SOPS_AGE_KEY_FILE"; do [ -r "$t" ] || missing+=" $t"; done
  pf_check "$([ -z "$missing" ] && echo 0 || echo 1)" "workstation tools and keys${missing:+ (missing:$missing)}"

  local hm
  hm=$(clock_hm)
  if ((10#$hm >= 2030 && 10#$hm < 2200)) || ((10#$hm >= 230 && 10#$hm < 430)); then
    if ((FORCE_WINDOW)); then warn "inside the vzdump/Backrest window ($hm), --force-window given"; else pf_bad "inside the vzdump (21:00) or Backrest (03:00) window ($hm); use --force-window to override"; fi
  else
    ok "time $hm is outside the vzdump (21:00) and Backrest (03:00) windows"
  fi

  # pve01
  local s102 s106 pv
  if s102=$(vm_state $OLD_VM) && s106=$(vm_state $NEW_VM); then
    pf_check "$([[ $s102 == running* && $(field gpu "$s102") == 1 ]] && echo 0 || echo 1)" "VM $OLD_VM running with the Arc A310 ($s102)"
    pf_check "$([[ $s106 == running* && $(field gpu "$s106") == 0 && $(field onboot "$s106") == 0 ]] && echo 0 || echo 1)" "VM $NEW_VM running in staging config, no GPU, onboot 0 ($s106)"
    pv=$(pve_q pf_pve "echo vzdump=\$(pgrep -c vzdump || true)
      pvesh get /cluster/mapping/pci/$GPU_MAPPING --output-format json >/dev/null 2>&1 && echo mapping=ok || echo mapping=missing
      echo locks=\$(cat /etc/pve/qemu-server/$OLD_VM.conf /etc/pve/qemu-server/$NEW_VM.conf | grep -c '^lock:' || true)
      free -m | awk '/^Mem:/ {print \"avail_mb=\" \$7}'") || pv=""
    pf_check "$([[ $(kv vzdump "$pv") == 0 ]] && echo 0 || echo 1)" "no vzdump running ($(kv vzdump "$pv"))"
    pf_check "$([[ $(kv mapping "$pv") == ok ]] && echo 0 || echo 1)" "PCI mapping $GPU_MAPPING exists"
    pf_check "$([[ $(kv locks "$pv") == 0 ]] && echo 0 || echo 1)" "no Proxmox lock on VM $OLD_VM or $NEW_VM"
    pf_check "$(($(num "$(kv avail_mb "$pv")") >= 8192 ? 0 : 1))" "pve01 has headroom for docker-01 at 16 GiB ($(kv avail_mb "$pv") MiB available before VM $OLD_VM frees 16 GiB)"
  else
    pf_bad "pve01 unreachable at $PVE_ADDR with $PVE_KEY"
  fi

  # staging docker-01
  local f
  if [[ $(probe $STAGING_IP) == "$NEW_HOST" ]] && f=$(d01_facts $STAGING_IP pf_d01); then
    pf_check "$([[ $(kv cur_ip "$f") == "$STAGING_IP" && $(kv live_ips "$f") == "$STAGING_IP/24 " ]] && echo 0 || echo 1)" "docker-01 runs the staging generation on $STAGING_IP (live: $(kv live_ips "$f"))"
    pf_check "$([[ $(kv containers "$f") == 0 ]] && echo 0 || echo 1)" "no containers running on staging docker-01 ($(kv containers "$f"))"
    pf_check "$([[ $(kv docker "$f") == active && $(kv datadir "$f") == /docker-data ]] && echo 0 || echo 1)" "Docker active and /docker-data mounted on docker-01"
    pf_check "$((($(num "$(kv root_free_g "$f")") >= 15 && $(num "$(kv data_free_g "$f")") >= 30) ? 0 : 1))" "docker-01 free space: / $(kv root_free_g "$f")G, /docker-data $(kv data_free_g "$f")G"
    pf_check "$([[ $(kv migration "$f") == "$OLD_HOST" ]] && echo 0 || echo 1)" "docker-01 reaches Ubuntu with the migration key ($(kv migration "$f"))"
    pf_check "$([[ $(kv nfs_port "$f") == open ]] && echo 0 || echo 1)" "docker-01 reaches nas-home NFS (2049)"
    local pm
    pm=$(kv prune_in_min "$f")
    if [[ $pm =~ ^-?[0-9]+$ ]] && ((pm < 90)); then
      if ((FORCE_WINDOW)); then
        warn "docker-01's weekly docker prune runs in $pm min (--force-window given)"
      else
        pf_bad "docker-01's weekly 'docker system prune --all' runs in $pm min and would delete the pre-pulled images mid-cutover; start after it, or use --force-window"
      fi
    else
      ok "docker-01's weekly docker prune is not due within 90 min (next in ${pm:-?} min)"
    fi
    if [[ $(kv next_ip "$f") == "$PROD_IP" ]]; then warn "docker-01's next boot is already production; prepare rebuilds it and rollback reverts it"; fi
  else
    pf_bad "staging docker-01 not answering as $NEW_HOST on $STAGING_IP"
  fi

  # Ubuntu docker01
  local u busy
  if u=$(ub_facts) && [[ -n $(kv containers "$u") ]]; then
    pf_check "$(($(num "$(kv containers "$u")") >= MIN_UBUNTU_CONTAINERS ? 0 : 1))" "Ubuntu docker01 running $(kv containers "$u") containers"
    pf_check "$([[ $(kv nfs "$u") == "$EXPECT_NFS" ]] && echo 0 || echo 1)" "Ubuntu has $(kv nfs "$u")/$EXPECT_NFS NFS volume mounts"
    pf_check "$([[ $(kv ts_active "$u") == active && $(kv ts_ip "$u") == "$TS_IP" ]] && echo 0 || echo 1)" "Ubuntu Tailscale up as $TS_IP (identity to carry over)"
    pf_check "$([[ $(kv deploy_list "$u") == *traefik* ]] && echo 0 || echo 1)" "deploy.sh --list works on Ubuntu"
    busy=""
    [[ $(kv plex_streams "$u") =~ ^[1-9] ]] && busy+=" $(kv plex_streams "$u") Plex stream(s)"
    [[ $(kv restic "$u") =~ ^[1-9] ]] && busy+=" Backrest backup running"
    if [[ -n $busy ]]; then
      if ((ALLOW_BUSY)); then warn "busy:$busy (--allow-busy)"; else pf_bad "busy:$busy; retry later or pass --allow-busy"; fi
    else
      ok "no Plex streams ($(kv plex_streams "$u")) and no Backrest backup running"
    fi
  else
    pf_bad "Ubuntu docker01 unreachable (LAN key or Tailscale SSH)"
  fi

  local g
  g=$(gh_busy)
  if [[ $g == 0 ]]; then ok "no homelab-docker workflow run in progress"; elif [[ $g == unknown ]]; then warn "could not query GitHub Actions (gh)"; else pf_bad "$g homelab-docker workflow run(s) in progress"; fi

  # OpenTofu: state matches reality, and the cutover plan is exactly the GPU attach
  local p
  p=$(tf_plan pf_tf_staging "$LOG_DIR/pf-staging.tfplan" "${TF_STAGING[@]}")
  pf_check "$([[ $p == nochange ]] && echo 0 || echo 1)" "OpenTofu state matches the live VMs (staging plan: $p)"
  p=$(tf_plan pf_tf_prod "$LOG_DIR/pf-prod.tfplan" "${TF_PROD[@]}")
  pf_check "$([[ $p == exact ]] && echo 0 || echo 1)" "cutover plan is exactly one in-place update of VM $NEW_VM ($p)"
  rm -f "$LOG_DIR"/pf-*.tfplan

  if ((${#PF_FAIL[@]})); then
    printf '\n%s  preflight: %d problem(s); nothing was changed.\n' "$(ts)" "${#PF_FAIL[@]}"
    return 1
  fi
  printf '\n%s  preflight passed.\n' "$(ts)"
  return 0
}

# ---------------------------------------------------------------- prepare (no downtime)
PREP_BOOT_CHANGED=0

prepare() {
  step prepare "Prepare (no downtime; Ubuntu keeps serving)"

  say "  rollback access: workstation -> Ubuntu root over the LAN"
  local pub
  pub=$(<"$SSH_KEY.pub")
  [[ $pub =~ ^ssh-(ed25519|rsa)\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] || { bad "unexpected public key format in $SSH_KEY.pub"; return 1; }
  ub ub_rollback_key KEY="$pub" <<'EOF' || { bad "could not install the rollback key on Ubuntu"; return 1; }
line="from=\"192.168.0.0/16,100.64.0.0/10\" ${KEY%% *} $(cut -d' ' -f2 <<<"$KEY") docker-01-cutover rollback"
mkdir -p /root/.ssh && chmod 700 /root/.ssh
if grep -qF "$(cut -d' ' -f2 <<<"$KEY")" /root/.ssh/authorized_keys 2>/dev/null; then
  echo "    already authorized"
elif [ "$DRY" = 1 ]; then
  echo "    [dry-run] append to /root/.ssh/authorized_keys: $line"
else
  printf '%s\n' "$line" >>/root/.ssh/authorized_keys && echo "    authorized"
fi
EOF
  if ((!DRY)); then
    [[ $(ub_lan_hostname) == "$OLD_HOST" ]] || { bad "LAN login to Ubuntu with $SSH_KEY still fails"; return 1; }
    ok "LAN login to Ubuntu root works (rollback no longer depends on Tailscale)"
  fi

  say "  online sync of /docker-data, the checkout and volumes (live data; final pass happens with stacks stopped)"
  local s
  s=$(d01_sync d01_sync_online 1) || { printf '%s\n' "$s"; bad "online sync failed"; return 1; }
  printf '%s\n' "$s" | grep -v '^sops_link='
  [[ $(kv sops_link "$s") == ok ]] || { bad "1password credentials symlink missing after sync"; return 1; }
  ok "online sync done"

  say "  images"
  s=$(d01_images) || { printf '%s\n' "$s"; bad "image check failed"; return 1; }
  printf '%s\n' "$s" | grep -v '^images_failed='
  [[ $(kv images_failed "$s") == 0 ]] || { bad "$(kv images_failed "$s") image(s) could not be fetched"; return 1; }
  ok "every image Ubuntu runs is present on docker-01"

  say "  production generation (#docker-01) as docker-01's next boot"
  local dest=/etc/nixos-flake
  ((DRY)) && dest=/tmp/docker01-cutover-flake
  push_flake "$STAGING_IP" "$dest" || { bad "could not copy the flake to docker-01"; return 1; }
  ((DRY)) || PREP_BOOT_CHANGED=1
  s=$(d01_prod_generation "$dest") || { printf '%s\n' "$s"; bad "building the production generation failed"; return 1; }
  printf '%s\n' "$s" | grep -vE '^[a-z_]+='
  [[ $(kv built_ip "$s") == "$PROD_IP" && $(num "$(kv built_ups_conf "$s")") -ge 1 && $(kv built_ups_dry "$s") == 0 && $(kv built_host "$s") == "$NEW_HOST" ]] \
    || { bad "production generation looks wrong: ip=$(kv built_ip "$s") upsmon_conf=$(kv built_ups_conf "$s") ups_dry=$(kv built_ups_dry "$s") host=$(kv built_host "$s")"; return 1; }
  [[ $(kv cur_ip "$s") == "$STAGING_IP" ]] || { bad "docker-01 is not running staging anymore"; return 1; }
  if ((!DRY)); then
    [[ $(kv next_ip "$s") == "$PROD_IP" ]] || { bad "next boot did not switch to production"; return 1; }
    ok "next boot: production ($PROD_IP, UPS armed); running: staging ($STAGING_IP)"
  else
    ok "production generation builds: $PROD_IP, UPS armed, hostname $NEW_HOST"
  fi
  return 0
}

undo_prepare() { # leave docker-01 safe to reboot if we stop before the downtime
  ((PREP_BOOT_CHANGED)) || return 0
  local s
  if s=$(d01_revert_boot $STAGING_IP undo_prepare) && [[ $(kv next_ip "$s") == "$STAGING_IP" ]]; then
    ok "docker-01's next boot is back to staging"
  else
    warn "could not revert docker-01's next boot to staging; run: ssh root@$STAGING_IP nixos-rebuild boot --rollback"
  fi
}

# ---------------------------------------------------------------- cutover (downtime)
DOWNTIME_START=0

cutover() {
  DOWNTIME_START=$SECONDS
  step c1_stop_ubuntu "Downtime begins: stop every container on Ubuntu docker01"
  local s
  s=$(ub ub_running_list <<<'docker ps --format "{{.Names}}" | sort') || { bad "could not list Ubuntu's containers"; return 1; }
  if ((!DRY)); then printf '%s\n' "$s" >"$RUNNING_LIST_FILE"; fi
  say "    recorded $(grep -c . <<<"$s") running containers -> $RUNNING_LIST_FILE"
  s=$(ub ub_stop <<'EOF'
cd /root/homelab-docker
if running github_runner; then mut docker stop github_runner >/dev/null; fi
for s in $(./deploy.sh --list | tac); do
  [ -f "$s/docker-compose.yaml" ] || continue
  mut docker compose -f "$s/docker-compose.yaml" stop >/dev/null 2>&1 || echo "    warning: compose stop $s returned non-zero"
done
left=$(docker ps -q)
if [ -n "$left" ]; then
  echo "    stopping the rest: $(docker ps --format '{{.Names}}' | tr '\n' ' ')"
  # shellcheck disable=SC2086 # container IDs, split on purpose
  mut docker stop $left >/dev/null
fi
if [ "$DRY" = 0 ]; then
  for i in $(seq 1 30); do [ "$(lines docker ps -q)" = 0 ] && [ "$(nfs_mounts)" = 0 ] && break; sleep 1; done
fi
echo "running_after=$(lines docker ps -q)"
echo "nfs_after=$(nfs_mounts)"
EOF
  ) || { printf '%s\n' "$s"; bad "stopping Ubuntu's containers failed"; return 1; }
  printf '%s\n' "$s" | grep -vE '^[a-z_]+='
  if ((!DRY)); then
    [[ $(kv running_after "$s") == 0 && $(kv nfs_after "$s") == 0 ]] \
      || { bad "Ubuntu still has $(kv running_after "$s") containers / $(kv nfs_after "$s") NFS mounts"; return 1; }
  fi
  ok "Ubuntu quiesced: 0 containers, 0 NFS mounts"

  step c2_final_sync "Final sync (databases are quiescent now)"
  vm $STAGING_IP $NEW_HOST d01_ts_stop <<<'mut systemctl stop tailscaled' >/dev/null || { bad "could not stop tailscaled on staging docker-01"; return 1; }
  # strict (a vanished file means something still writes), except in a dry run, where the data is live
  s=$(d01_sync d01_sync_final "$DRY") || { printf '%s\n' "$s"; bad "final sync failed"; return 1; }
  printf '%s\n' "$s" | grep -v '^sops_link='
  ok "final sync done"

  step c3_tailscale "Carry over the Tailscale identity ($TS_IP)"
  ub ub_ts_stop <<<'mut systemctl stop tailscaled' >/dev/null || { bad "could not stop tailscaled on Ubuntu"; return 1; }
  vm $STAGING_IP $NEW_HOST d01_ts_copy PROD_IP="$PROD_IP" <<'EOF' || { bad "copying the Tailscale state failed"; return 1; }
rsync -aHAX --numeric-ids --delete "${RS_DRY[@]}" -e "ssh -i /root/migration_ed25519 -o BatchMode=yes" "root@$PROD_IP:/var/lib/tailscale/" /var/lib/tailscale/
EOF
  ok "Tailscale state copied (Ubuntu's tailscaled stopped first)"

  # Check the OpenTofu plan before anything else is powered off: if it is wrong,
  # rollback only has to restart Ubuntu's containers and can still revert
  # docker-01's next boot. The plan that is applied is recomputed after
  # VM 106's shutdown (it then also includes the power-on).
  local p
  p=$(tf_plan c5_tf_precheck "$LOG_DIR/c5-pre.tfplan" "${TF_PROD[@]}")
  rm -f "$LOG_DIR/c5-pre.tfplan"
  [[ $p == exact ]] || { bad "unexpected OpenTofu plan ($p), see $LOG_DIR/c5_tf_precheck.plan.txt"; return 1; }

  step c4_park_ubuntu "Shut down Ubuntu VM $OLD_VM"
  pve_do pve_shutdown_old "qm shutdown $OLD_VM --timeout 300 || qm stop $OLD_VM; qm set $OLD_VM --onboot 0" \
    || { bad "VM $OLD_VM did not stop"; return 1; }
  if ((!DRY)); then
    [[ $(vm_state $OLD_VM) == stopped* ]] || { bad "VM $OLD_VM still not stopped"; return 1; }
  fi
  ok "VM $OLD_VM stopped, onboot 0"

  step c5_promote "Promote VM $NEW_VM: Arc A310, 16 GiB, onboot, production generation"
  pve_do pve_shutdown_new "qm shutdown $NEW_VM --timeout 180 || qm stop $NEW_VM" || { bad "VM $NEW_VM did not stop"; return 1; }
  p=$(tf_plan c5_tf_prod "$LOG_DIR/c5.tfplan" "${TF_PROD[@]}")
  [[ $p == exact ]] || { bad "unexpected OpenTofu plan ($p), see $LOG_DIR/c5_tf_prod.plan.txt"; return 1; }
  tf_apply c5_tf_prod "$LOG_DIR/c5.tfplan" || { bad "OpenTofu apply failed, see $LOG_DIR/c5_tf_prod.apply.txt"; return 1; }
  ok "VM $NEW_VM reconfigured and starting"

  step c6_boot "Wait for docker-01 on $PROD_IP"
  if ((DRY)); then
    say "    [dry-run] would wait for $NEW_HOST on $PROD_IP, then check the GPU, Docker and /docker-data"
  else
    wait_for "$NEW_HOST answering on $PROD_IP" 600 10 boot_ready || { bad "docker-01 did not come up on $PROD_IP"; return 1; }
    s=$(d01_boot_facts) || true
    say "    state=$(kv state "$s") gpu=$(kv gpu "$s") render_gid=$(kv render_gid "$s") failed_units=[$(kv failed "$s")]"
    (($(num "$(kv gpu "$s")") >= 1)) || { bad "Arc A310 not bound to i915 on docker-01"; return 1; }
    [[ $(kv render_gid "$s") == 993 ]] || warn "renderD128 group is $(kv render_gid "$s"), expected 993"
    [[ -z $(kv failed "$s") ]] || warn "failed units on docker-01: $(kv failed "$s")"
    if wait_for "Tailscale $TS_IP on docker-01" 120 10 ts_ready; then ok "Tailscale up as $TS_IP"; else warn "Tailscale did not come up as $TS_IP (LAN services are unaffected)"; fi
    ok "docker-01 up on $PROD_IP with the GPU"
  fi

  step c7_deploy "Deploy every stack (deploy.sh --no-pull)"
  s=$(vm $PROD_IP $NEW_HOST d01_deploy PROXY_SUBNET="$PROXY_SUBNET" <<'EOF'
if docker network inspect proxy >/dev/null 2>&1; then
  echo "    proxy network exists: $(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' proxy)"
else
  mut docker network create --subnet "$PROXY_SUBNET" proxy >/dev/null && echo "    created proxy network $PROXY_SUBNET"
fi
if [ "$DRY" = 1 ]; then echo "    [dry-run] bash -l -c '/root/homelab-docker/deploy.sh --no-pull'"; echo "deploy_rc=0"; exit 0; fi
rc=0
for attempt in 1 2; do
  rc=0
  timeout 2400 bash -l -c '/root/homelab-docker/deploy.sh --no-pull' >"/var/log/docker-01-cutover-deploy.$attempt.log" 2>&1 || rc=$?
  [ "$rc" = 0 ] && break
  echo "    deploy attempt $attempt exited $rc:"; tail -8 "/var/log/docker-01-cutover-deploy.$attempt.log" | sed 's/^/      /'
done
echo "deploy_rc=$rc"
EOF
  ) || true
  if ((DRY)) && [[ -z $s ]]; then
    say "    [dry-run] docker-01 is not on $PROD_IP yet, so the deploy step can't be rehearsed remotely"
  else
    printf '%s\n' "$s" | grep -v '^deploy_rc='
    if [[ $(kv deploy_rc "$s") == 0 ]]; then ok "deploy.sh finished"; else warn "deploy.sh exited $(kv deploy_rc "$s") twice (logs: /var/log/docker-01-cutover-deploy.*.log on docker-01)"; fi
  fi

  step c8_runner "Start the GitHub runner (not part of deploy.sh)"
  if vm $PROD_IP $NEW_HOST d01_runner >/dev/null 2>&1 <<'EOF'
cd /root/homelab-docker/github-runner
mut bash -l -c 'op run --env-file=.env.tpl -- docker compose up -d --build' >/tmp/docker01-runner.log 2>&1 || { tail -10 /tmp/docker01-runner.log; exit 1; }
EOF
  then ok "github-runner started"; else ((DRY)) || warn "github-runner did not start (see /tmp/docker01-runner.log on docker-01)"; fi

  step c9_converge "Critical services and every recorded container"
  if ((DRY)); then
    say "    [dry-run] would wait up to 10 min for: $CRITICAL, Connect, HTTPS via Traefik, the tunnel; then report the rest and $EXPECT_NFS NFS mounts"
    return 0
  fi
  EXPECTED=""
  local n
  while read -r n; do [[ -n $n ]] && ! in_list "$n" "$RETIRED" && EXPECTED+="$n "; done <"$RUNNING_LIST_FILE"
  if ! wait_for "critical services" 600 15 critical_ok; then
    say "    last check: $CONVERGE_LAST"
    bad "critical services did not come up"
    return 1
  fi
  ok "critical: $CRITICAL, Connect, HTTPS, tunnel healthy"
  wait_for "every recorded container" 300 15 all_running || true
  if [[ -n $(kv missing "$CONVERGE_LAST") ]]; then warn "not running on docker-01: $(kv missing "$CONVERGE_LAST")"; else ok "all $(wc -w <<<"$EXPECTED") recorded containers running (retired: $RETIRED)"; fi
  if (($(num "$(kv nfs "$CONVERGE_LAST")") >= EXPECT_NFS)) && [[ $(kv nfs_errors "$CONVERGE_LAST") == 0 ]]; then
    ok "$(kv nfs "$CONVERGE_LAST") NFS volume mounts, none erroring in node_exporter"
  else
    warn "NFS: $(kv nfs "$CONVERGE_LAST")/$EXPECT_NFS volume mounts, $(kv nfs_errors "$CONVERGE_LAST") erroring in node_exporter (findmnt -t nfs4 on docker-01)"
  fi
  [[ $(kv lan_nets "$CONVERGE_LAST") == 0 ]] || warn "a Docker network was allocated inside 192.168.0.0/16"
  return 0
}

boot_ready() { [[ $(probe $PROD_IP) == "$NEW_HOST" ]]; }

d01_boot_facts() {
  vm $PROD_IP $NEW_HOST d01_boot_facts <<'EOF'
for i in $(seq 1 30); do s=$(systemctl is-system-running 2>/dev/null || true); case "$s" in running | degraded) break ;; esac; sleep 2; done
echo "state=$s"
echo "failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' | sed 's/ $//')"
echo "gpu=$(lspci -nnk -d 8086:56a6 2>/dev/null | grep -c 'Kernel driver in use: i915' || true)"
echo "render_gid=$(stat -c %g /dev/dri/renderD128 2>/dev/null || echo none)"
echo "ip=$(ip -o -4 addr show scope global | awk '$2 ~ /^en/ {print $4}' | head -1)"
EOF
}

ts_ready() {
  local s
  s=$(vm $PROD_IP $NEW_HOST d01_ts <<<'echo "ts_ip=$(tailscale ip -4 2>/dev/null | head -1 || true)"' 2>/dev/null) || return 1
  [[ $(kv ts_ip "$s") == "$TS_IP" ]]
}

CONVERGE_LAST=""
converge_facts() {
  vm $PROD_IP $NEW_HOST d01_converge EXPECTED="$EXPECTED" CRITICAL="$CRITICAL" PROD_IP="$PROD_IP" <<'EOF'
state() { docker inspect -f '{{.State.Status}}{{if .State.Restarting}}-restarting{{end}}' "$1" 2>/dev/null || echo absent; }
m=""; for n in $EXPECTED; do s=$(state "$n"); [ "$s" = running ] || m="$m $n:$s"; done
c=""; for n in $CRITICAL; do s=$(state "$n"); [ "$s" = running ] || c="$c $n:$s"; done
echo "missing=${m# }"
echo "critical_missing=${c# }"
echo "connect=$(curl -fsS -m 5 http://localhost:7070/heartbeat >/dev/null 2>&1 && echo ok || echo fail)"
echo "https=$(curl -s -o /dev/null -m 10 -w '%{http_code}' --resolve "grafana.calzone.zone:443:$PROD_IP" https://grafana.calzone.zone/api/health 2>/dev/null || true)"
echo "tunnel=$(docker logs cf-tunnel 2>&1 | grep -c 'Registered tunnel connection' || true)"
echo "nfs=$(nfs_mounts)"
echo "nfs_errors=$(curl -s -m 5 localhost:9100/metrics 2>/dev/null | grep '^node_filesystem_device_error' | grep '/var/lib/docker/volumes/' | grep -c ' 1$' || true)"
echo "lan_nets=$(for n in $(docker network ls -q); do docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$n"; done | tr ' ' '\n' | grep -c '^192\.168\.' || true)"
EOF
}

# The hard gate: what you need to operate and fix everything else (secrets, ingress,
# the tunnel, the model connection, sign-in). NFS and the other stacks are reported
# as warnings: one failed stack must not roll back a working cutover.
critical_ok() {
  CONVERGE_LAST=$(converge_facts 2>/dev/null) || return 1
  [[ -z $(kv critical_missing "$CONVERGE_LAST") && $(kv connect "$CONVERGE_LAST") == ok \
    && $(kv https "$CONVERGE_LAST") == 200 && $(num "$(kv tunnel "$CONVERGE_LAST")") -ge 1 ]]
}
all_running() { CONVERGE_LAST=$(converge_facts 2>/dev/null) || return 1; [[ -z $(kv missing "$CONVERGE_LAST") ]]; }

after_cutover() {
  step c10_vzdump "Nightly vzdump: back up VM $NEW_VM, skip the parked VM $OLD_VM"
  if pve_do pve_vzdump_prod "pvesh set /cluster/backup/$VZDUMP_JOB --exclude 101,$OLD_VM"; then ok "vzdump job excludes 101,$OLD_VM"; else warn "could not update vzdump exclusions"; fi
  ((DRY)) && return 0
  step c11_verify "Full verification suite (tests/verify_docker.sh, production)"
  if run_verify_suite >"$LOG_DIR/verify_docker.txt" 2>&1; then
    ok "$(tail -2 "$LOG_DIR/verify_docker.txt" | head -1)"
  else
    grep -E '\[FAIL\]' "$LOG_DIR/verify_docker.txt" | sed 's/^/      /' || true
    warn "verification suite reported failures (full output: $LOG_DIR/verify_docker.txt)"
  fi
}

# ---------------------------------------------------------------- rollback
rollback() { # rollback REASON
  local from_stage=$STAGE
  step rollback "Rollback to Ubuntu VM $OLD_VM ($1)"
  local s102 s106 a41 a49 problems=0 park_note=""
  if ! { s102=$(vm_state $OLD_VM) && s106=$(vm_state $NEW_VM); }; then bad "pve01 unreachable; roll back by hand (runbook section 6)"; return 5; fi
  a41=$(probe $PROD_IP) a49=$(probe $STAGING_IP)
  say "    VM $OLD_VM: $s102 | VM $NEW_VM: $s106 | $PROD_IP=$a41 | $STAGING_IP=$a49"

  # 1. docker-01: release containers, the Tailscale identity and (if set) the production boot entry
  local ip=""
  [[ $a41 == "$NEW_HOST" ]] && ip=$PROD_IP
  [[ -z $ip && $a49 == "$NEW_HOST" ]] && ip=$STAGING_IP
  if [[ -n $ip ]]; then
    local q
    q=$(vm "$ip" $NEW_HOST d01_rb_quiesce <<'EOF'
if running github_runner; then mut docker stop github_runner >/dev/null; fi
left=$(docker ps -q)
# shellcheck disable=SC2086 # container IDs, split on purpose
[ -z "$left" ] || mut docker stop $left >/dev/null
mut systemctl stop tailscaled || true
if [ -d /var/lib/tailscale ]; then mut mv /var/lib/tailscale "/var/lib/tailscale.parked-$(date +%Y%m%d%H%M%S)"; fi
nxt=/nix/var/nix/profiles/system/etc/systemd/network/10-vlan99.network
if grep -q '^Address=192.168.99.41/' "$nxt"; then
  staging_next_boot || echo "    warning: could not make the staging generation the next boot"
fi
echo "next_ip=$(sed -n 's/^Address=\([0-9.]*\).*/\1/p' "$nxt" | head -1)"
echo "running=$(lines docker ps -q)"
EOF
    ) || { warn "could not quiesce docker-01 at $ip"; park_note=1; }
    say "    docker-01 quiesced: running=$(kv running "$q") next-boot=$(kv next_ip "$q")"
    if ((!DRY)) && [[ $(kv next_ip "$q") == "$PROD_IP" ]]; then park_note=1; fi
  elif [[ $s106 == running* ]]; then
    warn "docker-01 is running but not answering; force-stopping it"
    park_note=1
  elif [[ $from_stage == c5_promote || $from_stage == c6_boot ]]; then
    park_note=1 # stopped with the production generation as its next boot
  fi

  # 2. VM 106 off if it holds the address or the GPU
  if [[ $s106 == running* ]] && { [[ $(field gpu "$s106") == 1 ]] || [[ $ip == "$PROD_IP" ]] || [[ -z $ip ]]; }; then
    pve_do pve_rb_stop_new "qm shutdown $NEW_VM --timeout 180 || qm stop $NEW_VM" || { bad "could not stop VM $NEW_VM"; return 5; }
    ok "VM $NEW_VM stopped"
  fi
  if [[ $(field onboot "$s106") == 1 ]]; then pve_do pve_rb_onboot_new "qm set $NEW_VM --onboot 0" || warn "could not clear onboot on VM $NEW_VM"; fi

  # 3. VM 102 back
  if [[ $s102 == stopped* ]]; then
    pve_do pve_rb_start_old "qm set $OLD_VM --onboot 1 && qm start $OLD_VM" || { bad "could not start VM $OLD_VM"; return 5; }
    if ((!DRY)); then
      wait_for "Ubuntu docker01 answering" 600 10 ubuntu_ready || { bad "Ubuntu did not come back; check VM $OLD_VM's console"; return 5; }
    fi
    ok "VM $OLD_VM started"
  elif [[ $(field onboot "$s102") != 1 ]]; then
    pve_do pve_rb_onboot_old "qm set $OLD_VM --onboot 1" || warn "could not set onboot on VM $OLD_VM"
  fi

  # 4. Ubuntu: Tailscale and every container that ran before the cutover
  if ((DRY)) && [[ $s102 == stopped* ]]; then
    say "    [dry-run] would restore Ubuntu's containers once VM $OLD_VM is up (it is off now, so this can't be rehearsed)"
    return 0
  fi
  local list=""
  [[ -s $RUNNING_LIST_FILE ]] && list=$(tr '\n' ' ' <"$RUNNING_LIST_FILE")
  local r
  r=$(ub ub_restore RUNNING_LIST="$list" <<'EOF'
systemctl is-active --quiet tailscaled || mut systemctl start tailscaled
cd /root/homelab-docker
for s in $(./deploy.sh --list); do
  [ -f "$s/docker-compose.yaml" ] || continue
  mut docker compose -f "$s/docker-compose.yaml" start >/dev/null 2>&1 || true
done
[ -n "$RUNNING_LIST" ] || RUNNING_LIST="github_runner node-exporter jobtracker"
for n in $RUNNING_LIST; do
  running "$n" && continue
  docker inspect "$n" >/dev/null 2>&1 || { echo "    not present on Ubuntu: $n"; continue; }
  mut docker start "$n" >/dev/null 2>&1 || echo "    warning: could not start $n"
done
want=$(wc -w <<<"$RUNNING_LIST" | tr -d ' ')
if [ "$DRY" = 0 ]; then
  for i in $(seq 1 60); do [ "$(lines docker ps -q)" -ge "$want" ] && [ "$(nfs_mounts)" -ge 10 ] && break; sleep 5; done
fi
echo "containers=$(lines docker ps -q)"
echo "want=$want"
echo "nfs=$(nfs_mounts)"
echo "ts=$(systemctl is-active tailscaled || true)"
EOF
  ) || { bad "restoring Ubuntu's containers failed"; return 5; }
  printf '%s\n' "$r" | grep -vE '^[a-z_]+='
  if ((!DRY)); then
    if (($(num "$(kv containers "$r")") >= $(num "$(kv want "$r")") && $(num "$(kv nfs "$r")") >= EXPECT_NFS)); then
      ok "Ubuntu serving again: $(kv containers "$r") containers, $(kv nfs "$r") NFS mounts, tailscaled $(kv ts "$r")"
    else
      warn "Ubuntu has $(kv containers "$r")/$(kv want "$r") containers and $(kv nfs "$r") NFS mounts"
      problems=1
    fi
  fi

  # 5. OpenTofu: VM 106 parked (no GPU, onboot 0) or, if it is still up as staging, back to staging
  local vars=("${TF_PARKED[@]}") p
  s106=$(vm_state $NEW_VM) || true
  [[ $s106 == running* && $(field gpu "$s106") == 0 ]] && vars=("${TF_STAGING[@]}")
  p=$(tf_plan rb_tf "$LOG_DIR/rb.tfplan" "${vars[@]}")
  case $p in
    nochange) ok "OpenTofu already matches" ;;
    exact) if tf_apply rb_tf "$LOG_DIR/rb.tfplan"; then ok "OpenTofu reconciled VM $NEW_VM"; else warn "OpenTofu reconcile failed (see $LOG_DIR); VM $NEW_VM is already off with onboot 0"; fi ;;
    *) warn "unexpected OpenTofu plan during rollback, not applied (see $LOG_DIR/rb_tf.plan.txt)" ;;
  esac
  rm -f "$LOG_DIR/rb.tfplan"
  pve_do pve_vzdump_staging "pvesh set /cluster/backup/$VZDUMP_JOB --exclude 101,$NEW_VM" || warn "could not restore vzdump exclusions"

  if [[ -n $park_note ]]; then
    warn "VM $NEW_VM is parked (off, onboot 0) but its next boot may still be the production generation (192.168.99.41) with docker01's Tailscale identity. Do not start it with its network link up while Ubuntu runs; un-park it with docs/docker-01-cutover-plan.md section 6E (link_down + qm guest exec)"
  fi
  if ((problems)); then return 5; fi
  ok "rollback complete: production is on Ubuntu VM $OLD_VM"
  return 0
}
ubuntu_ready() { local u; u=$(ub ub_ready <<<'echo up' 2>/dev/null) && [[ $u == up ]]; }

# ---------------------------------------------------------------- main
if [[ $MODE == lib ]]; then return 0; fi
on_interrupt() {
  trap - INT TERM
  printf '\n%s  INTERRUPTED during stage %s. Nothing is rolled back automatically.\n' "$(ts)" "$STAGE"
  printf '         Inspect:  %s status\n         Undo:     %s rollback\n' "$0" "$0"
  exit 130
}
trap on_interrupt INT TERM

summary() {
  echo
  if ((${#WARNINGS[@]})); then
    say "warnings:"
    printf '         - %s\n' "${WARNINGS[@]}"
  fi
  say "log: $LOG_DIR/output.log"
}

case $MODE in
  status) cmd_status ;;
  preflight) cmd_preflight || exit 1 ;;
  rollback)
    ((DRY)) || ask "Roll production back to Ubuntu VM $OLD_VM? Type 'rollback' to proceed: " rollback || { say "not confirmed"; exit 1; }
    rc=0
    rollback "requested" || rc=$?
    summary
    exit "$rc"
    ;;
  run)
    ((DRY)) && say "DRY RUN: every check and remote script runs for real; nothing is changed."
    cmd_preflight || exit 1
    if ! prepare; then
      undo_prepare
      summary
      say "stopped before any downtime; Ubuntu docker01 is untouched."
      exit 1
    fi
    if ((!DRY)) && ! ask $'\nReady. The next step takes docker01 down for ~10-15 minutes.\nType \'cutover\' to proceed: ' cutover; then
      undo_prepare
      say "not confirmed; stopped before any downtime."
      exit 1
    fi
    if cutover; then
      after_cutover
      ((DRY)) || say "downtime: $(((SECONDS - DOWNTIME_START) / 60))m$(((SECONDS - DOWNTIME_START) % 60))s"
      summary
      if ((DRY)); then say "dry run finished"; exit 0; fi
      say "cutover complete: docker-01 is production. Manual checks: docs/docker-01-cutover-plan.md section 7."
      say "to undo: $0 rollback"
      ((${#WARNINGS[@]})) && exit 3
      exit 0
    fi
    bad "cutover failed during stage $STAGE"
    if ((DRY)); then summary; exit 4; fi
    rc=0
    rollback "automatic, $STAGE failed" || rc=$?
    summary
    if ((rc == 0)); then exit 4; fi
    exit 5
    ;;
esac
