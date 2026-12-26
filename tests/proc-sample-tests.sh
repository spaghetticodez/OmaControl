#!/bin/sh
# proc-sample.py tests against a fake /proc (OMC_PROC_ROOT) and a fixed clock
# (OMC_CLOCK), so every expected number is exact:
#
#   * ranking is by CPU used since the previous tick, not lifetime average
#   * live CPU % and storage I/O KB/s are computed over the tick interval
#   * a reused PID (new starttime) never inherits the old process's counters
#   * no baseline / a stale baseline falls back to a short live window
#
# Run via tests/run-tests.sh, or directly: ./tests/proc-sample-tests.sh

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)
. "$DIR/lib.sh"

TMPROOT="${TMPDIR:-/tmp}"
T=$(mktemp -d "$TMPROOT/omc-procsample.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

P="$T/proc"
STATE="$T/proc.state"
IO="$T/io.rate"
HZ=$(getconf CLK_TCK)
PAGE=$(getconf PAGESIZE)
mkdir -p "$P"
# 16 GiB of RAM: an rss of 4 GiB is exactly 25.0 %.
echo "MemTotal:       16777216 kB" >"$P/meminfo"

# fake_proc PID COMM UTIME_TICKS STARTTIME RSS_PAGES IO_BYTES
fake_proc() {
  mkdir -p "$P/$1"
  # Fields 3..24 of /proc/<pid>/stat; utime=14, stime=15, starttime=22, rss=24.
  printf '%s (%s) S 1 1 1 0 -1 0 0 0 0 0 %s 0 0 0 20 0 1 0 %s 0 %s\n' \
    "$1" "$2" "$3" "$4" "$5" >"$P/$1/stat"
  printf 'rchar: 0\nwchar: 0\nread_bytes: %s\nwrite_bytes: 0\n' "$6" >"$P/$1/io"
}

run() {
  OMC_PROC_ROOT="$P" OMC_CLOCK="$1" python3 "$ROOT/backend/proc-sample.py" "$STATE" "$IO" 20
}

# A name is whatever bytes the process chose (prctl): one that is not UTF-8
# must not cost the whole process list.
mkdir -p "$T/odd/7000001"
cp "$P/meminfo" "$T/odd/meminfo"
printf '7000001 (bad\377\376name) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 99 0 1024\n' >"$T/odd/7000001/stat"
ODD=$(OMC_PROC_ROOT="$T/odd" OMC_CLOCK=100 python3 "$ROOT/backend/proc-sample.py" "$T/odd.state" "$T/odd.io" 20 2>/dev/null)
check_eq "names: a non-UTF-8 name keeps the process list" "7000001" "$(printf '%s\n' "$ODD" | awk '/bad.*name/ { print $1 }')"
printf '%s\n' "$ODD" | python3 -c 'import sys; sys.stdin.buffer.read().decode()' 2>/dev/null
check_eq "names: and is reported as valid UTF-8" "0" "$?"

# Tick 1 at t=100: "oldhog" has burned an hour of CPU in the past, "newbusy"
# almost none. Both baselines are recorded.
GIB4=$((4 * 1024 * 1024 * 1024 / PAGE))
fake_proc 100 oldhog $((3600 * HZ)) 10 "$GIB4" 0
fake_proc 200 newbusy 0 5000 1 0
run 100 >/dev/null

# Tick 2 at t=102: oldhog idle, newbusy used one full core for 2 s and read
# 2 MiB.
fake_proc 200 newbusy $((2 * HZ)) 5000 1 2097152
OUT=$(run 102)
check_eq "rank: busy-now beats busy-long-ago" "200" "$(echo "$OUT" | awk 'NR==1{print $1}')"
check_eq "live cpu: one core for the interval = 100.0" "100.0" "$(echo "$OUT" | awk '$1==200{print $2}')"
check_eq "live cpu: idle process = 0.0 (not its lifetime average)" "0.0" "$(echo "$OUT" | awk '$1==100{print $2}')"
check_eq "pmem: 4 GiB of 16 GiB = 25.0" "25.0" "$(echo "$OUT" | awk '$1==100{print $3}')"
check_eq "comm column" "newbusy" "$(echo "$OUT" | awk '$1==200{print $4}')"
check_eq "io: 2 MiB over 2 s = 1024.0 KB/s" "1024.0" "$(awk '$1==200{print $2}' "$IO")"

# Tick 3 at t=104: PID 200 was reused by an unrelated process (new starttime)
# that has used 1 s of CPU since it started. The old process had 2 s; a delta
# against those counters would clamp to 0. A process born inside the interval
# is charged all of its CPU time: 1 s over 2 s = 50.0.
fake_proc 200 reused "$HZ" 9000 1 0
OUT=$(run 104)
check_eq "pid reuse: no delta against the old process's counters" "50.0" "$(echo "$OUT" | awk '$1==200{print $2}')"

# Tick 4 at t=106: a process born since the last tick (not in the baseline)
# that has run flat out for 1.5 s of the 2 s interval is charged 75.0, not 0.
fake_proc 300 newborn $((3 * HZ / 2)) 9500 1 1048576
OUT=$(run 106)
check_eq "new process: charged its CPU since start" "75.0" "$(echo "$OUT" | awk '$1==300{print $2}')"
check_eq "new process: ranks first" "300" "$(echo "$OUT" | awk 'NR==1{print $1}')"
check_eq "new process: io since start = 512.0 KB/s" "512.0" "$(awk '$1==300{print $2}' "$IO")"
rm -rf "$P/300"

# A gap over 30 s (shell closed, suspend) is not averaged over: it re-samples
# a short live window. Static fake counters therefore read 0.
fake_proc 100 oldhog $((3700 * HZ)) 10 "$GIB4" 0
OUT=$(run 500)
check_eq "stale baseline: live re-sample, not a long average" "0.0" "$(echo "$OUT" | awk '$1==100{print $2}')"

# First ever run (no state file) also produces live values, with every row.
rm -f "$STATE"
OUT=$(run 600)
check_eq "no baseline: still lists every process" "2" "$(echo "$OUT" | wc -l | tr -d ' ')"

# State lines are "pid starttime ticks io"; a corrupt file is ignored.
echo "garbage" >"$STATE"
run 700 >/dev/null
check_eq "corrupt state: recovers and rewrites it" "t 700.000" "$(head -1 "$STATE")"

# Run the real collector with synthetic PIDs outside the kernel PID range.
export OMCONTROL_DATA_DIR="$T" OMCONTROL_DB="$T/history.db" OMCONTROL_RUN_DIR="$T/run"
export OMC_NVIDIA_SMI="$T/no-nvidia" OMC_PROC_ROOT="$T/fixture"
P="$OMC_PROC_ROOT"
mkdir "$P"
printf 'MemTotal: 16777216 kB\n' >"$P/meminfo"
printf '{"perProcNet":false}\n' >"$T/metrics_prefs.json"
i=0
while [ "$i" -lt 20 ]; do
  fake_proc $((5000000 + i)) demo 0 1 1 0
  i=$((i + 1))
done
printf 'Name:\tdemo\nVmSwap:\t   123456 kB\n' >"$P/5000000/status"
printf 'VmSwap:    4096 kB\n' >"$P/5000001/status"
fake_proc 5000003 'Demo  App' 0 1 1 0
launch_ts=$(date +%s)
printf '%s Demo  App\n' "$launch_ts" >"$T/new_apps.log"
run_interp "$ROOT/backend/collect.sh" >"$T/tick.json"
python3 - "$T/tick.json" "$OMCONTROL_DB" "$launch_ts" <<'PY'
import json, sqlite3, sys
tick = json.load(open(sys.argv[1]))
with sqlite3.connect(sys.argv[2]) as db:
    history = json.loads(db.execute('SELECT procs FROM proc_history').fetchone()[0])
    meta = {r[0] for r in db.execute('SELECT name FROM app_meta')}
for rows in (tick['processes'], history):
    assert next(p['name'] for p in rows if p['pid'] == 5000003) == 'Demo  App'
assert 'Demo  App' in meta and 'Demo' not in meta
assert tick['recent_apps'] == [{'ts': int(sys.argv[3]), 'name': 'Demo  App'}]
PY
check_eq "comm: embedded spaces preserved in live rows, history, metadata and recent apps" 0 "$?"
python3 - "$T/tick.json" <<'PY'
import json, sys
swap = {p['pid']: p['swap'] for p in json.load(open(sys.argv[1]))['processes']}
assert (swap[5000000], swap[5000001], swap[5000002]) == (120.6, 4.0, 0), swap
PY
check_eq "swap: full kB field after tabs or spaces, zero for missing status" 0 "$?"

# Force a minute snapshot at each size as well as checking live JSON.
for size in 20 19 1 0; do
  while [ "$i" -gt "$size" ]; do
    i=$((i - 1))
    mv "$P/$((5000000 + i))" "$T/"
  done
  printf '0\n' >"$OMCONTROL_RUN_DIR/.omc_proc_min"
  run_interp "$ROOT/backend/collect.sh" >"$T/tick.json"
  python3 - "$T/tick.json" "$OMCONTROL_DB" "$size" <<'PY'
import json, sqlite3, sys
live = json.load(open(sys.argv[1]))['processes']
with sqlite3.connect(sys.argv[2]) as db:
    saved = db.execute('SELECT procs FROM proc_history ORDER BY ts DESC LIMIT 1').fetchone()[0]
assert len(live) == int(sys.argv[3]) and json.loads(saved) == live
PY
  check_eq "processes: $size rows in live JSON and history" 0 "$?"
done

# 1 MiB rounds to 0.0% of 16 GiB. Keep measured RSS in new snapshots.
fake_proc 5000020 Tiny 0 1 $((1048576 / PAGE)) 0
printf '0\n' >"$OMCONTROL_RUN_DIR/.omc_proc_min"
run_interp "$ROOT/backend/collect.sh" >"$T/tick.json"
check_eq "memory: measured RSS survives percentage rounding" '0.0|1.0' \
  "$(sqlite3 "$OMCONTROL_DB" "SELECT json_extract(procs,'\$[0].mem'),json_extract(procs,'\$[0].rss_mb') FROM proc_history ORDER BY ts DESC LIMIT 1;")"

# Hold the minute gate closed: a new process must be visible immediately,
# and an empty tick must not resurrect the last history row.
printf '999999999\n' >"$OMCONTROL_RUN_DIR/.omc_proc_min"
fake_proc 5000021 Fresh 0 42 100 0
run_interp "$ROOT/backend/collect.sh" >"$T/tick.json"
window() { run_interp "$ROOT/backend/sample-json.sh" >"$T/window.json"; }
window
python3 - "$T" <<'PY'
import json, pathlib, sys
t = pathlib.Path(sys.argv[1])
w = json.loads((t / 'window.json').read_text())
assert [p['name'] for p in w['snaps'][-1]['procs']] == ['Tiny']
assert [p['pid'] for p in w['p_list']] == [p['pid'] for p in json.loads((t / 'tick.json').read_text())['processes']]
assert {a['name'] for a in w['apps']} == {'Fresh', 'Tiny'}
assert (t / 'run/proc.live').stat().st_mode & 0o077 == 0
PY
check_eq "live: latest tick drives processes and apps without rewriting history" 0 "$?"
# A tick that starts just after the window script read its clock is stamped
# a second ahead of it. That is the newest sample, not a stale one.
restamp() {
  python3 -I -c 'import json, sys, time
d = json.load(open(sys.argv[1]))
d["ts"] = int(time.time()) + int(sys.argv[2])
json.dump(d, open(sys.argv[1], "w"))' "$T/run/proc.live" "$1"
}
shown() { python3 -I -c 'import json,sys; w=json.load(sys.stdin); print(len(w["p_list"]), "collector_cpu_ms" in w)' <"$T/window.json"; }
restamp 2
window
check_eq "live: a tick stamped just ahead of the reader's clock is still shown" "2 True" "$(shown)"
restamp 30
window
check_eq "live: a stamp far in the future is not trusted" "0 False" "$(shown)"
restamp 0
printf '{"perProcNet":true}\n' >"$T/metrics_prefs.json"
sqlite3 "$OMCONTROL_DB" "UPDATE proc_history SET procs=json_set(procs,'\$[0].nr',3,'\$[0].nt',4,'\$[0].start',1);"
window
tiny_rate() { python3 -c 'import json,sys; print(next(a for a in json.load(sys.stdin)["apps"] if a["name"]=="Tiny").get("nr"))' <"$T/window.json"; }
check_eq "live: preserve matching minute attribution" 3 "$(tiny_rate)"
fake_proc 5000020 Tiny 0 99 10 0
run_interp "$ROOT/backend/collect.sh" >/dev/null
window
check_eq "live: reused PID and name do not inherit traffic" None "$(tiny_rate)"
mv "$P/5000020" "$P/5000021" "$T/"
run_interp "$ROOT/backend/collect.sh" >/dev/null
window
check_eq "live: empty sample beats nonempty snapshot" 0 "$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)["p_list"]))' <"$T/window.json")"
printf 'broken\n' >"$T/run/proc.live"
window
check_eq "live: damaged cache falls back to recent history" Tiny "$(python3 -c 'import json,sys; print(json.load(sys.stdin)["p_list"][0]["name"])' <"$T/window.json")"

# Old snapshots store percentages only. The first metric of their minute
# supplies total RAM, not the newest row in the database.
sqlite3 "$OMCONTROL_DB" <<'SQL'
INSERT INTO metrics(ts,mem_total_mb) VALUES (1202,16000),(1261,32000),(1440,64000);
INSERT INTO proc_history(ts,procs) VALUES
 (1200,'[{"name":"Demo","mem":25,"cpu":1},{"name":"Busy","mem":1,"cpu":12}]'),
 (1260,'[{"name":"Demo","mem":10,"cpu":3}]'),
 (1320,'[{"name":"Missing","mem":8,"cpu":0}]'),
 (1380,'[{"name":"Exact","mem":0,"rss_mb":1.25,"cpu":0}]');
SQL
run_interp "$ROOT/backend/app-stats.sh" Demo >"$T/stats.json"
run_interp "$ROOT/backend/app-stats.sh" Missing >"$T/missing.json"
run_interp "$ROOT/backend/app-stats.sh" Exact >"$T/exact.json"
top_range() { "$ROOT/omcontrol" top --from 1200 --to 1380 "$@"; }
top_range --sort combined --json >"$T/top.json"
top_range --sort mem --csv >"$T/top.csv"
check_eq "memory: CLI text uses the original percentage" 17.5 \
  "$(top_range --sort mem | awk '$1 == "Demo" { print $4 }')"
python3 - "$T" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
def load(name):
    return json.loads((root / (name + '.json')).read_text())
s = load('stats')
assert (s['max_mem_mb'], s['avg_mem_mb']) == (4000, 3600), s
assert (s['max_mem_pct'], s['avg_mem_pct']) == (25, 17.5)
assert load('missing')['avg_mem_mb'] is None and load('missing')['avg_mem_pct'] == 8
assert load('exact')['avg_mem_mb'] == round(1.25, 1)
PY
check_eq "memory: app stats use matching totals, measured RSS or percentage fallback" 0 "$?"
python3 - "$T" <<'PY'
import csv, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
rows = json.loads((root / 'top.json').read_text())['apps']
assert rows[0]['name'] == 'Demo', rows
assert (rows[0]['avg_mem_mb'], rows[0]['avg_mem_pct'], rows[0]['combined']) == (3600, 17.5, 19.5)
assert next(r for r in rows if r['name'] == 'Missing')['avg_mem_mb'] is None
with (root / 'top.csv').open() as f:
    csv_rows = list(csv.DictReader(f))
assert csv_rows[0]['name'] == 'Demo' and csv_rows[0]['avg_mem_mb'] == '3600.0'
assert next(r for r in csv_rows if r['name'] == 'Missing')['avg_mem_mb'] == ''
PY
check_eq "memory: top JSON, CSV and combined ranking agree" 0 "$?"

finish
