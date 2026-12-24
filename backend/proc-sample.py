#!/usr/bin/python3
"""OmaControl live process sampler: top processes by *current* CPU.

`ps -o pcpu` is CPU time divided by process lifetime, so a process that just
spiked ranks low and one that was busy hours ago ranks high. This samples
like top instead: per-process CPU-time and I/O deltas between collector
ticks, from one pass over /proc.

usage: proc-sample.py STATE_FILE IO_RATE_OUT [TOP_N [PSI_OUT]]

stdout       TOP_N lines "pid pcpu pmem comm", highest live CPU first.
             pcpu is % of one core (the ps unit; collect.sh divides by the
             core count), pmem is % of MemTotal.
IO_RATE_OUT  "pid kbs rss_mb" lines (storage KB/s and resident MiB).
STATE_FILE   counters from this tick, read back on the next one.

With no usable baseline (first run, reboot, or a gap over MAX_GAP seconds)
it takes two snapshots SETTLE seconds apart instead, so values are always
live, never lifetime averages.

Test hooks: OMC_PROC_ROOT (default /proc), OMC_CLOCK (fixed clock, seconds).
"""
import os
import sys
import time

PROC = os.environ.get("OMC_PROC_ROOT", "/proc")
HZ = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")
MAX_GAP = 30.0
SETTLE = 0.2
# A name as `ps -o comm` prints it under LC_ALL=C: other bytes become "?".
PS_SPELLING = bytes(b if 32 <= b < 127 else 63 for b in range(256))


def clock():
    fixed = os.environ.get("OMC_CLOCK")
    return float(fixed) if fixed else time.monotonic()


def pressure(name):
    """PSI 'some' avg10: percent of time one or more tasks were stalled."""
    try:
        with open(os.path.join(PROC, 'pressure', name), 'rb') as f:
            fields = f.readline(256).split()
        if fields[0] == b'some' and fields[1].startswith(b'avg10='):
            value = float(fields[1][6:])
            if 0 <= value <= 100:
                return value
    except (OSError, ValueError, IndexError):
        pass
    return 'null'


def mem_total_bytes():
    try:
        with open(os.path.join(PROC, "meminfo")) as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    return int(line.split()[1]) * 1024
    except (OSError, ValueError, IndexError):
        pass
    return 0


def read_io(pid):
    """Storage bytes read+written, or None when not readable (other users)."""
    try:
        with open(os.path.join(PROC, pid, "io")) as f:
            r = w = 0
            for line in f:
                if line.startswith("read_bytes:"):
                    r = int(line.split()[1])
                elif line.startswith("write_bytes:"):
                    w = int(line.split()[1])
            return r + w
    except (OSError, ValueError, IndexError):
        return None


def snapshot(apps=None):
    """{(pid, starttime): (comm, cpu_ticks, rss_pages, io_bytes|None)}

    apps, when a set, also gets the name of every userspace process that is
    not a zombie (kernel threads are kthreadd, pid 2, and its children), in
    ps spelling: what collect.sh otherwise asks ps for."""
    snap = {}
    try:
        names = os.listdir(PROC)
    except OSError:
        return snap
    for pid in names:
        if not pid.isdigit():
            continue
        try:
            with open(os.path.join(PROC, pid, "stat"), "rb") as f:
                data = f.read()
        except OSError:
            continue  # exited between listdir and open
        lp, rp = data.find(b"("), data.rfind(b")")
        if lp < 0 or rp < lp:
            continue
        # The name is any bytes its process chose (prctl), not always UTF-8.
        raw = data[lp + 1:rp]
        comm = raw.decode("utf-8", "replace")
        rest = data[rp + 2:].decode("ascii", "replace").split()
        try:
            # stat fields 14 utime, 15 stime, 22 starttime, 24 rss (1-based)
            ticks = int(rest[11]) + int(rest[12])
            start = rest[19]
            rss = int(rest[21])
        except (IndexError, ValueError):
            continue
        if apps is not None and rest[0] != "Z" and pid != "2" and rest[1] != "2":
            apps.add(raw.translate(PS_SPELLING).decode("ascii"))
        snap[(pid, start)] = (comm, ticks, rss, read_io(pid))
    return snap


def load_state(path):
    try:
        with open(path) as f:
            head = f.readline().split()
            if len(head) != 2 or head[0] != "t":
                return None, {}
            t = float(head[1])
            prev = {}
            for line in f:
                p = line.split()
                if len(p) != 4:
                    continue
                prev[(p[0], p[1])] = (int(p[2]), None if p[3] == "-" else int(p[3]))
            return t, prev
    except (OSError, ValueError):
        return None, {}


def save_state(path, t, snap):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    try:
        with open(tmp, "w") as f:
            f.write("t %.3f\n" % t)
            for (pid, start), (_, ticks, _, io) in snap.items():
                f.write("%s %s %d %s\n" % (pid, start, ticks, "-" if io is None else io))
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def main():
    if len(sys.argv) < 3:
        print("usage: proc-sample.py STATE_FILE IO_RATE_OUT [TOP_N]", file=sys.stderr)
        return 2
    return sample(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 20,
                  sys.argv[4] if len(sys.argv) > 4 else None, sys.stdout)


def sample(state_path, io_out, top_n, psi_out, out, names_out=None):
    """One tick. Also called in-process by resident.py, once per poll; only
    there names_out is set: one running program name per line, sorted."""
    if psi_out:
        # Only numeric values or JSON null reach the shell. No extra interpreter.
        with open(psi_out, 'w') as f:
            print(HZ, '{"cpu":%s,"mem":%s,"io":%s}' % tuple(
                pressure(k) for k in ('cpu', 'memory', 'io')), file=f)

    prev_t, prev = load_state(state_path)
    now = clock()
    names = set() if names_out else None
    cur = snapshot(names)
    dt = now - prev_t if prev_t is not None else -1.0
    if not prev or dt <= 0 or dt > MAX_GAP:
        # No usable baseline: measure a short live window instead.
        prev = {k: (v[1], v[3]) for k, v in cur.items()}
        t0 = time.monotonic()
        time.sleep(SETTLE)
        if names:
            names.clear()
        cur = snapshot(names)
        dt = max(time.monotonic() - t0, 0.001)
        now = clock()
    save_state(state_path, now, cur)
    if names_out:
        with open(names_out, "w") as f:
            f.write("".join(name + "\n" for name in sorted(names)))

    total = mem_total_bytes()
    rows = []
    for key, (comm, ticks, rss, io) in cur.items():
        p = prev.get(key)
        if p is None:
            # Not in the baseline, so it started during this interval (a
            # reused PID has a new starttime and lands here too): all of its
            # CPU time and I/O happened inside the interval, like top.
            p = (0, 0)
        cpu = max(ticks - p[0], 0) / HZ / dt * 100.0
        io_kbs = 0.0
        if io is not None and p[1] is not None:
            io_kbs = max(io - p[1], 0) / 1024.0 / dt
        mem = rss * PAGE * 100.0 / total if total else 0.0
        rows.append((cpu, rss, int(key[0]), mem, comm, io_kbs))
    rows.sort(key=lambda r: (r[0], r[1]), reverse=True)
    rows = rows[:top_n]

    with open(io_out, "w") as f:
        for cpu, rss, pid, mem, comm, io_kbs in rows:
            f.write("%d %.1f %.3f\n" % (pid, io_kbs, rss * PAGE / 1048576))
    for cpu, rss, pid, mem, comm, io_kbs in rows:
        out.write("%d %.1f %.1f %s\n" % (pid, cpu, mem, comm.replace("\n", " ")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
