"""Shared process history for app details and `omcontrol top`."""
import json
import os


def process_starts():
    """Use the sampler's atomic PID/starttime map, not another /proc scan."""
    try:
        with open(os.path.join(os.environ['OMCONTROL_RUN_DIR'], 'proc.state')) as f:
            next(f, None)  # monotonic timestamp
            return {int(pid): int(start) for pid, start, _, _ in map(str.split, f)}
    except (OSError, ValueError):
        return {}


def samples(con, start=0, end=2**63 - 1):
    """Yield timestamp, process, RAM percent and resident MiB (or None).

    The collector floors snapshot timestamps to the minute. Older snapshots
    have only a rounded percentage: estimate MiB from the first metrics tick
    in that same minute, never from another boot's most recent RAM total.
    """
    rows = con.execute(
        "SELECT p.ts, p.procs, (SELECT m.mem_total_mb FROM metrics m "
        "WHERE m.ts >= p.ts AND m.ts < p.ts + 60 ORDER BY m.ts LIMIT 1) "
        "FROM proc_history p WHERE p.ts BETWEEN ? AND ? ORDER BY p.ts",
        (start, end))
    for ts, payload, total in rows:
        try:
            entries = json.loads(payload)
        except (ValueError, TypeError):
            continue
        if not isinstance(entries, list):
            continue
        for p in entries:
            if not isinstance(p, dict):
                continue
            pct = float(p.get('mem') or 0)
            mb = p.get('rss_mb')
            if mb is None and total and total > 0:
                mb = pct * total / 100.0
            yield ts, p, pct, mb
