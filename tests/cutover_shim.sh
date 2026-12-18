# shellcheck shell=bash
# Simulated world for scripts/docker-01-cutover.sh (sourced via CUTOVER_SHIM by
# tests/cutover_sim.sh). Replaces every transport function with a model of
# pve01, Ubuntu docker01 and NixOS docker-01 that follows the real rules:
#   - Proxmox refuses to start a VM whose GPU is held by another running VM
#   - an address answers as whichever machine owns it; remote scripts refuse
#     to run on the wrong hostname (exit 97); no route -> ssh exit 255
#   - Tailscale SSH reaches whichever machine runs the docker01 identity
#   - Ubuntu's LAN root login works only once the rollback key is installed
# Every change re-checks safety invariants; violations land in $SIM_DIR/violations.
# Faults are injected by name through SIM_FAULTS (space separated).

SIM_WORLD=$SIM_DIR/world
SIM_LIST=$SIM_DIR/ubuntu-names.txt

w() { sed -n "s/^$1=//p" "$SIM_WORLD" | tail -1; }
wset() {
  local k=$1 v=$2
  { grep -v "^$k=" "$SIM_WORLD" || true; } >"$SIM_WORLD.tmp"
  echo "$k=$v" >>"$SIM_WORLD.tmp"
  mv "$SIM_WORLD.tmp" "$SIM_WORLD"
  sim_invariants "$k=$v"
}
fault() { case " ${SIM_FAULTS:-} " in *" $1 "*) return 0 ;; esac; return 1; }
act() { echo "$*" >>"$SIM_DIR/actions"; }
violation() { echo "$*" >>"$SIM_DIR/violations"; }

sim_invariants() {
  local why=$1
  if [[ $(w v102) == running && $(w v106) == running && $(w d01_cur) == prod ]]; then
    violation "IP conflict: both VMs own $PROD_IP (after $why)"
  fi
  if [[ $(w v102) == running && $(w ub_ts) == active && $(w v106) == running && $(w d01_ts) == running && $(w d01_tsstate) == ubuntu ]]; then
    violation "Tailscale identity live on two hosts (after $why)"
  fi
  if [[ $(w v102) == running && $(w ub_ctr) -gt 0 && $(w v106) == running && $(w d01_ctr) -gt 0 ]]; then
    violation "production stacks running on both hosts (after $why)"
  fi
}

# who answers on an address: docker01 | docker-01 | none
sim_host_at() {
  case $1 in
    "$PROD_IP")
      if [[ $(w v106) == running && $(w d01_cur) == prod && $(w d01_hang) != 1 ]]; then echo docker-01
      elif [[ $(w v102) == running ]]; then echo docker01
      else echo none; fi ;;
    "$STAGING_IP")
      if [[ $(w v106) == running && $(w d01_cur) == staging && $(w d01_hang) != 1 ]]; then echo docker-01; else echo none; fi ;;
    *) echo none ;;
  esac
}
sim_arg() { local k=$1 a; shift; for a in "$@"; do [[ $a == "$k="* ]] && { echo "${a#*=}"; return; }; done; }

# ------------------------------------------------------------------ pve01
pve_q() {
  act "pve_q $1"
  case $1 in
    vm_state_102) echo "$(w v102) gpu=1 onboot=$(w v102_onboot) mem=16384" ;;
    vm_state_106)
      if [[ $(w v106_cfg) == prod ]]; then echo "$(w v106) gpu=1 onboot=$(w v106_onboot) mem=16384"
      else echo "$(w v106) gpu=0 onboot=$(w v106_onboot) mem=6144"; fi ;;
    pf_pve) printf 'vzdump=%s\nmapping=ok\nlocks=0\navail_mb=19000\n' "$(fault vzdump_running && echo 1 || echo 0)" ;;
    *) echo "unhandled pve_q $1" >&2; return 1 ;;
  esac
}

sim_boot_106() { # VM 106 powers on: boots its default generation
  wset v106 running
  wset d01_cur "$(w d01_next)"
  wset d01_ctr 0
  if [[ $(w d01_tsstate) == own || $(w d01_tsstate) == ubuntu ]]; then wset d01_ts running; else wset d01_ts stopped; fi
  fault boot_noanswer && wset d01_hang 1
  return 0
}
sim_power_off_102() { wset ub_ts inactive; wset v102 stopped; }
sim_power_off_106() { wset d01_ts stopped; wset d01_ctr 0; wset v106 stopped; wset d01_hang 0; }

pve_do() {
  act "pve_do $1"
  ((DRY)) && return 0
  case $1 in
    pve_shutdown_old)
      fault shutdown_old_fail || sim_power_off_102
      wset v102_onboot 0 ;;
    pve_shutdown_new | pve_rb_stop_new)
      fault shutdown_new_fail && return 1
      sim_power_off_106 ;;
    pve_rb_onboot_new) wset v106_onboot 0 ;;
    pve_rb_onboot_old) wset v102_onboot 1 ;;
    pve_rb_start_old)
      wset v102_onboot 1
      if [[ $(w v106) == running && $(w v106_cfg) == prod ]]; then echo "PCI device $GPU_PCI already in use by VMID 106" >&2; return 1; fi
      fault start_old_fail && return 1
      wset v102 running
      wset ub_ts active ;; # tailscaled is enabled on Ubuntu; containers stopped by hand stay stopped
    pve_vzdump_prod) wset vzdump "101,$OLD_VM" ;;
    pve_vzdump_staging) wset vzdump "101,$NEW_VM" ;;
    *) echo "unhandled pve_do $1" >&2; return 1 ;;
  esac
}

# ------------------------------------------------------------------ docker-01
vm() {
  local ip=$1 host=$2 label=$3
  shift 3
  cat >/dev/null
  act "vm $label @$ip"
  local at
  at=$(sim_host_at "$ip")
  [[ $at == none ]] && return 255
  [[ $at != "$host" ]] && { echo "refusing to run on $at: expected $host" >&2; return 97; }
  local next_ip=$STAGING_IP cur_ip=$STAGING_IP
  [[ $(w d01_next) == prod ]] && next_ip=$PROD_IP
  [[ $(w d01_cur) == prod ]] && cur_ip=$PROD_IP
  case $label in
    pf_d01 | st_d01 | st_d01p)
      echo "cur_ip=$cur_ip"; echo "next_ip=$next_ip"; echo "live_ips=$cur_ip/24 "
      if fault staging_containers; then echo "containers=3"; else echo "containers=$(w d01_ctr)"; fi
      echo "docker=active"; echo "datadir=/docker-data"; echo "root_free_g=40"; echo "data_free_g=118"
      echo "ts_active=$([[ $(w d01_ts) == running ]] && echo active || echo inactive)"
      echo "ts_state=present"
      echo "migration=$([[ $(sim_host_at "$PROD_IP") == docker01 ]] && echo docker01 || echo fail)"
      echo "nfs_port=open"; echo "flake=present"; echo "prune_in_min=${SIM_PRUNE_MIN:-600}" ;;
    d01_sync_online)
      fault sync_online_fail && { echo "      rsync exit 23"; return 23; }
      echo "sops_link=ok" ;;
    d01_sync_final)
      ((DRY)) || [[ $(w ub_ctr) == 0 ]] || violation "final sync while Ubuntu still runs $(w ub_ctr) containers"
      fault sync_final_fail && { echo "      rsync exit 23"; return 23; }
      ((DRY)) || wset synced_final 1
      echo "sops_link=ok" ;;
    d01_images)
      echo "images_failed=$(fault images_fail && echo 1 || echo 0)" ;;
    d01_prod_generation)
      fault prep_boot_fail && { echo "error: builder failed"; return 1; }
      ((DRY)) || wset d01_next prod
      local nx=$STAGING_IP
      [[ $(w d01_next) == prod ]] && nx=$PROD_IP
      printf 'built_ip=%s\nbuilt_ups_conf=1\nbuilt_ups_dry=%s\nbuilt_host=docker-01\nnext_ip=%s\ncur_ip=%s\n' \
        "$PROD_IP" "$(fault ups_dry_build && echo 1 || echo 0)" "$nx" "$cur_ip" ;;
    undo_prepare)
      ((DRY)) || { [[ $(w d01_next) == prod ]] && wset d01_next staging; }
      echo "next_ip=$([[ $(w d01_next) == prod ]] && echo "$PROD_IP" || echo "$STAGING_IP")" ;;
    d01_ts_stop) ((DRY)) || wset d01_ts stopped ;;
    d01_ts_copy)
      [[ $(w ub_ts) == inactive ]] || ((DRY)) || violation "copied Tailscale state while Ubuntu's tailscaled was running"
      fault ts_copy_fail && return 23
      ((DRY)) || wset d01_tsstate ubuntu ;;
    d01_boot_facts)
      echo "state=running"; echo "failed="; echo "render_gid=993"; echo "ip=$PROD_IP/24"
      if fault boot_nogpu; then echo "gpu=0"; else echo "gpu=1"; fi ;;
    d01_ts)
      if [[ $(w d01_ts) == running && $(w d01_tsstate) == ubuntu ]] && ! fault ts_noident; then echo "ts_ip=$TS_IP"; else echo "ts_ip="; fi ;;
    d01_deploy)
      if fault deploy_fail; then echo "deploy_rc=1"
      elif fault deploy_rc_soft; then ((DRY)) || wset d01_ctr 60; echo "deploy_rc=1"
      else ((DRY)) || wset d01_ctr 60; echo "deploy_rc=0"; fi ;;
    d01_runner)
      fault runner_fail && return 1
      ((DRY)) || wset d01_runner 1 ;;
    d01_converge)
      local exp crit miss="" cmiss=""
      exp=$(sim_arg EXPECTED "$@")
      crit=$(sim_arg CRITICAL "$@")
      if [[ $(w d01_ctr) == 0 ]]; then
        miss=$exp cmiss=$crit
      else
        fault partial_missing && miss="mealie:absent"
        fault critical_down && cmiss="traefik:exited"
      fi
      # shellcheck disable=SC2086,SC2116 # echo collapses the leading space
      printf 'missing=%s\ncritical_missing=%s\n' "$(echo $miss)" "$(echo $cmiss)"
      if [[ $(w d01_ctr) -gt 0 ]] && ! fault critical_down; then
        printf 'connect=ok\nhttps=200\ntunnel=4\nnfs=%s\nnfs_errors=0\nlan_nets=0\n' "$(fault nfs_partial && echo 9 || echo 10)"
      else
        printf 'connect=fail\nhttps=000\ntunnel=0\nnfs=0\nnfs_errors=0\nlan_nets=0\n'
      fi ;;
    d01_rb_quiesce)
      fault quiesce_fail && return 1
      if ((!DRY)); then
        wset d01_ctr 0
        wset d01_runner 0
        wset d01_ts stopped
        [[ $(w d01_tsstate) == none ]] || wset d01_tsstate parked
        [[ $(w d01_next) == prod ]] && wset d01_next staging
      fi
      echo "next_ip=$([[ $(w d01_next) == prod ]] && echo "$PROD_IP" || echo "$STAGING_IP")"
      echo "running=$(w d01_ctr)" ;;
    *) echo "unhandled vm label $label" >&2; return 1 ;;
  esac
}

probe() {
  act "probe $1"
  local at
  at=$(sim_host_at "$1")
  if [[ $at == docker01 && $(w ub_key) != 1 ]]; then echo unreachable; return; fi
  [[ $at == none ]] && { echo unreachable; return; }
  echo "$at"
}

# ------------------------------------------------------------------ Ubuntu docker01
ub() {
  local label=$1
  shift
  cat >/dev/null
  act "ub $label"
  local at route=""
  at=$(sim_host_at "$PROD_IP")
  if [[ $at == docker01 && $(w ub_key) == 1 ]]; then
    route=ubuntu
  elif [[ $at == docker-01 ]]; then
    echo "refusing to run on docker-01: expected docker01" >&2
    return 97
  fi
  if [[ -z $route ]]; then # LAN failed with 255: Tailscale SSH reaches whoever holds the identity
    if [[ $(w v106) == running && $(w d01_ts) == running && $(w d01_tsstate) == ubuntu ]]; then
      echo "refusing to run on docker-01: expected docker01" >&2
      return 97
    elif [[ $(w v102) == running && $(w ub_ts) == active ]] && ! fault no_tailscale; then
      route=ubuntu
    else
      return 255
    fi
  fi
  case $label in
    ub_facts)
      echo "containers=$(w ub_ctr)"; echo "nfs=$(w ub_nfs)"
      echo "ts_active=$(w ub_ts)"; echo "ts_ip=$([[ $(w ub_ts) == active ]] && echo "$TS_IP")"
      echo "plex_streams=$(fault plex_busy && echo 2 || echo 0)"; echo "restic=0"
      echo "deploy_list=1password traefik infra monitoring pocket-id mediaserver backup"
      echo "rollback_key=$(w ub_key)" ;;
    ub_rollback_key) ((DRY)) || wset ub_key 1; echo "    authorized" ;;
    ub_running_list) cat "$SIM_LIST" ;;
    ub_stop)
      if fault ub_stop_fail; then ((DRY)) || { wset ub_ctr 30; wset ub_nfs 4; }; return 1; fi
      if ((!DRY)); then wset ub_ctr 0; wset ub_nfs 0; fi
      printf 'running_after=%s\nnfs_after=%s\n' "$(w ub_ctr)" "$(w ub_nfs)" ;;
    ub_ts_stop) ((DRY)) || wset ub_ts inactive ;;
    ub_ready) echo up ;;
    ub_restore)
      local want
      want=$(sim_arg RUNNING_LIST "$@" | wc -w | tr -d ' ')
      [[ $want == 0 ]] && want=3
      if ((!DRY)); then # compose start for every stack + the recorded extras bring back the full set
        wset ub_ts active
        if fault restore_short; then wset ub_ctr 40; else wset ub_ctr "$(wc -l <"$SIM_LIST" | tr -d ' ')"; fi
        wset ub_nfs 10
      fi
      printf 'containers=%s\nwant=%s\nnfs=%s\nts=%s\n' "$(w ub_ctr)" "$want" "$(w ub_nfs)" "$(w ub_ts)" ;;
    *) echo "unhandled ub label $label" >&2; return 1 ;;
  esac
}

ub_lan_hostname() {
  act "ub_lan_hostname"
  [[ $(sim_host_at "$PROD_IP") == docker01 && $(w ub_key) == 1 ]] && echo docker01
}

# ------------------------------------------------------------------ OpenTofu
sim_plan_kind() { # which variable set was passed
  case " $* " in
    *"docker_01_attach_gpu=true"*) echo prod ;;
    *"docker_01_started=false"*) echo parked ;;
    *) echo staging ;;
  esac
}
tf_plan() {
  local label=$1 planfile=$2 kind
  shift 2
  kind=$(sim_plan_kind "$@")
  act "tf_plan $label $kind"
  echo "$kind" >"$planfile"
  if [[ $label == c5_tf_prod ]] && fault tf_plan_other; then echo other; return; fi
  if [[ $label == c5_tf_precheck ]] && fault tf_precheck_other; then echo other; return; fi
  if [[ $label == pf_tf_prod ]] && fault tf_drift; then echo other; return; fi
  case $kind in
    staging) [[ $(w v106_cfg) == staging && $(w v106) == running && $(w v106_onboot) == 0 ]] && echo nochange || echo exact ;;
    prod) [[ $(w v106_cfg) == prod && $(w v106) == running ]] && echo nochange || echo exact ;;
    parked) [[ $(w v106_cfg) == staging && $(w v106) == stopped && $(w v106_onboot) == 0 ]] && echo nochange || echo exact ;;
  esac
}
tf_apply() {
  local label=$1 planfile=$2 kind
  kind=$(cat "$planfile" 2>/dev/null || echo unknown)
  rm -f "$planfile"
  act "tf_apply $label $kind"
  ((DRY)) && return 0
  [[ $label == c5_tf_prod ]] && fault tf_apply_fail && return 1
  case $kind in
    prod)
      wset v106_cfg prod
      wset v106_onboot 1
      if [[ $(w v102) == running ]]; then echo "PCI device in use by VMID 102" >&2; return 1; fi
      [[ $(w v106) == running ]] || sim_boot_106 ;;
    parked)
      wset v106_cfg staging
      wset v106_onboot 0
      [[ $(w v106) == stopped ]] || violation "parked plan applied while VM 106 running" ;;
    staging)
      wset v106_cfg staging
      wset v106_onboot 0
      [[ $(w v106) == running ]] || sim_boot_106 ;;
  esac
}

# ------------------------------------------------------------------ workstation
push_flake() { act "push_flake $1 $2"; fault flake_push_fail && return 1; return 0; }
gh_busy() { echo "${SIM_GH:-0}"; }
run_verify_suite() { act "verify_suite"; echo "Verification complete (MODE=production): 30 passed, ${SIM_VERIFY_FAILS:-0} failed."; echo "===="; [[ ${SIM_VERIFY_FAILS:-0} == 0 ]]; }
clock_hm() { echo "${SIM_CLOCK:-1330}"; }
nap() { :; }
ask() { act "ask"; fault ask_no && return 1; return 0; }
