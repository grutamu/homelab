"""Prometheus context for alert triage: the alert's own trend, plus the few
related metrics someone would look up next.

Many alerts have no log line that explains them (memory, CPU, disk), so for
those the numbers here are the evidence.
"""

import math
import re

from . import sources
from .common import log

WINDOW_S = 7200
STEP_S = 600
GAP = "-"

_SET_OP = re.compile(r"(and|or|unless)\b", re.I)
_COMPARE = re.compile(r"==|!=|>=|<=|>|<")
_NUMBER = re.compile(r"[-+\d.e\s*/()]+", re.I)


# ── The alert's own expression ───────────────────────────────────────────────

def _top_level_ops(expr):
    """[(start, end, op)] for set and comparison operators outside any
    brackets or quotes."""
    ops, depth, i = [], 0, 0
    while i < len(expr):
        ch = expr[i]
        if ch in "\"'`":
            i += 1
            while i < len(expr) and expr[i] != ch:
                i += 2 if expr[i] == "\\" and ch != "`" else 1
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif depth == 0:
            word_start = i == 0 or not re.match(r"[\w:.]", expr[i - 1])
            m = (word_start and _SET_OP.match(expr, i)) or _COMPARE.match(expr, i)
            if m:
                ops.append((i, m.end(), m.group().lower()))
                i = m.end()
                continue
        i += 1
    return ops


def _unwrap(expr):
    """Drop brackets that enclose the whole expression."""
    expr = expr.strip()
    while expr.startswith("(") and expr.endswith(")"):
        depth, quote, i = 0, "", 0
        while i < len(expr):
            ch = expr[i]
            if quote:
                if ch == "\\" and quote != "`":
                    i += 1
                elif ch == quote:
                    quote = ""
            elif ch in "\"'`":
                quote = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        if i != len(expr) - 1:
            break
        expr = expr[1:-1].strip()
    return expr


def trend_expr(expr):
    """The value an alert watches, without the parts that decide if it fires.

    `(a / b * 100) > 85 and b > 0` becomes `a / b * 100`. Left as it is, the
    expression only returns the points that already breach, which hides whether
    the value jumped, crept up or was always there.
    """
    expr = _unwrap(expr)
    ops = _top_level_ops(expr)

    # `or` binds loosest: every branch can be the one that fired, so keep all.
    ors = [(s, e) for s, e, op in ops if op == "or"]
    if ors:
        parts, pos = [], 0
        for s, e in ors:
            parts.append(expr[pos:s])
            pos = e
        parts.append(expr[pos:])
        return " or ".join(trend_expr(p) for p in parts)

    # `and` / `unless` only filter the left-hand side.
    guards = [s for s, _, op in ops if op in ("and", "unless")]
    if guards:
        return trend_expr(expr[:guards[0]])

    if ops:
        left = expr[:ops[0][0]].strip()
        if left and not _NUMBER.fullmatch(left):
            return _unwrap(left)
    return expr


def fmt(value):
    v = float(value)
    if not math.isfinite(v):
        return str(value)
    return f"{v:.0f}" if abs(v) >= 100 else f"{v:.3g}"


def _points(series, start, scale=1.0):
    """Values on the fixed time grid, so every line has the same columns and a
    missing sample shows as a gap instead of shifting the rest."""
    slots = [GAP] * (WINDOW_S // STEP_S + 1)
    for t, v in series.get("values", []):
        i = round((float(t) - start) / STEP_S)
        if 0 <= i < len(slots):
            slots[i] = fmt(float(v) * scale)
    return " → ".join(slots)


def alert_trend(expr, labels, now, logql=False):
    """Lines showing the alert's value over the window, for the series that fired."""
    if not expr:
        return ["(alert has no generatorURL expression)"]
    query = sources.prom_query_range
    if logql:
        # Loki moves the points to multiples of the step. Ending on the next one
        # keeps the newest lines in the last column instead of dropping them.
        query, now = sources.loki_metric_range, math.ceil(now / STEP_S) * STEP_S
    start = now - WINDOW_S
    try:
        series = query(trend_expr(expr), start, now, step=STEP_S)
    except Exception as exc:
        return [f"(trend query failed: {exc})"]
    lines = []
    for s in series:
        m = s.get("metric", {})
        # Keep only series whose labels agree with the alert's labels.
        if any(k in labels and labels[k] != v for k, v in m.items()):
            continue
        # `id` is cAdvisor's cgroup path: long, and `name` already says it.
        tag = ",".join(f"{k}={v}" for k, v in sorted(m.items()) if k not in ("__name__", "id"))
        lines.append(f"{tag or 'value'}: {_points(s, start)}")
    return lines[:5] or ["(no matching series in the last 2h; the condition may have cleared)"]


# ── Related metrics ──────────────────────────────────────────────────────────

MIB = 1 / 1024 ** 2
GIB = 1 / 1024 ** 3

# (label, PromQL, scale). $name, $instance, ... are filled from the alert's
# labels; a line whose label is missing is skipped. A query that returns
# several series gets one line each.
_CONTAINER_MEMORY = [
    ("process memory, not reclaimable (MiB)", 'max(container_memory_rss{name="$name"})', MIB),
    ("active file cache, reclaimable (MiB)", 'max(container_memory_total_active_file_bytes{name="$name"})', MIB),
    ("inactive file cache, reclaimable (MiB)", 'max(container_memory_total_inactive_file_bytes{name="$name"})', MIB),
    ("working set, includes active file cache (MiB)", 'max(container_memory_working_set_bytes{name="$name"})', MIB),
    ("container memory limit, 0 = none (MiB)", 'max(container_spec_memory_limit_bytes{name="$name"})', MIB),
    ("OOM kills in the past 10m", 'sum(increase(container_oom_events_total{name="$name"}[10m]))', 1),
]
_CONTAINER_CPU = [
    ("CPU used (cores)", 'sum(rate(container_cpu_usage_seconds_total{name="$name"}[10m]))', 1),
    ("CPU limit (cores)", 'max(container_spec_cpu_quota{name="$name"} / container_spec_cpu_period{name="$name"})', 1),
    ("throttled periods (%)", 'max(rate(container_cpu_cfs_throttled_periods_total{name="$name"}[10m])'
                              ' / rate(container_cpu_cfs_periods_total{name="$name"}[10m]))', 100),
]
_HOST_CPU = [
    ("CPU time by mode (%)", 'avg by (mode) (rate(node_cpu_seconds_total{instance="$instance",'
                             'mode=~"user|system|iowait|nice|steal|softirq"}[10m]))', 100),
    ("load average, 5m", 'node_load5{instance="$instance"}', 1),
    ("CPU count", 'count(node_cpu_seconds_total{instance="$instance",mode="idle"})', 1),
    ("time tasks waited for disk I/O (%)", 'rate(node_pressure_io_waiting_seconds_total{instance="$instance"}[10m])', 100),
]
_HOST_MEMORY = [
    ("memory total (GiB)", 'node_memory_MemTotal_bytes{instance="$instance"}', GIB),
    ("memory available (GiB)", 'node_memory_MemAvailable_bytes{instance="$instance"}', GIB),
    ("ZFS ARC, reclaimable but not counted as available (GiB)", 'node_zfs_arc_size{instance="$instance"}', GIB),
    ("swap used (GiB)", 'node_memory_SwapTotal_bytes{instance="$instance"}'
                        ' - node_memory_SwapFree_bytes{instance="$instance"}', GIB),
    ("time tasks waited for memory (%)", 'rate(node_pressure_memory_waiting_seconds_total{instance="$instance"}[10m])', 100),
    ("OOM kills in the past 10m", 'increase(node_vmstat_oom_kill{instance="$instance"}[10m])', 1),
]
_FILESYSTEM = [
    ("space available (GiB)", 'node_filesystem_avail_bytes{instance="$instance",mountpoint="$mountpoint"}', GIB),
    ("space available 24h earlier (GiB)",
     'node_filesystem_avail_bytes{instance="$instance",mountpoint="$mountpoint"} offset 24h', GIB),
    ("space available 7d earlier (GiB)",
     'node_filesystem_avail_bytes{instance="$instance",mountpoint="$mountpoint"} offset 7d', GIB),
    ("filesystem size (GiB)", 'node_filesystem_size_bytes{instance="$instance",mountpoint="$mountpoint"}', GIB),
]
_ZFS_POOL = [
    ("pool health code, 0 = ONLINE", 'zfs_pool_health{instance="$instance",pool="$pool"}', 1),
    ("pool allocated (GiB)", 'zfs_pool_allocated_bytes{instance="$instance",pool="$pool"}', GIB),
    ("pool allocated 7d earlier (GiB)", 'zfs_pool_allocated_bytes{instance="$instance",pool="$pool"} offset 7d', GIB),
    ("pool size (GiB)", 'zfs_pool_size_bytes{instance="$instance",pool="$pool"}', GIB),
]
_PROBE = [
    ("HTTP status, 0 = no response", 'probe_http_status_code{instance="$instance"}', 1),
    ("probe duration (s)", 'probe_duration_seconds{instance="$instance"}', 1),
    ("other probes failing", 'count(probe_success{instance!="$instance"} == 0) or vector(0)', 1),
]

# Chosen by the metric in the alert expression, not the alert's name, so a
# renamed or new rule on the same metric gets the same context.
RELATED = [
    (re.compile(r"\bcontainer_memory_"), _CONTAINER_MEMORY),
    (re.compile(r"\bcontainer_cpu_"), _CONTAINER_CPU),
    (re.compile(r"\bnode_(?:cpu|load)"), _HOST_CPU),
    (re.compile(r"\bnode_memory_"), _HOST_MEMORY),
    (re.compile(r"\bnode_filesystem_"), _FILESYSTEM),
    (re.compile(r"\bzfs_pool_"), _ZFS_POOL),
    (re.compile(r"\bprobe_"), _PROBE),
]

# cAdvisor only runs on docker-01, so only its host alerts can name containers.
DOCKER01_NODE = "node-exporter:9100"
_TOP_CONTAINERS = [
    (re.compile(r"\bnode_(?:cpu|load)"), "top containers by CPU now (cores)",
     'topk(5, sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[10m])))', 1),
    (re.compile(r"\bnode_memory_"), "top containers by process memory now (MiB)",
     'topk(5, max by (name) (container_memory_rss{name!=""}))', MIB),
]


def fill(query, labels):
    """Substitute $label placeholders; None if the alert lacks one of them."""
    missing = False

    def value(m):
        nonlocal missing
        v = labels.get(m.group(1))
        if not v:
            missing = True
            return ""
        return v.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")

    out = re.sub(r"\$([a-z_]+)", value, query)
    return None if missing else out


def related_metrics(expr, labels, now):
    """One "label: v → v → v" line per related metric that has data."""
    start = now - WINDOW_S
    lines = []
    for pattern, specs in RELATED:
        if not pattern.search(expr or ""):
            continue
        for label, template, scale in specs:
            query = fill(template, labels)
            if query is None:
                continue
            try:
                series = sources.prom_query_range(query, start, now, step=STEP_S)
            except Exception as exc:
                log.warning("related metric %r failed: %s", label, exc)
                continue
            for s in series[:6]:
                extra = ""
                if len(series) > 1:
                    extra = " " + ",".join(f"{k}={v}" for k, v in sorted(s.get("metric", {}).items())
                                           if k != "__name__" and labels.get(k) != v)
                lines.append(f"{label}{extra}: {_points(s, start, scale)}")
    if labels.get("instance") == DOCKER01_NODE:
        for pattern, label, query, scale in _TOP_CONTAINERS:
            if not pattern.search(expr or ""):
                continue
            try:
                top = sources.prom_query(query, at=now)
            except Exception as exc:
                log.warning("related metric %r failed: %s", label, exc)
                continue
            if top:
                lines.append(f"{label}: " + ", ".join(
                    f"{s['metric'].get('name')} {fmt(float(s['value'][1]) * scale)}" for s in top))
    return lines


# ── Evidence ─────────────────────────────────────────────────────────────────

def _norm(text):
    return " ".join(text.replace("->", "→").split()).lower()


def match_metric_quote(quote, metric_lines):
    """The one metric line a quote was copied from, or None.

    Returns the whole line so the reader sees which metric it is. A quote that
    fits several lines ("0 → 0 → 0") proves nothing and is refused.
    """
    needle = _norm(quote)
    if len(needle) < 8 or not re.search(r"\d", needle):
        return None
    # Lines in brackets are our own "no data" notes, not measurements.
    hits = [line for line in metric_lines if not line.startswith("(") and needle in _norm(line)]
    return hits[0] if len(hits) == 1 else None
