{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.storage.metrics;
  zfsCfg = config.homelab.storage.zfs;
  mediaCfg = config.homelab.storage.mediaPool;

  # "name:label:role" triples for every SnapRAID disk, e.g. "data1:media-data1:data".
  mediaDiskSpecs =
    map (d: "${d.name}:${d.label}:parity") mediaCfg.parityDisks
    ++ map (d: "${d.name}:${d.label}:data") mediaCfg.dataDisks;

  # SnapRAID names data disks d1..dN in /etc/snapraid.conf and the first parity
  # level "parity"; map those back to the directory names the dashboards use.
  snapraidDiskNames =
    lib.imap1 (idx: d: "d${toString idx}=${d.name}") mediaCfg.dataDisks
    ++ lib.imap1 (
      idx: d: "${if idx == 1 then "parity" else "${toString idx}-parity"}=${d.name}"
    ) mediaCfg.parityDisks;

  # Parses `snapraid -l <log> status` into Prometheus text format. The log's
  # summary:/content_info:/bucket: tags are SnapRAID's machine-readable output
  # (stable across releases, unlike the human table on stdout).
  statusAwk = pkgs.writeText "snapraid-status.awk" ''
    BEGIN {
      FS = ":"
      n = split(names, pairs, " ")
      for (i = 1; i <= n; i++) { split(pairs[i], kv, "="); disk_name[kv[1]] = kv[2] }
    }
    function dn(d) { return (d in disk_name) ? disk_name[d] : d }
    $1 == "unixtime" { now = $2 }
    $1 == "content_info" { ci[$2] = $3 }
    $1 == "summary" && NF == 3 { s[$2] = $3 }
    $1 == "summary" && NF == 4 { d[$2, $3] = $4; if ($2 == "disk_file_count") disks[$3] = 1 }
    $1 == "bucket" && $2 == "entry" {
      t = $3 + 0; scrubbed = $4 + 0
      if (scrubbed > 0 && t > last_scrub) last_scrub = t
      if (scrubbed > 0) {
        for (i = 1; i <= nd; i++) if (t >= now - days[i] * 86400) within[days[i]] += scrubbed
      }
    }
    BEGIN { nd = split("7 14 30 60 90", days, " ") }
    function g(name, help, value) {
      printf "# HELP %s %s\n# TYPE %s gauge\n%s %s\n", name, help, name, name, value
    }
    function head(name, help) { printf "# HELP %s %s\n# TYPE %s gauge\n", name, help, name }
    END {
      bs = s["block_size"] + 0
      g("snapraid_status_exit_ok", "1 if the last snapraid status run ended with summary:exit:ok.", (s["exit"] == "ok") ? 1 : 0)
      g("snapraid_files", "Files tracked in the SnapRAID content file.", s["file_count"] + 0)
      g("snapraid_file_bytes", "Total size of files tracked by SnapRAID.", s["file_size"] + 0)
      g("snapraid_fragmented_files", "Fragmented files across all data disks.", s["fragmented_file_count"] + 0)
      g("snapraid_zero_subsecond_files", "Files with a zero sub-second timestamp (run snapraid touch).", s["zerosubsecond_file_count"] + 0)
      g("snapraid_block_size_bytes", "SnapRAID block size.", bs)
      g("snapraid_blocks", "Blocks tracked by SnapRAID.", ci["block"] + 0)
      g("snapraid_blocks_bad", "Blocks marked bad (silent errors found by sync/scrub; run snapraid -e fix).", ci["block_bad"] + 0)
      g("snapraid_blocks_rehash", "Blocks waiting for a hash change.", ci["block_rehash"] + 0)
      g("snapraid_blocks_unsynced", "Blocks without valid parity (an interrupted sync).", ci["block_unsynced"] + 0)
      g("snapraid_blocks_unscrubbed", "Blocks synced but never verified by a scrub.", ci["block_unscrubbed"] + 0)
      g("snapraid_parity_bytes", "Space used by the largest parity file.", s["parity_size"] + 0)
      g("snapraid_parity_max_bytes", "Largest parity file size the parity disks can hold.", s["parity_size_max"] + 0)
      g("snapraid_parity_free_bytes", "Free parity space on the fullest parity disk.", (s["parity_block_free_min"] + 0) * bs)
      g("snapraid_scrub_oldest_age_seconds", "Age of the least recently synced or scrubbed block. (day resolution).", (s["scrub_oldest_days"] + 0) * 86400)
      g("snapraid_scrub_median_age_seconds", "Median age of the last sync or scrub across all blocks. (day resolution).", (s["scrub_median_days"] + 0) * 86400)
      g("snapraid_scrub_newest_age_seconds", "Age of the most recently synced or scrubbed block. (day resolution).", (s["scrub_newest_days"] + 0) * 86400)
      g("snapraid_last_scrubbed_block_timestamp_seconds", "Newest time any block was verified by scrub (0 if none).", last_scrub + 0)

      head("snapraid_blocks_scrubbed_within", "Blocks verified by scrub within the last N days.")
      for (i = 1; i <= nd; i++) printf "snapraid_blocks_scrubbed_within{days=\"%s\"} %d\n", days[i], within[days[i]] + 0

      head("snapraid_disk_files", "Files on each SnapRAID data disk.")
      for (k in disks) printf "snapraid_disk_files{disk=\"%s\"} %s\n", dn(k), d["disk_file_count", k] + 0
      head("snapraid_disk_file_bytes", "Size of files on each SnapRAID data disk.")
      for (k in disks) printf "snapraid_disk_file_bytes{disk=\"%s\"} %s\n", dn(k), d["disk_file_size", k] + 0
      head("snapraid_disk_fragmented_files", "Fragmented files on each SnapRAID data disk.")
      for (k in disks) printf "snapraid_disk_fragmented_files{disk=\"%s\"} %s\n", dn(k), d["disk_fragmented_file_count", k] + 0
      head("snapraid_disk_wasted_bytes", "Space wasted on each data disk by block rounding (negative when the filesystem packs tighter than SnapRAID).")
      for (k in disks) printf "snapraid_disk_wasted_bytes{disk=\"%s\"} %s\n", dn(k), d["disk_space_wasted", k] + 0
      head("snapraid_disk_parity_headroom_bytes", "How much more data each disk can take before it outgrows parity.")
      for (k in disks) printf "snapraid_disk_parity_headroom_bytes{disk=\"%s\"} %.0f\n", dn(k), (d["disk_block_max_by_parity", k] - d["disk_block_allocated", k]) * bs
    }
  '';

  # Flattens `zpool status -P -L <pool>` into one line per leaf device:
  # <path> <pool>:<member vdev> <role> <state> <read> <write> <cksum>.
  zpoolAwk = pkgs.writeText "zpool-devices.awk" ''
    function num(v,  m) {
      m = 1
      if (v ~ /K$/) m = 1e3; else if (v ~ /M$/) m = 1e6; else if (v ~ /G$/) m = 1e9; else if (v ~ /T$/) m = 1e12
      sub(/[KMGT]$/, "", v)
      return v * m
    }
    /^config:/ { cfgsec = 1; next }
    /^errors:/ { cfgsec = 0 }
    !cfgsec || NF == 0 || $1 == "NAME" { next }
    {
      indent = match($0, /[^ \t]/)
      if ($1 == pool) { base = indent; class = ""; member = "stripe"; role = "stripe"; next }
      # logs/cache/spares/special/dedup headers sit at the pool's own indent.
      if (indent == base && $1 ~ /^(logs|cache|spares|special|dedup)$/) {
        class = $1; member = $1; role = $1; next
      }
      if (indent == base + 2) {
        if ($1 !~ /^\//) {
          member = $1; role = $1; sub(/-[0-9]+$/, "", role)
          if (class != "") { member = class "/" $1; role = class }
          next
        }
        member = (class != "") ? class : "stripe"; role = member
      }
    }
    $1 ~ /^\/dev\// { print $1, pool ":" member, role, $2, num($3), num($4), num($5) }
  '';

  collector = pkgs.writeShellApplication {
    name = "homelab-storage-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.util-linux
      pkgs.procps
      pkgs.attr
      config.boot.zfs.package
    ]
    ++ lib.optional mediaCfg.enable pkgs.snapraid;
    text = ''
      dir=${lib.escapeShellArg cfg.textfileDirectory}
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      start=$(date +%s.%N)

      # Atomically replace a .prom file so node_exporter never reads half of one.
      publish() {
        cp "$1" "$dir/.$2.tmp"
        chmod 0644 "$dir/.$2.tmp"
        mv -f "$dir/.$2.tmp" "$dir/$2"
      }
      hdr() { printf '# HELP %s %s\n# TYPE %s gauge\n' "$1" "$2" "$1"; }
      disk_of() {
        # /dev/sdl1 -> sdl; whole-disk devices map to themselves.
        local real parent
        real=$(readlink -f "$1")
        parent=$(lsblk -dno PKNAME "$real" 2>/dev/null || true)
        if [[ -n "$parent" ]]; then echo "$parent"; else basename "$real"; fi
      }

      # Everything below writes to storage.prom via stdout.
      exec 3>&1 >"$tmp/storage.prom"

      # ---- Disk -> pool membership, plus per-device ZFS state and error counters.
      for pool in ${lib.escapeShellArgs zfsCfg.pools}; do
        { zpool status -P -L "$pool" 2>/dev/null || true; } | awk -v pool="$pool" -f ${zpoolAwk}
      done >"$tmp/zfs_leaves"
      while read -r path member role state rd wr ck; do
        dev=$(disk_of "$path")
        online=0
        if [[ "$state" == ONLINE || "$state" == AVAIL ]]; then online=1; fi
        {
          printf 'homelab_disk_pool_info{device="%s",pool="%s",role="%s",member="%s"} 1\n' "$dev" "''${member%%:*}" "$role" "''${member#*:}"
          printf 'homelab_zfs_device_online{device="%s",pool="%s",member="%s",state="%s"} %s\n' "$dev" "''${member%%:*}" "''${member#*:}" "$state" "$online" >&4
          printf 'homelab_zfs_device_errors{device="%s",pool="%s",member="%s",type="read"} %s\n' "$dev" "''${member%%:*}" "''${member#*:}" "$rd" >&5
          printf 'homelab_zfs_device_errors{device="%s",pool="%s",member="%s",type="write"} %s\n' "$dev" "''${member%%:*}" "''${member#*:}" "$wr" >&5
          printf 'homelab_zfs_device_errors{device="%s",pool="%s",member="%s",type="checksum"} %s\n' "$dev" "''${member%%:*}" "''${member#*:}" "$ck" >&5
        }
      done <"$tmp/zfs_leaves" >"$tmp/pool_info" 4>"$tmp/zfs_online" 5>"$tmp/zfs_errors"
    ''
    + lib.optionalString mediaCfg.enable ''

      # ---- SnapRAID disks: membership, mount state and a live read of each sentinel.
      for spec in ${lib.escapeShellArgs mediaDiskSpecs}; do
        IFS=: read -r name label role <<<"$spec"
        mp=${lib.escapeShellArg mediaCfg.disksRoot}/"$name"
        dev=""
        present=0
        if [[ -e "/dev/disk/by-label/$label" ]]; then
          dev=$(disk_of "/dev/disk/by-label/$label")
          present=1
          printf 'homelab_disk_pool_info{device="%s",pool="media",role="%s",member="%s"} 1\n' "$dev" "$role" "$name" >&4
        fi
        mounted=0
        readable=0
        if mountpoint -q "$mp"; then mounted=1; fi
        if [[ "$mounted" == 1 ]] && timeout 10 cat "$mp/"${lib.escapeShellArg mediaCfg.branchSentinelFile} >/dev/null 2>&1; then readable=1; fi
        printf 'homelab_media_disk_present{disk="%s",role="%s",device="%s"} %s\n' "$name" "$role" "$dev" "$present"
        printf 'homelab_media_disk_mounted{disk="%s",role="%s",device="%s"} %s\n' "$name" "$role" "$dev" "$mounted" >&5
        printf 'homelab_media_disk_readable{disk="%s",role="%s",device="%s"} %s\n' "$name" "$role" "$dev" "$readable" >&6
      done >"$tmp/media_present" 4>>"$tmp/pool_info" 5>"$tmp/media_mounted" 6>"$tmp/media_readable"
      hdr homelab_media_disk_present "1 if the SnapRAID disk's filesystem label resolves to a block device."
      cat "$tmp/media_present"
      hdr homelab_media_disk_mounted "1 if the SnapRAID disk is mounted."
      cat "$tmp/media_mounted"
      hdr homelab_media_disk_readable "1 if the disk's mergerfs sentinel file can be read (catches XFS shutdown/EIO)."
      cat "$tmp/media_readable"

      # ---- mergerfs runtime view, read from its control file.
      pool_mp=${lib.escapeShellArg mediaCfg.mountPoint}
      mfs_mounted=0
      if [[ "$(findmnt -no FSTYPE --mountpoint "$pool_mp" 2>/dev/null || true)" == fuse.mergerfs ]]; then mfs_mounted=1; fi
      hdr mergerfs_mounted "1 if the mergerfs pool is mounted."
      printf 'mergerfs_mounted{mountpoint="%s"} %s\n' "$pool_mp" "$mfs_mounted"
      hdr mergerfs_branches_expected "Number of data disks configured for the pool."
      printf 'mergerfs_branches_expected{mountpoint="%s"} %s\n' "$pool_mp" ${toString (builtins.length mediaCfg.dataDisks)}
      if [[ "$mfs_mounted" == 1 ]]; then
        xattr() { timeout 10 getfattr --only-values -n "user.mergerfs.$1" "$pool_mp/.mergerfs" 2>/dev/null || true; }
        branches=$(xattr branches)
        minfree=$(xattr minfreespace)
        version=$(xattr version)
        count=0
        IFS=: read -ra parts <<<"$branches"
        hdr mergerfs_branch_info "Branches mergerfs is currently pooling, with their mode (RW, RO, NC)."
        for b in "''${parts[@]}"; do
          [[ -z "$b" ]] && continue
          count=$((count + 1))
          printf 'mergerfs_branch_info{mountpoint="%s",branch="%s",disk="%s",mode="%s"} 1\n' "$pool_mp" "''${b%%=*}" "$(basename "''${b%%=*}")" "''${b##*=}"
        done
        hdr mergerfs_branches "Number of branches mergerfs is currently pooling."
        printf 'mergerfs_branches{mountpoint="%s"} %s\n' "$pool_mp" "$count"
        if [[ "$minfree" =~ ^[0-9]+$ ]]; then
          hdr mergerfs_minfreespace_bytes "mergerfs stops creating files on a branch below this much free space."
          printf 'mergerfs_minfreespace_bytes{mountpoint="%s"} %s\n' "$pool_mp" "$minfree"
        fi
        hdr mergerfs_version_info "Running mergerfs version."
        printf 'mergerfs_version_info{mountpoint="%s",version="%s"} 1\n' "$pool_mp" "$version"
      fi

      # ---- SnapRAID status + pending diff. Both take SnapRAID's own lock, so
      # share the jobs' flock and skip (keeping the previous snapraid.prom)
      # while a sync, scrub or manual snapraid run is going.
      content_present=0
      if [[ -s /var/snapraid.content ]]; then content_present=1; fi
      busy=0
      if [[ "$content_present" == 1 ]]; then
        exec 9>${lib.escapeShellArg mediaCfg.lockFile}
        if pgrep -x snapraid >/dev/null || ! flock -n 9; then
          busy=1
        else
          status_ok=0
          if timeout 900 snapraid -l "$tmp/status.log" status >/dev/null 2>&1; then status_ok=1; fi
          set +e
          timeout 1800 snapraid -l "$tmp/diff.log" diff >/dev/null 2>&1
          rc=$?
          set -e
          flock -u 9
          # diff exits 0 (in sync) or 2 (sync needed).
          diff_ok=0
          if [[ "$rc" == 0 || "$rc" == 2 ]]; then diff_ok=1; fi
          {
            if [[ -s "$tmp/status.log" ]]; then
              awk -v names=${lib.escapeShellArg (lib.concatStringsSep " " snapraidDiskNames)} -f ${statusAwk} "$tmp/status.log"
            fi
            hdr snapraid_command_success "1 if the last collection run of this snapraid command succeeded."
            printf 'snapraid_command_success{command="status"} %s\n' "$status_ok"
            printf 'snapraid_command_success{command="diff"} %s\n' "$diff_ok"
            hdr snapraid_collected_timestamp_seconds "When status/diff were last collected."
            printf 'snapraid_collected_timestamp_seconds %s\n' "$(date +%s)"
            if [[ "$diff_ok" == 1 ]]; then
              hdr snapraid_diff_files "Changes the next sync would pick up, by kind."
              awk -F: '$1 == "summary" && $2 ~ /^(equal|added|removed|updated|moved|copied|relocated|restored)$/ { printf "snapraid_diff_files{change=\"%s\"} %s\n", $2, $3 }' "$tmp/diff.log"
              hdr snapraid_sync_needed "1 if snapraid diff found changes since the last sync."
              printf 'snapraid_sync_needed %s\n' "$((rc == 2 ? 1 : 0))"
            fi
          } >"$tmp/snapraid.prom"
          publish "$tmp/snapraid.prom" snapraid.prom
        fi
      fi
      hdr snapraid_content_present "1 once the initial snapraid sync has written /var/snapraid.content."
      printf 'snapraid_content_present %s\n' "$content_present"
      hdr snapraid_lock_busy "1 if the last collection skipped status/diff because a sync, scrub or manual snapraid run held the lock."
      printf 'snapraid_lock_busy %s\n' "$busy"
      hdr snapraid_sync_guard_threshold "Max removed/updated files the automated sync accepts before aborting."
      printf 'snapraid_sync_guard_threshold{change="removed"} %s\n' ${toString mediaCfg.deleteThreshold}
      printf 'snapraid_sync_guard_threshold{change="updated"} %s\n' ${toString mediaCfg.updateThreshold}
    ''
    + ''

      hdr homelab_disk_pool_info "Which pool, vdev role and member each physical disk belongs to."
      cat "$tmp/pool_info"
      hdr homelab_zfs_device_online "1 if the ZFS leaf device is ONLINE (or an AVAIL spare)."
      cat "$tmp/zfs_online"
      hdr homelab_zfs_device_errors "Per-device ZFS read/write/checksum error counters from zpool status."
      cat "$tmp/zfs_errors"

      hdr homelab_storage_metrics_last_run_timestamp_seconds "When the storage metrics collector last finished."
      printf 'homelab_storage_metrics_last_run_timestamp_seconds %s\n' "$(date +%s)"
      hdr homelab_storage_metrics_duration_seconds "How long the storage metrics collector took."
      awk -v s="$start" -v e="$(date +%s.%N)" 'BEGIN { printf "homelab_storage_metrics_duration_seconds %.3f\n", e - s }'

      exec 1>&3 3>&-
      publish "$tmp/storage.prom" storage.prom
    '';
  };

  # ExecStopPost hook for the SnapRAID jobs: records each run's outcome and
  # kicks a collector run so the dashboard reflects the new state right away.
  jobMetrics = pkgs.writeShellApplication {
    name = "homelab-snapraid-job-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.systemd
    ];
    text = ''
      job="$1"
      unit="homelab-snapraid-$job.service"
      dir=${lib.escapeShellArg cfg.textfileDirectory}
      file="$dir/snapraid-job-$job.prom"
      now=$(date +%s)
      last_success=0
      if [[ -f "$file" ]]; then
        last_success=$(awk '$1 ~ /^snapraid_job_last_success_timestamp_seconds/ { print $2 }' "$file")
      fi
      ok=0
      if [[ "''${SERVICE_RESULT:-}" == success ]]; then
        ok=1
        last_success="$now"
      fi
      started=$(systemctl show -P InactiveExitTimestamp --timestamp=unix "$unit" | tr -d '@')
      [[ "$started" =~ ^[0-9]+$ ]] || started="$now"
      cat >"$dir/.snapraid-job-$job.tmp" <<EOF
      # HELP snapraid_job_last_run_timestamp_seconds When the SnapRAID job last finished.
      # TYPE snapraid_job_last_run_timestamp_seconds gauge
      snapraid_job_last_run_timestamp_seconds{task="$job"} $now
      # HELP snapraid_job_last_success_timestamp_seconds When the SnapRAID job last finished successfully.
      # TYPE snapraid_job_last_success_timestamp_seconds gauge
      snapraid_job_last_success_timestamp_seconds{task="$job"} ''${last_success:-0}
      # HELP snapraid_job_last_result_success 1 if the last run of the SnapRAID job succeeded.
      # TYPE snapraid_job_last_result_success gauge
      snapraid_job_last_result_success{task="$job"} $ok
      # HELP snapraid_job_last_duration_seconds Wall-clock duration of the last run of the SnapRAID job.
      # TYPE snapraid_job_last_duration_seconds gauge
      snapraid_job_last_duration_seconds{task="$job"} $((now - started))
      EOF
      chmod 0644 "$dir/.snapraid-job-$job.tmp"
      mv -f "$dir/.snapraid-job-$job.tmp" "$file"
      systemctl start --no-block homelab-storage-metrics.service || true
    '';
  };
in
{
  options.homelab.storage.metrics = {
    enable = lib.mkEnableOption "node_exporter textfile metrics for ZFS device membership, SnapRAID and mergerfs";

    textfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/prometheus-node-exporter-text";
      description = "Directory node_exporter's textfile collector reads *.prom files from.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "*:0/15";
      description = "OnCalendar schedule for refreshing storage metrics (SnapRAID status + diff included).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.prometheus.exporters.node.extraFlags = [
      "--collector.textfile.directory=${cfg.textfileDirectory}"
    ];

    systemd.tmpfiles.rules = [ "d ${cfg.textfileDirectory} 0755 root root -" ];

    systemd.services.homelab-storage-metrics = {
      description = "Collect ZFS/SnapRAID/mergerfs metrics for node_exporter";
      after = [ "zfs-mount.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe collector;
        Nice = 15;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "1h";
      };
    };

    systemd.timers.homelab-storage-metrics = {
      description = "Schedule for storage metrics collection";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.interval;
        OnBootSec = "3m";
        RandomizedDelaySec = "1m";
      };
    };

    systemd.services.homelab-snapraid-sync.serviceConfig.ExecStopPost = lib.mkIf mediaCfg.enable [
      "${lib.getExe jobMetrics} sync"
    ];
    systemd.services.homelab-snapraid-scrub.serviceConfig.ExecStopPost = lib.mkIf mediaCfg.enable [
      "${lib.getExe jobMetrics} scrub"
    ];
  };
}
