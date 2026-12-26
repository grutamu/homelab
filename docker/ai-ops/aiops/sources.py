"""Read-only clients for Loki and Prometheus (both reached by container name)."""

import time

from .common import LOKI_URL, PROMETHEUS_URL, get_json, log

NS = 1_000_000_000


def loki_label_values(label, since_s=3600):
    now = time.time_ns()
    try:
        data = get_json(LOKI_URL, f"/loki/api/v1/label/{label}/values",
                        {"start": now - since_s * NS, "end": now}, timeout=15)
        return set(data.get("data") or [])
    except Exception as exc:
        log.warning("loki label %s lookup failed: %s", label, exc)
        return set()


def loki_query_range(query, start_ns, end_ns, *, limit=5000, max_lines=100_000,
                     direction="forward"):
    """Yield (labels, ts_ns, line), paging through Loki's per-request cap.

    Forward paging: each page restarts one nanosecond after the newest entry
    seen. Lines sharing that exact nanosecond on a page boundary can be
    skipped; for a digest that counts thousands of lines, that is noise.
    """
    seen = 0
    cursor = start_ns
    while cursor < end_ns and seen < max_lines:
        page_limit = min(limit, max_lines - seen)
        params = {"query": query, "start": cursor, "end": end_ns,
                  "limit": page_limit, "direction": direction}
        data = get_json(LOKI_URL, "/loki/api/v1/query_range", params, timeout=60)
        entries = []
        for stream in data.get("data", {}).get("result", []):
            labels = stream.get("stream", {})
            for ts, line in stream.get("values", []):
                entries.append((labels, int(ts), line))
        if not entries:
            return
        entries.sort(key=lambda e: e[1], reverse=(direction == "backward"))
        yield from entries
        seen += len(entries)
        if len(entries) < page_limit or direction == "backward":
            return
        cursor = max(e[1] for e in entries) + 1


def loki_tail(selector, start_ns, end_ns, limit=60, line_filter=""):
    """Newest `limit` lines for a selector, returned oldest-first."""
    query = selector + (f' |~ `{line_filter}`' if line_filter else "")
    entries = list(loki_query_range(query, start_ns, end_ns, limit=limit,
                                    max_lines=limit, direction="backward"))
    entries.sort(key=lambda e: e[1])
    return entries


def prom_like_loki_counts(line_regex, rng, at_s):
    """Exact per-stream counts of lines matching line_regex over [at-rng, at].

    Returns {frozenset(label items): count}. One Loki metric query, so it is
    cheap even when a stream logs tens of thousands of lines a day.
    """
    query = (
        "sum by (host, job, container, app, unit) "
        f'(count_over_time({{host=~".+"}} |~ `{line_regex}` [{rng}]))'
    )
    data = get_json(LOKI_URL, "/loki/api/v1/query",
                    {"query": query, "time": int(at_s * NS)}, timeout=120)
    out = {}
    for r in data.get("data", {}).get("result", []):
        metric = {k: v for k, v in r.get("metric", {}).items() if v}
        out[frozenset(metric.items())] = int(float(r["value"][1]))
    return out


def loki_daily_counts(selector, line_regexes, days, end_s):
    """Lines per 24h in selector matching every regex in line_regexes, oldest first.

    Returns days+1 counts: the last one is the 24h ending at end_s (rounded
    down to the hour), the ones before it are the preceding days. One metric
    range query, so it reaches back past the digest's own /state into Loki's
    retention.

    The step is 1h, not 1d, on purpose: Loki aligns range-query steps to
    multiples of the step since the epoch, so a 1d step lands on UTC midnight
    (plus a partial point after `end`) instead of on the digest's window.
    Starting and ending on whole hours makes both alignments agree.
    """
    anchor = int(end_s // 3600 * 3600)
    filters = "".join(f" |~ `{r}`" for r in line_regexes)
    query = f"sum(count_over_time({selector}{filters} [24h]))"
    params = {"query": query, "start": (anchor - days * 86400) * NS,
              "end": anchor * NS, "step": "3600s"}
    data = get_json(LOKI_URL, "/loki/api/v1/query_range", params, timeout=60)
    at = {}
    for r in data.get("data", {}).get("result", []):
        for t, v in r.get("values", []):
            at[int(round(float(t)))] = int(float(v))
    return [at.get(anchor - k * 86400, 0) for k in range(days, -1, -1)]


def loki_metric_range(expr, start, end, step):
    """A LogQL metric query, in the same shape prom_query_range returns."""
    data = get_json(LOKI_URL, "/loki/api/v1/query_range",
                    {"query": expr, "start": int(start * NS), "end": int(end * NS),
                     "step": f"{step}s"}, timeout=20)
    return data.get("data", {}).get("result", [])


def prom_query(expr, at=None):
    params = {"query": expr}
    if at is not None:
        params["time"] = at
    data = get_json(PROMETHEUS_URL, "/api/v1/query", params, timeout=20)
    return data.get("data", {}).get("result", [])


def prom_query_range(expr, start, end, step):
    data = get_json(PROMETHEUS_URL, "/api/v1/query_range",
                    {"query": expr, "start": start, "end": end, "step": step}, timeout=20)
    return data.get("data", {}).get("result", [])
