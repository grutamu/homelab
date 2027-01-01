#!/usr/bin/env bash
# shellcheck disable=SC2016 # Remote SSH payloads intentionally expand on the target host.
set -euo pipefail

# Verification suite for the bare-metal NixOS RTX 3090 box (gpu-host).
# Verifies OS/boot (bare metal, dual-boot ESP untouched), NVIDIA driver and
# power limit, Docker GPU passthrough via CDI, exporters, Tailscale identity,
# user services, syslog forwarding, and the Discord alert secret.
#
# Read-only apart from one throwaway `docker run --rm` for the GPU check.
#
# Usage: make test-gpu-host

GPU_HOST_IP="${GPU_HOST_IP:-100.123.167.70}"
TAILSCALE_IP="${TAILSCALE_IP:-100.123.167.70}"
DOCKER_HOST_IP="${DOCKER_HOST_IP:-192.168.99.41}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/truenas}"
# Ubuntu's key, restored at install time (sops-nix decrypts with it).
EXPECTED_HOSTKEY_FP="${EXPECTED_HOSTKEY_FP:-SHA256:9F3PorKZiqggSbKbRyJN4FQ3Tr3vDQplXIUctMozntQ}"
POWER_LIMIT_W="${POWER_LIMIT_W:-290}"
# Any small CUDA-free image with a shell; nvidia-smi is injected by CDI.
GPU_TEST_IMAGE="${GPU_TEST_IMAGE:-busybox:1.37.0}"

# Tailscale SSH: gpu-host has never had authorized_keys-based root login.
SSH_G=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "root@${GPU_HOST_IP}")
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

t_os() {
  [[ $(hostname) == gpu-host ]]
  grep -q '^ID=nixos' /etc/os-release
  ip -4 route show default | grep -q 'dev en'
  getent hosts cloudflare.com >/dev/null
  # Bare metal: no serial console on the kernel command line, no guest agent.
  ! grep -q 'console=ttyS0' /proc/cmdline
  ! systemctl is-enabled --quiet qemu-guest-agent.service 2>/dev/null
}

t_disks() {
  # Root on the Micron; the Samsung (Windows) still carries its own ESP and
  # is not mounted.
  local root_disk
  root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
  lsblk -dno MODEL "/dev/$root_disk" | grep -q 'Micron'
  findmnt -n /boot >/dev/null
  local win
  win=$(lsblk -dno NAME,MODEL | awk '/990 PRO/ {print $1}')
  [[ -n $win ]]
  lsblk -no PARTLABEL "/dev/$win" | grep -q 'EFI system partition'
  ! lsblk -no MOUNTPOINTS "/dev/$win" | grep -q '/'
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

t_nvidia() {
  grep -q 'Open Kernel Module' /proc/driver/nvidia/version
  systemctl is-active --quiet nvidia-persistenced.service
  nvidia-smi --query-gpu=name --format=csv,noheader | grep -q 'RTX 3090'
  local limit
  limit=$(nvidia-smi --query-gpu=power.limit --format=csv,noheader,nounits | cut -d. -f1)
  [[ $limit == "$POWER_LIMIT_W" ]]
}

t_docker_gpu() {
  systemctl is-active --quiet docker.service
  [[ $(docker info --format '{{.Driver}}') == overlay2 ]]
  [[ $(docker info --format '{{.LoggingDriver}}') == json-file ]]
  test -s /var/run/cdi/nvidia-container-toolkit.json
  # `--gpus all` is the same request compose's `driver: nvidia` makes; on
  # NixOS it only works through CDI (nvidia-cdi-hook on dockerd's PATH).
  docker run --rm --gpus all "$GPU_TEST_IMAGE" nvidia-smi -L | grep -q 'RTX 3090'
}

t_tailscale() {
  systemctl is-active --quiet tailscaled.service
  local st prefs
  st=$(tailscale status --json)
  [[ $(jq -r '.BackendState' <<<"$st") == Running ]]
  jq -e --arg ip "$TAILSCALE_IP" '.Self.TailscaleIPs | index($ip)' <<<"$st" >/dev/null
  prefs=$(tailscale debug prefs)
  jq -e '.RunSSH == true' <<<"$prefs" >/dev/null
}

t_exporters() {
  systemctl is-active --quiet prometheus-node-exporter.service
  systemctl is-active --quiet prometheus-nvidia-gpu-exporter.service
  # Not pipes: grep -q stops at the first match, which fails curl under pipefail.
  m9100=$(curl -fsS --max-time 5 http://127.0.0.1:9100/metrics)
  grep -q '^node_uname_info{' <<< "$m9100"
  m9835=$(curl -fsS --max-time 10 http://127.0.0.1:9835/metrics)
  grep -q '^nvidia_smi_memory_used_bytes{' <<< "$m9835"
  systemctl is-active --quiet syslog.service
  logger -t gpu-host-verify "verify_gpu_host"
}

t_user_services() {
  [[ $(id -u zbardwell) == 1000 ]]
  id -nG zbardwell | tr ' ' '\n' | grep -qx docker
  test -f /var/lib/systemd/linger/zbardwell
  test -e /lib64/ld-linux-x86-64.so.2
  command -v node >/dev/null
  command -v rg >/dev/null
  command -v fd >/dev/null
  command -v gh >/dev/null
  runuser -l zbardwell -c 'printf "%s\n" "$PATH"' | tr ':' '\n' | grep -qx /home/zbardwell/.local/bin
  XDG_RUNTIME_DIR=/run/user/1000 runuser -u zbardwell -- systemctl --user is-active --quiet t3code.service
  test -d /home/zbardwell/club-3090/.git
}

t_alerts() {
  test -s /run/secrets/discord_webhook_url
  command -v homelab-notify >/dev/null
}

# Lists the vaults, so it also fails if the service account can see more than one.
t_onepassword() {
  [[ $(stat -c '%U %a' "$(readlink -f /run/secrets/op_service_account_token)") == "zbardwell 400" ]]
  [[ $(runuser -l zbardwell -c 'op vault list --format json' | jq -r '.[].name') == docker ]]
}
EOF

PRELUDE=$(printf 'TAILSCALE_IP=%q\nEXPECTED_HOSTKEY_FP=%q\nPOWER_LIMIT_W=%q\nGPU_TEST_IMAGE=%q\n' \
  "$TAILSCALE_IP" "$EXPECTED_HOSTKEY_FP" "$POWER_LIMIT_W" "$GPU_TEST_IMAGE")

remote() {
  local fn="$1"
  {
    printf '%s\n%s\n%s\n' "$PRELUDE" "$LIB" "$fn"
  } | "${SSH_G[@]}" bash -s
}

echo "Verifying gpu-host (IP=$GPU_HOST_IP)"
echo "=== 1. OS, disks, host key ==="
run_test "NixOS, hostname gpu-host, DHCP default route, DNS, no serial console/guest agent" remote t_os
run_test "Root on the Micron; Windows 990 PRO ESP present and unmounted" remote t_disks
run_test "SSH ed25519 host key is the restored Ubuntu key ($EXPECTED_HOSTKEY_FP)" remote t_hostkey
run_test "Zero failed systemd units" remote t_failed_units

echo "=== 2. GPU, Docker, Tailscale ==="
run_test "NVIDIA open module, persistenced, RTX 3090 at ${POWER_LIMIT_W} W" remote t_nvidia
run_test "Docker (overlay2, json-file) runs --gpus all via CDI" remote t_docker_gpu
run_test "tailscaled healthy ($TAILSCALE_IP, --ssh)" remote t_tailscale

echo "=== 3. Monitoring, user services, alerts ==="
run_test "node_exporter (:9100), nvidia_gpu_exporter (:9835), rsyslog forwarding" remote t_exporters
run_test "zbardwell UID 1000, linger, nix-ld, t3code running, club-3090 restored" remote t_user_services
run_test "Discord webhook secret decrypted" remote t_alerts
run_test "op reaches the 1Password docker vault, and only that one, as zbardwell" remote t_onepassword
run_test "docker-01 can scrape gpu-host exporters over Tailscale" \
  "${SSH_DOCKER[@]}" "curl -fsS --max-time 5 http://${TAILSCALE_IP}:9100/metrics >/dev/null && curl -fsS --max-time 10 http://${TAILSCALE_IP}:9835/metrics | grep -q '^nvidia_smi_'"

echo
printf 'Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
((FAIL_COUNT == 0))
