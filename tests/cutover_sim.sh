#!/usr/bin/env bash
# Fault-injection simulation of scripts/docker-01-cutover.sh.
#
# Runs the real script against tests/cutover_shim.sh (a model of pve01, Ubuntu
# docker01 and NixOS docker-01) in every scenario below: the happy path, a
# failure at each stage, rollback from each resulting state, dry runs and the
# preflight refusals. After each run it checks the exit code, the end state and
# that no safety invariant was ever violated (IP conflict on .41, a Tailscale
# identity live twice, stacks on both hosts, a "final" sync of live data).
#
# Usage: tests/cutover_sim.sh [scenario-name-substring]
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/scripts/docker-01-cutover.sh
FILTER=${1:-}
PASS=0 FAIL=0
FAILED=()
WORK=$(mktemp -d /tmp/cutover-sim.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

new_world() { # new_world DIR [key=value overrides...]
  local dir=$1 kv
  shift
  mkdir -p "$dir/logs"
  cat >"$dir/world" <<'EOF'
v102=running
v102_onboot=1
v106=running
v106_cfg=staging
v106_onboot=0
d01_cur=staging
d01_next=staging
d01_ts=running
d01_tsstate=own
d01_ctr=0
d01_runner=0
d01_hang=0
ub_ctr=62
ub_nfs=10
ub_ts=active
ub_key=0
vzdump=101,106
synced_final=0
EOF
  for kv in "$@"; do sed -i '' "/^${kv%%=*}=/d" "$dir/world"; echo "$kv" >>"$dir/world"; done
  {
    printf '%s\n' onepassword-connect-api onepassword-connect-sync traefik cf-tunnel cliproxyapi \
      pocket-id-pocket-id-1 github_runner jobtracker node-exporter
    for i in $(seq 1 53); do echo "app$i"; done
  } >"$dir/ubuntu-names.txt"
  : >"$dir/actions"
  : >"$dir/violations"
  for f in pve01 truenas truenas.pub age.txt; do echo x >"$dir/$f"; done
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILW6Zl8644IY3txmbCo4b4WizlrfoXYTtx7XguCDy8Rf claude-truenas" >"$dir/truenas.pub"
}

# sim DIR MODE [args...]  (env: SIM_FAULTS, SIM_CLOCK, SIM_GH, SIM_VERIFY_FAILS)
sim() {
  local dir=$1
  shift
  env CUTOVER_SHIM="$ROOT/tests/cutover_shim.sh" SIM_DIR="$dir" LOG_ROOT="$dir/logs" \
    PVE_KEY="$dir/pve01" SSH_KEY="$dir/truenas" SOPS_AGE_KEY_FILE="$dir/age.txt" \
    SIM_FAULTS="${SIM_FAULTS:-}" SIM_CLOCK="${SIM_CLOCK:-1330}" SIM_GH="${SIM_GH:-0}" SIM_VERIFY_FAILS="${SIM_VERIFY_FAILS:-0}" \
    SIM_PRUNE_MIN="${SIM_PRUNE_MIN:-600}" \
    "$SCRIPT" "$@" >"$dir/out.txt" 2>&1 </dev/null
}

# ---------------------------------------------------------------- assertions
CASE_ERRS=()
w() { sed -n "s/^$2=//p" "$1/world" | tail -1; }
expect_rc() { [[ $2 == "$3" ]] || CASE_ERRS+=("exit code $2, expected $3"); } # expect_rc DIR got want
expect() { local got; got=$(w "$1" "$2"); [[ $got == "$3" ]] || CASE_ERRS+=("$2=$got, expected $3"); }
expect_clean() { [[ ! -s $1/violations ]] || CASE_ERRS+=("violations: $(tr '\n' ';' <"$1/violations")"); }
expect_action() { grep -qE "$2" "$1/actions" || CASE_ERRS+=("missing action /$2/"); }
expect_no_action() { ! grep -qE "$2" "$1/actions" || CASE_ERRS+=("unexpected action /$2/: $(grep -E "$2" "$1/actions" | head -1)"); }
expect_out() { grep -qE "$2" "$1/out.txt" || CASE_ERRS+=("output lacks /$2/"); }
expect_order() { # expect_order DIR pattern1 pattern2 ... (actions occur in this order)
  local dir=$1 last=0 n pat
  shift
  for pat in "$@"; do
    n=$(grep -nE "$pat" "$dir/actions" | head -1 | cut -d: -f1)
    if [[ -z $n ]]; then CASE_ERRS+=("order: /$pat/ never happened"); return; fi
    ((n > last)) || CASE_ERRS+=("order: /$pat/ (line $n) not after previous (line $last)")
    last=$n
  done
}
world_unchanged() { # compares against the snapshot taken before the run
  diff -q <(sort "$1/world.before") <(sort "$1/world") >/dev/null || CASE_ERRS+=("world changed: $(diff <(sort "$1/world.before") <(sort "$1/world") | grep '^[<>]' | tr '\n' ' ')")
}
# Production restored on Ubuntu and docker-01 left safe
expect_rolled_back() {
  local d=$1
  expect "$d" v102 running
  expect "$d" v102_onboot 1
  expect "$d" ub_ctr 62
  expect "$d" ub_nfs 10
  expect "$d" ub_ts active
  expect "$d" v106_cfg staging
  expect "$d" v106_onboot 0
  expect "$d" vzdump "101,106"
  [[ $(w "$d" v106) == running && $(w "$d" d01_cur) == prod ]] && CASE_ERRS+=("VM 106 still on production address")
  [[ $(w "$d" d01_ts) == running && $(w "$d" d01_tsstate) == ubuntu ]] && CASE_ERRS+=("docker-01 still running docker01's Tailscale identity")
  [[ $(w "$d" d01_ctr) == 0 ]] || CASE_ERRS+=("docker-01 still running containers")
}
expect_cut_over() {
  local d=$1
  expect "$d" v102 stopped
  expect "$d" v102_onboot 0
  expect "$d" v106 running
  expect "$d" v106_cfg prod
  expect "$d" v106_onboot 1
  expect "$d" d01_cur prod
  expect "$d" d01_ctr 60
  expect "$d" ub_ctr 0
  expect "$d" d01_ts running
  expect "$d" d01_tsstate ubuntu
  expect "$d" vzdump "101,102"
  expect "$d" synced_final 1
}

scenario() { # scenario NAME setup-function
  local name=$1 fn=$2
  [[ -n $FILTER && $name != *"$FILTER"* ]] && return
  CASE_ERRS=()
  local dir=$WORK/$name
  "$fn" "$dir"
  if ((${#CASE_ERRS[@]})); then
    FAIL=$((FAIL + 1))
    FAILED+=("$name")
    printf '  [FAIL] %s\n' "$name"
    printf '         - %s\n' "${CASE_ERRS[@]}"
    printf '         (output: %s/out.txt)\n' "$dir"
    cp -r "$dir" "/tmp/cutover-sim-failed-$name" 2>/dev/null || true
  else
    PASS=$((PASS + 1))
    printf '  [PASS] %s\n' "$name"
  fi
}
run() { local d=$1 rc; shift; cp "$d/world" "$d/world.before"; sim "$d" "$@"; rc=$?; echo "$rc"; }

# ---------------------------------------------------------------- preflight
t_preflight_ok() {
  new_world "$1"; local rc; rc=$(run "$1" preflight)
  expect_rc "$1" "$rc" 0; world_unchanged "$1"; expect_no_action "$1" "pve_do|tf_apply|ub_stop|ub_rollback_key"; expect_clean "$1"
}
t_preflight_busy() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS=plex_busy run "$1" preflight)
  expect_rc "$1" "$rc" 1; expect_out "$1" "Plex stream"; world_unchanged "$1"
  rc=$(SIM_FAULTS=plex_busy run "$1" preflight --allow-busy); expect_rc "$1" "$rc" 0
}
t_preflight_vzdump() { new_world "$1"; local rc; rc=$(SIM_FAULTS=vzdump_running run "$1" preflight); expect_rc "$1" "$rc" 1; world_unchanged "$1"; }
t_preflight_window() {
  new_world "$1"; local rc; rc=$(SIM_CLOCK=2105 run "$1" preflight); expect_rc "$1" "$rc" 1
  rc=$(SIM_CLOCK=0315 run "$1" preflight); expect_rc "$1" "$rc" 1
  rc=$(SIM_CLOCK=2105 run "$1" preflight --force-window); expect_rc "$1" "$rc" 0
  rc=$(SIM_CLOCK=0900 run "$1" preflight); expect_rc "$1" "$rc" 0
}
t_preflight_gpu_leftover() { new_world "$1" v106_cfg=prod v106_onboot=1; local rc; rc=$(run "$1" preflight); expect_rc "$1" "$rc" 1; expect_out "$1" "FAIL.*VM 106"; }
t_preflight_staging_ctrs() { new_world "$1"; local rc; rc=$(SIM_FAULTS=staging_containers run "$1" preflight); expect_rc "$1" "$rc" 1; }
t_preflight_drift() { new_world "$1"; local rc; rc=$(SIM_FAULTS=tf_drift run "$1" preflight); expect_rc "$1" "$rc" 1; }
t_preflight_ubuntu_unreachable() { new_world "$1"; local rc; rc=$(SIM_FAULTS=no_tailscale run "$1" preflight); expect_rc "$1" "$rc" 1; expect_out "$1" "Ubuntu docker01 unreachable"; }
t_preflight_ci_busy() { new_world "$1"; local rc; rc=$(SIM_GH=1 run "$1" preflight); expect_rc "$1" "$rc" 1; }
t_preflight_staging_down() { new_world "$1" v106=stopped; local rc; rc=$(run "$1" preflight); expect_rc "$1" "$rc" 1; world_unchanged "$1"; }
t_preflight_next_boot_prod() { new_world "$1" d01_next=prod; local rc; rc=$(run "$1" preflight); expect_rc "$1" "$rc" 0; expect_out "$1" "next boot is already production"; }
t_preflight_prune_due() {
  new_world "$1"; local rc; rc=$(SIM_PRUNE_MIN=45 run "$1" preflight); expect_rc "$1" "$rc" 1; expect_out "$1" "FAIL.*docker system prune.*runs in 45 min"; world_unchanged "$1"
  rc=$(SIM_PRUNE_MIN=45 run "$1" preflight --force-window); expect_rc "$1" "$rc" 0
  rc=$(SIM_PRUNE_MIN=none run "$1" preflight); expect_rc "$1" "$rc" 0
}

# ---------------------------------------------------------------- run: happy and dry
t_run_happy() {
  new_world "$1"; local rc; rc=$(run "$1" run --yes)
  expect_rc "$1" "$rc" 0; expect_cut_over "$1"; expect_clean "$1"
  expect "$1" ub_key 1; expect "$1" d01_runner 1
  expect_order "$1" "ub ub_rollback_key" "vm d01_sync_online" "vm d01_prod_generation" "ub ub_running_list" "ub ub_stop" \
    "vm d01_ts_stop" "vm d01_sync_final" "ub ub_ts_stop" "vm d01_ts_copy" "tf_plan c5_tf_precheck" \
    "pve_do pve_shutdown_old" "pve_do pve_shutdown_new" "tf_plan c5_tf_prod" "tf_apply c5_tf_prod" "vm d01_boot_facts" \
    "vm d01_deploy" "vm d01_runner" "vm d01_converge" "pve_do pve_vzdump_prod" "verify_suite"
  [[ $(wc -l <"$1/logs/ubuntu-running.txt" | tr -d ' ') == 62 ]] || CASE_ERRS+=("running list not recorded")
}
t_run_dry() {
  new_world "$1"; local rc; rc=$(run "$1" run --dry-run)
  expect_rc "$1" "$rc" 0; world_unchanged "$1"; expect_clean "$1"
  expect_action "$1" "vm d01_prod_generation"; expect_action "$1" "ub ub_stop"; expect_action "$1" "tf_plan c5_tf_prod"
  expect_no_action "$1" "ask"; [[ -f $1/logs/ubuntu-running.txt ]] && CASE_ERRS+=("dry run wrote the running list")
}
t_run_happy_with_warnings() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS="partial_missing runner_fail ts_noident" SIM_VERIFY_FAILS=2 run "$1" run --yes)
  expect_rc "$1" "$rc" 3; expect_cut_over "$1"; expect_clean "$1"
  expect_out "$1" "not running on docker-01: mealie"; expect_out "$1" "github-runner did not start"; expect_out "$1" "Tailscale did not come up"
  expect_out "$1" "verification suite reported failures"
}
t_run_nfs_partial() { # one NFS-backed stack failing must not roll back a working cutover
  new_world "$1"; local rc; rc=$(SIM_FAULTS="nfs_partial partial_missing" run "$1" run --yes)
  expect_rc "$1" "$rc" 3; expect_cut_over "$1"; expect_clean "$1"; expect_out "$1" "warn  NFS: 9/10"; expect_no_action "$1" "d01_rb_quiesce"
}
t_run_deploy_rc_but_up() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS=deploy_rc_soft run "$1" run --yes)
  expect_rc "$1" "$rc" 3; expect_cut_over "$1"; expect_out "$1" "deploy.sh exited 1 twice"
}

# ---------------------------------------------------------------- run: stops before downtime
t_abort_sync_online() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS=sync_online_fail run "$1" run --yes)
  expect_rc "$1" "$rc" 1; expect "$1" v102 running; expect "$1" ub_ctr 62; expect "$1" d01_next staging
  expect_no_action "$1" "ub ub_stop|pve_do"; expect_clean "$1"
}
t_abort_images() { new_world "$1"; local rc; rc=$(SIM_FAULTS=images_fail run "$1" run --yes); expect_rc "$1" "$rc" 1; expect_no_action "$1" "ub ub_stop|pve_do"; expect "$1" d01_next staging; }
t_abort_flake_push() { new_world "$1"; local rc; rc=$(SIM_FAULTS=flake_push_fail run "$1" run --yes); expect_rc "$1" "$rc" 1; expect "$1" d01_next staging; expect_no_action "$1" "ub ub_stop|pve_do"; }
t_abort_prep_boot() { new_world "$1"; local rc; rc=$(SIM_FAULTS=prep_boot_fail run "$1" run --yes); expect_rc "$1" "$rc" 1; expect "$1" d01_next staging; expect_no_action "$1" "ub ub_stop|pve_do"; }
t_abort_ups_build() { # the build became the next boot but is wrong: undo_prepare must put staging back
  new_world "$1"; local rc; rc=$(SIM_FAULTS=ups_dry_build run "$1" run --yes)
  expect_rc "$1" "$rc" 1; expect_out "$1" "production generation looks wrong"; expect "$1" d01_next staging
  expect_action "$1" "vm undo_prepare"; expect_no_action "$1" "ub ub_stop|pve_do"; expect_clean "$1"
}
t_abort_not_confirmed() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS=ask_no run "$1" run)
  expect_rc "$1" "$rc" 1; expect "$1" d01_next staging; expect "$1" ub_ctr 62; expect_action "$1" "vm undo_prepare"; expect_no_action "$1" "ub ub_stop|pve_do"
}
t_abort_preflight_no_changes() { new_world "$1"; local rc; rc=$(SIM_FAULTS=plex_busy run "$1" run --yes); expect_rc "$1" "$rc" 1; world_unchanged "$1"; }

# ---------------------------------------------------------------- run: failures during downtime -> automatic rollback
t_fail_ub_stop() { new_world "$1"; local rc; rc=$(SIM_FAULTS=ub_stop_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" d01_next staging; expect_clean "$1"; expect_no_action "$1" "pve_shutdown_old"; }
t_fail_final_sync() { new_world "$1"; local rc; rc=$(SIM_FAULTS=sync_final_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" d01_next staging; expect_clean "$1"; expect_no_action "$1" "pve_shutdown_old"; }
t_fail_ts_copy() { new_world "$1"; local rc; rc=$(SIM_FAULTS=ts_copy_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" d01_next staging; expect_clean "$1"; }
t_fail_shutdown_old() { new_world "$1"; local rc; rc=$(SIM_FAULTS=shutdown_old_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect_clean "$1"; expect_no_action "$1" "pve_shutdown_new"; }
t_fail_precheck_plan() { new_world "$1"; local rc; rc=$(SIM_FAULTS=tf_precheck_other run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" d01_next staging; expect "$1" v106 running; expect_clean "$1"; expect_no_action "$1" "pve_shutdown_old|pve_shutdown_new|tf_apply c5|pve_rb_start_old"; }
t_fail_shutdown_new() { new_world "$1"; local rc; rc=$(SIM_FAULTS=shutdown_new_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" d01_next staging; expect_clean "$1"; }
t_fail_plan_after_shutdown() { new_world "$1"; local rc; rc=$(SIM_FAULTS=tf_plan_other run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect_out "$1" "next boot may still be the production generation"; expect_clean "$1"; }
t_fail_tf_apply() { new_world "$1"; local rc; rc=$(SIM_FAULTS=tf_apply_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect_out "$1" "next boot may still be the production generation"; expect_clean "$1"; }
t_fail_noboot() { new_world "$1"; local rc; rc=$(SIM_FAULTS=boot_noanswer run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect_out "$1" "running but not answering"; expect_clean "$1"; }
t_fail_nogpu() { new_world "$1"; local rc; rc=$(SIM_FAULTS=boot_nogpu run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect "$1" d01_next staging; expect "$1" d01_tsstate parked; expect_clean "$1"; }
t_fail_deploy() { new_world "$1"; local rc; rc=$(SIM_FAULTS=deploy_fail run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect "$1" d01_next staging; expect_clean "$1"; }
t_fail_critical() { new_world "$1"; local rc; rc=$(SIM_FAULTS=critical_down run "$1" run --yes); expect_rc "$1" "$rc" 4; expect_rolled_back "$1"; expect "$1" v106 stopped; expect_clean "$1"; }
t_fail_critical_quiesce_fails() { new_world "$1"; local rc; rc=$(SIM_FAULTS="critical_down quiesce_fail" run "$1" run --yes); expect_rc "$1" "$rc" 4; expect "$1" v102 running; expect "$1" ub_ctr 62; expect "$1" v106 stopped; expect_out "$1" "could not quiesce"; expect_clean "$1"; }
t_fail_rollback_start_old() { new_world "$1"; local rc; rc=$(SIM_FAULTS="boot_nogpu start_old_fail" run "$1" run --yes); expect_rc "$1" "$rc" 5; expect_out "$1" "could not start VM 102"; expect_clean "$1"; }
t_fail_restore_short() { new_world "$1"; local rc; rc=$(SIM_FAULTS="critical_down restore_short" run "$1" run --yes); expect_rc "$1" "$rc" 5; expect_out "$1" "Ubuntu has 40/62"; expect_clean "$1"; }

# ---------------------------------------------------------------- manual rollback
t_rollback_after_success() {
  new_world "$1"; local rc; rc=$(run "$1" run --yes); expect_rc "$1" "$rc" 0
  rc=$(run "$1" rollback --yes); expect_rc "$1" "$rc" 0
  expect_rolled_back "$1"; expect "$1" v106 stopped; expect "$1" d01_next staging; expect "$1" d01_tsstate parked; expect_clean "$1"
  expect_order "$1" "vm d01_rb_quiesce" "pve_do pve_rb_stop_new" "pve_do pve_rb_start_old" "ub ub_restore" "tf_apply rb_tf parked"
  rc=$(run "$1" rollback --yes); expect_rc "$1" "$rc" 0; world_unchanged "$1" # idempotent
}
t_rollback_dry_after_success() {
  new_world "$1"; local rc; rc=$(run "$1" run --yes); expect_rc "$1" "$rc" 0
  rc=$(run "$1" rollback --dry-run); expect_rc "$1" "$rc" 0; world_unchanged "$1"
}
t_rollback_unreachable_d01() {
  new_world "$1"; local rc; rc=$(run "$1" run --yes); expect_rc "$1" "$rc" 0
  sed -i '' 's/^d01_hang=0/d01_hang=1/' "$1/world"
  rc=$(run "$1" rollback --yes); expect_rc "$1" "$rc" 0; expect_rolled_back "$1"; expect "$1" v106 stopped
  expect_out "$1" "running but not answering"; expect_out "$1" "next boot may still be the production generation"; expect_clean "$1"
}
t_rollback_noop_on_healthy_ubuntu() { new_world "$1"; local rc; rc=$(run "$1" rollback --yes); expect_rc "$1" "$rc" 0; expect "$1" v102 running; expect "$1" ub_ctr 62; expect "$1" v106 running; expect "$1" d01_next staging; expect_clean "$1"; }
t_rollback_not_confirmed() { new_world "$1"; local rc; rc=$(SIM_FAULTS=ask_no run "$1" rollback); expect_rc "$1" "$rc" 1; world_unchanged "$1"; }
t_status() { new_world "$1"; local rc; rc=$(run "$1" status); expect_rc "$1" "$rc" 0; world_unchanged "$1"; expect_out "$1" "VM 102"; }
t_rerun_after_rollback() {
  new_world "$1"; local rc; rc=$(SIM_FAULTS=boot_nogpu run "$1" run --yes); expect_rc "$1" "$rc" 4
  # VM 106 is parked after that rollback; bring it back as staging the way the runbook says, then retry
  sed -i '' -e 's/^v106=stopped/v106=running/' -e 's/^d01_cur=.*/d01_cur=staging/' "$1/world"
  rc=$(run "$1" run --yes); expect_rc "$1" "$rc" 0; expect_cut_over "$1"; expect_clean "$1"
}

echo "== docker-01 cutover simulation =="
for t in preflight_ok preflight_busy preflight_vzdump preflight_window preflight_gpu_leftover preflight_staging_ctrs \
  preflight_drift preflight_ubuntu_unreachable preflight_ci_busy preflight_staging_down preflight_next_boot_prod \
  preflight_prune_due \
  run_happy run_dry run_happy_with_warnings run_deploy_rc_but_up run_nfs_partial \
  abort_sync_online abort_images abort_flake_push abort_prep_boot abort_ups_build abort_not_confirmed abort_preflight_no_changes \
  fail_ub_stop fail_final_sync fail_ts_copy fail_shutdown_old fail_precheck_plan fail_shutdown_new \
  fail_plan_after_shutdown fail_tf_apply fail_noboot fail_nogpu fail_deploy fail_critical \
  fail_critical_quiesce_fails fail_rollback_start_old fail_restore_short \
  rollback_after_success rollback_dry_after_success rollback_unreachable_d01 rollback_noop_on_healthy_ubuntu \
  rollback_not_confirmed status rerun_after_rollback; do
  scenario "$t" "t_$t"
done
echo
echo "simulation: $PASS passed, $FAIL failed${FAILED:+ (${FAILED[*]})}"
((FAIL == 0))
