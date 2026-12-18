#!/usr/bin/env bash
# Live, no-downtime tests of scripts/docker-01-cutover.sh against the real hosts.
#
# Sources the script as a library (CUTOVER_LIB=1) and runs its real functions and
# remote script bodies. Ubuntu docker01 (production) is only read. Staging docker-01
# runs bodies whose effects are no-ops there (nothing runs on it), plus, on request:
#   --prepare   the real prepare steps minus the Ubuntu key install: online sync,
#               images, flake push, production generation as next boot, then the
#               generation-exact revert to staging (twice, as after a retried prepare)
#   --vm-cycle  shut VM 106 (staging) down, check the OpenTofu plans the cutover and
#               the rollback compute in that state, start it again as staging
#
# Usage: tests/cutover_live.sh [--prepare] [--vm-cycle]
# shellcheck disable=SC2016,SC2034  # check() takes single-quoted conditions and evals them later
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash; do [ -x "$b" ] && exec "$b" "$0" "$@"; done
  echo "bash >= 4 is required" >&2
  exit 2
fi
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/scripts/docker-01-cutover.sh
DO_PREPARE=0 DO_CYCLE=0
for a in "$@"; do
  case $a in
    --prepare) DO_PREPARE=1 ;;
    --vm-cycle) DO_CYCLE=1 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

LOG_ROOT=${LOG_ROOT:-$(mktemp -d /tmp/cutover-live.XXXXXX)}
DRY=1
CUTOVER_LIB=1
# shellcheck source=/dev/null
source "$SCRIPT"
set +e # the library enables errexit; every test checks its own results

PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$*"; }
check() { if eval "$1"; then pass "$2"; else fail "$2  ($1)"; fi; } # check 'CONDITION' DESCRIPTION
show() { printf '%s\n' "$1" | sed 's/^/         | /'; }

# the heredoc body whose opening line contains PATTERN
body() { awk -v pat="$1" 'go && $0 == "EOF" { exit } go { print } !go && index($0, pat) && index($0, "<<'"'"'EOF'"'"'") { go = 1 }' "$SCRIPT"; }
on_staging() { _script "$NEW_HOST" "$@" | "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$STAGING_IP" bash -s; }
on_ubuntu() { _script "$OLD_HOST" "$@" | "${SSH_BASE[@]}" "root@$TS_IP" bash -s; } # Tailscale SSH

echo "== live tests (logs: $LOG_ROOT)"

# ------------------------------------------------------------------ transport
DRY=1
out=$(printf 'cat >/dev/null\necho after=1\n' | on_staging)
check '[[ $(kv after "$out") == 1 ]]' "a command reading stdin cannot swallow the rest of a remote script"
out=$(printf 'echo ran\n' | _script nothere | "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$STAGING_IP" bash -s 2>&1)
check '[[ $out == *"refusing to run on docker-01"* && $out != *ran* ]]' "remote scripts refuse to run on the wrong host"
out=$(printf 'echo "a=1"\necho "b=$(\n' | _script "$NEW_HOST" | "${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$SSH_KEY" "root@$STAGING_IP" bash -s 2>&1)
check '[[ $out != *"a=1"* ]]' "a truncated remote script runs nothing"

# ------------------------------------------------------------------ staging facts
f=$(d01_facts "$STAGING_IP" live_facts)
for k in cur_ip next_ip live_ips containers docker datadir root_free_g data_free_g ts_active ts_state migration nfs_port flake prune_in_min; do
  [[ -n $(sed -n "s/^$k=//p" <<<"$f") || $k == flake ]] || fail "d01_facts reports $k"
done
check '[[ $(kv cur_ip "$f") == "$STAGING_IP" && $(kv nfs_port "$f") == open && $(kv migration "$f") == "$OLD_HOST" && $(kv prune_in_min "$f") =~ ^-?[0-9]+$ ]]' \
  "d01_facts on staging: staging generation, NFS open, migration key, prune timer"
STAGING_IDLE=0
[[ $(kv containers "$f") == 0 && $(kv next_ip "$f") == "$STAGING_IP" ]] && STAGING_IDLE=1

# ------------------------------------------------------------------ the downtime gates, against production as it runs today
names=$(printf 'docker ps --format "{{.Names}}" | sort\n' | on_ubuntu)
EXPECTED=""
while read -r n; do [[ -n $n ]] && ! in_list "$n" "$RETIRED" && EXPECTED+="$n "; done <<<"$names"
converge_facts() { body "d01_converge" | on_ubuntu EXPECTED="$EXPECTED" CRITICAL="$CRITICAL" PROD_IP="$PROD_IP"; }
if critical_ok; then pass "critical-services gate passes on healthy production ($(wc -w <<<"$CRITICAL" | tr -d ' ') containers, Connect, HTTPS, tunnel)"; else fail "critical-services gate on healthy production"; show "$CONVERGE_LAST"; fi
if all_running; then pass "every-container check passes on production ($(wc -w <<<"$EXPECTED" | tr -d ' ') expected)"; else fail "every-container check"; show "$CONVERGE_LAST"; fi
check '[[ $(kv lan_nets "$CONVERGE_LAST") == 0 ]]' "no Docker network inside 192.168.0.0/16 on production"
bf=$(body "d01_boot_facts" | on_ubuntu)
check '[[ $(kv gpu "$bf") == 1 && $(kv render_gid "$bf") =~ ^[0-9]+$ && $(kv state "$bf") =~ ^(running|degraded)$ ]]' \
  "boot-facts body finds the A310 on i915 (gpu=$(kv gpu "$bf") render_gid=$(kv render_gid "$bf") state=$(kv state "$bf"))"

# ------------------------------------------------------------------ cutover and rollback bodies
DRY=1
r=$(body "ub ub_restore" | on_ubuntu RUNNING_LIST="$(tr '\n' ' ' <<<"$names")")
check '[[ $(kv containers "$r") == $(kv want "$r") && $(kv nfs "$r") == "$EXPECT_NFS" && $(kv ts "$r") == active ]]' \
  "restore body (dry, Ubuntu): containers=$(kv containers "$r") want=$(kv want "$r") nfs=$(kv nfs "$r")"
s=$(body "ub ub_stop" | on_ubuntu)
check '[[ $(kv running_after "$s") =~ ^[0-9]+$ && $(kv nfs_after "$s") =~ ^[0-9]+$ ]]' "stop body (dry, Ubuntu) reports its gate values"
if ((STAGING_IDLE)); then
  DRY=0 # nothing runs on staging, so the real stop is a no-op there
  s=$(body "ub ub_stop" | on_staging)
  check '[[ $(kv running_after "$s") == 0 && $(kv nfs_after "$s") == 0 ]]' "stop body (real, idle staging): compose stop over every stack, gate reads 0/0"
  DRY=1
else
  fail "staging is not idle (containers or next boot); skipped the real stop body"
fi
q=$(body "d01_rb_quiesce" | on_staging)
check '[[ $(kv next_ip "$q") == "$STAGING_IP" && $(kv running "$q") == 0 ]]' "rollback quiesce body (dry, staging)"
d=$(body "d01_deploy" | on_staging PROXY_SUBNET="$PROXY_SUBNET")
check '[[ $(kv deploy_rc "$d") == 0 ]]' "deploy body (dry, staging)"

# ------------------------------------------------------------------ rollback key: the exact line, on a real sshd, with a throwaway key
tmp=$(mktemp -d)
ssh-keygen -q -t ed25519 -N '' -C live-test -f "$tmp/k"
pub=$(<"$tmp/k.pub")
had=$(printf 'test -e /root/.ssh/authorized_keys && echo yes || echo no\n' | on_staging)
DRY=0
k1=$(body "ub ub_rollback_key" | on_staging KEY="$pub")
k2=$(body "ub ub_rollback_key" | on_staging KEY="$pub")
login=$("${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$tmp/k" "root@$STAGING_IP" hostname 2>/dev/null)
line=$(printf 'grep -F "%s" /root/.ssh/authorized_keys\n' "$(cut -d' ' -f2 <<<"$pub")" | on_staging)
printf 'grep -vF "%s" /root/.ssh/authorized_keys >/root/.ssh/ak.tmp || true; mv /root/.ssh/ak.tmp /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; [ "%s" = yes ] || [ -s /root/.ssh/authorized_keys ] || rm -f /root/.ssh/authorized_keys\n' \
  "$(cut -d' ' -f2 <<<"$pub")" "$had" | on_staging
gone=$("${SSH_BASE[@]}" -o IdentitiesOnly=yes -i "$tmp/k" "root@$STAGING_IP" hostname 2>/dev/null)
DRY=1
rm -rf "$tmp"
check '[[ $k1 == *authorized* && $k2 == *"already authorized"* ]]' "rollback key body installs once, then is idempotent"
check '[[ $line == "from=\"192.168.0.0/16,100.64.0.0/10\" ssh-ed25519 "*" docker-01-cutover rollback" ]]' "authorized_keys line has the from= restriction"
check '[[ $login == "$NEW_HOST" ]]' "a real sshd accepts the line from this workstation (through the subnet router)"
check '[[ -z $gone ]]' "throwaway key removed again"

# ------------------------------------------------------------------ --prepare
if ((DO_PREPARE)); then
  if ((!STAGING_IDLE)); then
    fail "--prepare skipped: staging not idle"
  else
    DRY=0
    s=$(d01_sync live_sync_online 1)
    check '[[ $(kv sops_link "$s") == ok ]]' "online sync (real) keeps the sops credentials symlink"
    s=$(d01_images)
    check '[[ $(kv images_failed "$s") == 0 ]]' "images (real): nothing missing or all fetched"
    if push_flake "$STAGING_IP" /etc/nixos-flake; then pass "flake pushed to /etc/nixos-flake"; else fail "flake push"; fi
    for round in 1 2; do
      g=$(d01_prod_generation /etc/nixos-flake)
      check '[[ $(kv built_ip "$g") == "$PROD_IP" && $(kv built_ups_conf "$g") -ge 1 && $(kv built_ups_dry "$g") == 0 && $(kv built_host "$g") == "$NEW_HOST" && $(kv next_ip "$g") == "$PROD_IP" && $(kv cur_ip "$g") == "$STAGING_IP" ]]' \
        "round $round: production generation is the next boot (ip=$(kv built_ip "$g") ups_dry=$(kv built_ups_dry "$g") next=$(kv next_ip "$g"))"
      v=$(d01_revert_boot "$STAGING_IP" "live_revert_$round")
      check '[[ $(kv next_ip "$v") == "$STAGING_IP" ]]' "round $round: generation-exact revert puts staging back as the next boot"
    done
    b=$(printf '%s\n' 'cur=$(readlink -f /run/current-system); prof=$(readlink -f /nix/var/nix/profiles/system)' \
      'def=$(sed -n "s/^default //p" /boot/loader/loader.conf)' \
      'echo "profile_is_running=$([ "$cur" = "$prof" ] && echo yes || echo no)"' \
      'echo "loader_default_runs=$(grep -q "init=$cur/init" "/boot/loader/entries/$def" 2>/dev/null && echo yes || echo no)"' \
      'echo "generations=$(ls -d /nix/var/nix/profiles/system-*-link | wc -l)"' | on_staging)
    check '[[ $(kv profile_is_running "$b") == yes && $(kv loader_default_runs "$b") == yes ]]' \
      "system profile and boot loader default both point at the running staging system ($(kv generations "$b") generations)"
    DRY=1
  fi
fi

# ------------------------------------------------------------------ --vm-cycle
if ((DO_CYCLE)); then
  f=$(d01_facts "$STAGING_IP" live_precycle)
  if [[ $(kv next_ip "$f") != "$STAGING_IP" || $(kv containers "$f") != 0 ]]; then
    fail "--vm-cycle skipped: VM 106's next boot is not staging (or containers run)"
  else
    DRY=0
    pve_do live_stop_106 "qm shutdown $NEW_VM --timeout 180 || qm stop $NEW_VM"
    st=$(vm_state "$NEW_VM")
    check '[[ $st == stopped* ]]' "VM $NEW_VM shut down ($st)"
    p=$(tf_plan live_prod "$LOG_DIR/live-prod.tfplan" "${TF_PROD[@]}")
    check '[[ $p == exact ]]' "cutover plan with VM $NEW_VM off is exactly one in-place update ($p)"
    grep -E '^\s+[~+-] (started|on_boot|hostpci|dedicated)|^\s+[~+-] (hostpci|startup) \{' "$LOG_DIR/live_prod.plan.txt" | sed 's/^/         | /'
    p=$(tf_plan live_parked "$LOG_DIR/live-parked.tfplan" "${TF_PARKED[@]}")
    check '[[ $p == nochange || $p == exact ]]' "rollback's parked plan is applicable ($p)"
    rm -f "$LOG_DIR"/live-*.tfplan
    pve_do live_start_106 "qm start $NEW_VM"
    if wait_for "docker-01 back on $STAGING_IP" 300 10 eval '[[ $(probe "$STAGING_IP") == "$NEW_HOST" ]]'; then pass "VM $NEW_VM back as staging"; else fail "VM $NEW_VM did not come back on $STAGING_IP"; fi
    p=$(tf_plan live_staging "$LOG_DIR/live-staging.tfplan" "${TF_STAGING[@]}")
    rm -f "$LOG_DIR/live-staging.tfplan"
    check '[[ $p == nochange ]]' "OpenTofu matches again after the cycle ($p)"
    DRY=1
  fi
fi

echo
echo "live: $PASS passed, $FAIL failed"
((FAIL == 0))
