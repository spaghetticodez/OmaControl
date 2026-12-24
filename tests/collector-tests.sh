#!/bin/sh
# End-to-end collector test in an isolated data directory.
#
# Stages a damaged, version-5-marked database (missing the v5 metric columns
# AND the events index), then runs the real collector against a throwaway
# $OMCONTROL_DATA_DIR/$OMCONTROL_DB. Verifies, without ever touching the
# user's real database:
#   * schema repair converges (tables, indexes, columns, user_version, WAL)
#   * the collector exits 0 and emits parseable JSON with the core keys
#   * a second run is equally clean (idempotent repair / steady state)
#   * transient files are created in the run dir and cleaned up
#   * the standalone reader (sample-json.sh) still produces valid JSON
#
# Run via tests/run-tests.sh, or directly: ./tests/collector-tests.sh [sh|dash|bash --posix]

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)
. "$DIR/lib.sh"

TMPROOT="${TMPDIR:-/tmp}"
T=$(mktemp -d "$TMPROOT/omc-collector.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

export OMCONTROL_DATA_DIR="$T"
export OMCONTROL_DB="$T/history.db"
# Tick-to-tick sampling state must never touch the live /run/user baseline.
export OMCONTROL_RUN_DIR="$T/run"

q() { sqlite3 -cmd ".timeout 1500" "$1" "$2" 2>/dev/null; }

# Marker-imperfect damaged DB: all four tables exist (so the table object
# count passes) with their real, never-changed column sets, but the v5 metric
# columns and the events index are missing (so both the ALTER path and the
# recreate-index path must fire). This mirrors a genuine marked-v5 database
# whose migration stalled partway.
sqlite3 "$OMCONTROL_DB" "
CREATE TABLE metrics (ts INTEGER PRIMARY KEY, cpu_pct REAL, mem_used_mb INTEGER,
  mem_total_mb INTEGER, gpu_pct REAL, gpu_mem_mb INTEGER, gpu_temp INTEGER,
  cpu_temp INTEGER, proc_count INTEGER);
CREATE INDEX idx_metrics_ts ON metrics(ts);
CREATE TABLE proc_history (ts INTEGER PRIMARY KEY, procs TEXT NOT NULL);
CREATE INDEX idx_proc_history_ts ON proc_history(ts);
CREATE TABLE app_meta (
  name TEXT PRIMARY KEY, exe TEXT, pkg TEXT, publisher TEXT,
  desc TEXT, verified INTEGER DEFAULT 0, source TEXT DEFAULT 'unknown',
  first_seen INTEGER, updated INTEGER
);
CREATE TABLE events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER, type TEXT, app TEXT, publisher TEXT, msg TEXT, read INTEGER DEFAULT 0
);
PRAGMA user_version=5;" 2>/dev/null

# Check creation, not only leftovers: even a scratch file removed on EXIT
# used to hit the persistent filesystem. Watch both paths during a cold tick.
python3 - "$ROOT/backend/collect.sh" "$OMC_TEST_SH" <<'PY'
import ctypes, os, pathlib, re, runpy, struct, subprocess, sys
data = pathlib.Path(os.environ['OMCONTROL_DATA_DIR']) / 'scratch-check'
data.mkdir(mode=0o700)
run = data / 'run with spaces'
run.mkdir(mode=0o700)
os.environ.update(OMCONTROL_DATA_DIR=str(data), OMCONTROL_DB=str(data / 'history.db'), OMCONTROL_RUN_DIR=str(run))
libc = ctypes.CDLL(None)
fd = libc.inotify_init1(os.O_NONBLOCK)
assert fd >= 0
watch = [libc.inotify_add_watch(fd, os.fsencode(d), 0x100) for d in (data, run)]  # IN_CREATE
assert min(watch) >= 0
subprocess.run(sys.argv[2].split() + [sys.argv[1]], cwd=data, check=True, stdout=subprocess.DEVNULL)
events = os.read(fd, 65536)
os.close(fd)
created = {wd: set() for wd in watch}
while events:
    wd, _, _, length = struct.unpack_from('iIII', events)
    name = os.fsdecode(events[16:16+length].rstrip(b'\0'))
    created[wd].add(re.sub(r'\.\d+$', '', name))
    events = events[16+length:]
scratch = {'.omc_cpu_pre', '.omc_cpu_post', '.omc_disk_pre', '.omc_disk_post',
           '.omc_net_cur', '.omc_diskio', '.omc_ps', '.omc_proc_io_rate', '.omc_proc_swap',
           '.omc_netprocs', '.cur_names_min', '.promote', 'apps_cand', '.omc_proc_min'}
print('# cold tick: persistent scratch names:', len(created[watch[0]] & scratch))
assert not (created[watch[0]] & scratch), created[watch[0]] & scratch
assert scratch <= created[watch[1]], scratch - created[watch[1]]
assert not any(re.search(r'\.\d+$', f.name) for f in run.iterdir())
assert (run / '.last_names_min').exists() and (data / 'apps_seen').exists()
net = runpy.run_path(str(pathlib.Path(sys.argv[1]).with_name('net-procs.py')))
assert pathlib.Path(net['BASE']).parent == run
PY
check_eq "collect: scratch only in runtime storage, including paths with spaces" 0 "$?"

run_interp "$ROOT/backend/collect.sh" >"$T/out1.json" 2>"$T/out1.err"
rc1=$?
check_eq "collect #1: exits 0" "0" "$rc1"
if [ "$rc1" -ne 0 ]; then
  echo "  # collect #1 stderr:"
  sed 's/^/  /' "$T/out1.err"
fi

check_eq "collect #1: user_version=7" "7" "$(q "$OMCONTROL_DB" "PRAGMA user_version;")"
check_eq "collect #1: 4 base tables" "4" "$(q "$OMCONTROL_DB" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('metrics','proc_history','app_meta','events');")"
check_eq "collect #1: 2 base indexes, duplicate ts indexes dropped" "2:0" "$(q "$OMCONTROL_DB" "SELECT (SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_events_ts','idx_priv_ts') AND sql IS NOT NULL) || ':' || (SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_metrics_ts','idx_proc_history_ts'));")"
check_eq "collect #1: 15 metric columns" "15" "$(q "$OMCONTROL_DB" "SELECT count(*) FROM pragma_table_info('metrics');")"
check_eq "collect #1: journal_mode=wal" "wal" "$(q "$OMCONTROL_DB" "PRAGMA journal_mode;")"
if [ -f "$T/.omc_wal_on" ]; then
  ok "collect #1: WAL marker written"
else
  fail "collect #1: WAL marker written"
fi

python3 - "$T/out1.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for key in ("ts", "cpu_pct", "mem_used_mb", "proc_count", "processes"):
    if key not in data:
        sys.exit("collect #1: JSON missing key %r" % key)
for key in ("alert_profile", "alert_thresholds"):
    if key not in data:
        sys.exit("collect #1: JSON missing key %r" % key)
th = data.get("alert_thresholds") or {}
if "hold" not in th or not th.get("cpu_pct"):
    sys.exit("collect #1: alert_thresholds incomplete")
PY
rc=$?
check_eq "collect #1: JSON parses with core keys" "0" "$rc"

run_interp "$ROOT/backend/collect.sh" >"$T/out2.json" 2>"$T/out2.err"
rc2=$?
check_eq "collect #2 (steady state): exits 0" "0" "$rc2"
python3 - "$T/out2.json" <<'PY'
import json, sys
json.load(open(sys.argv[1]))
PY
check_eq "collect #2 (steady state): JSON parses" "0" "$?"

# Tick-to-tick baselines live in the run dir, not the persistent data dir.
n=0
for f in cpu.state disk.state sample.t proc.state; do
  [ -s "$OMCONTROL_RUN_DIR/$f" ] && n=$((n + 1))
done
check_eq "collect: tick state written to the run dir" "4" "$n"
check_eq "collect: no tick state in the data dir" "0" \
  "$(find "$T" -maxdepth 1 \( -name 'cpu.state' -o -name 'proc.state' \) | wc -l | tr -d ' ')"

# Threshold selection flows from alert_prefs.json: a stored profile must be
# reflected in the resolved thresholds the collector emits.
export OMCONTROL_ALERT_PREFS="$T/alert_prefs.json"
run_interp "$ROOT/backend/alert-prefs.sh" set-profile severe >/dev/null 2>&1
run_interp "$ROOT/backend/collect.sh" >"$T/out3.json" 2>"$T/out3.err"
python3 - "$T/out3.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get("alert_profile") == "severe", data.get("alert_profile")
assert data["alert_thresholds"]["mem_pct"] == 75.0, data["alert_thresholds"]
PY
check_eq "collect: profile change flows into emitted thresholds" "0" "$?"
unset OMCONTROL_ALERT_PREFS

# App-exit detection (per-minute block): a name from the previous minute's
# snapshot that is gone now yields exactly one app_exit event; a name that is
# still running (PID 1 never exits) yields none.
PID1_NAME=$(cat /proc/1/comm 2>/dev/null)
# app_exit rows are "known" events: sql-ins.py drops them unless app_meta has
# a resolved publisher, so seed both names as resolved apps.
q "$OMCONTROL_DB" "INSERT OR REPLACE INTO app_meta (name, publisher, verified, source, updated)
  VALUES ('omc-test-gone', 'Test', 1, 'pacman', strftime('%s','now')),
         ('$PID1_NAME', 'Test', 1, 'pacman', strftime('%s','now'));"
printf '%s\n%s\n' "omc-test-gone" "$PID1_NAME" | LC_ALL=C sort -u >"$OMCONTROL_RUN_DIR/.last_names_min"
echo 0 >"$OMCONTROL_RUN_DIR/.omc_proc_min"
run_interp "$ROOT/backend/collect.sh" >/dev/null 2>"$T/out4.err"
check_eq "collect: app_exit logged for a vanished app" "1" \
  "$(q "$OMCONTROL_DB" "SELECT count(*) FROM events WHERE type='app_exit' AND app='omc-test-gone';")"
check_eq "collect: no app_exit for a still-running process" "0" \
  "$(q "$OMCONTROL_DB" "SELECT count(*) FROM events WHERE type='app_exit' AND app='$PID1_NAME';")"

# New-app detection: a name is a candidate on its first tick and a new app
# on the next tick it is still running, exactly once. A throwaway
# process under a unique 15-character name is the subject.
spawn_named "$T/omc-newapp-test"
NEWAPP_PID=$!
sleep 0.2
run_interp "$ROOT/backend/collect.sh" >"$T/na1.json" 2>/dev/null
run_interp "$ROOT/backend/collect.sh" >"$T/na2.json" 2>/dev/null
run_interp "$ROOT/backend/collect.sh" >"$T/na3.json" 2>/dev/null
kill "$NEWAPP_PID" 2>/dev/null
wait "$NEWAPP_PID" 2>/dev/null
python3 - "$T" <<'PY'
import json, os, sys
t = sys.argv[1]
names = lambda f: [a["name"] for a in json.load(open(os.path.join(t, f)))["new_apps"]]
lines = lambda f: open(os.path.join(t, f)).read().split("\n")
n = "omc-newapp-test"
assert n not in names("na1.json"), "promoted on first sight"
assert n in names("na2.json"), "not promoted on second sight"
assert n not in names("na3.json"), "promoted twice"
assert n in lines("apps_seen") and n not in lines("run/apps_cand"), "seen/cand lists"
assert sum(1 for l in lines("new_apps.log") if l.endswith(" " + n)) == 1, "new_apps.log"
PY
check_eq "collect: new app promoted once, on its second tick" "0" "$?"

# Transients are named with a `.<name>.$$` PID suffix, so any remaining file
# whose basename ends in a digit is an uncleaned temp. mindepth 1 keeps the
# temp dir itself (mktemp's random suffix can end in a digit) out of the scan.
left=$(find "$T" -mindepth 1 -maxdepth 1 -name '*[0-9]' | wc -l)
check_eq "collect: no transient temp files left behind" "0" "$left"

run_interp "$ROOT/backend/sample-json.sh" >"$T/sample.json" 2>"$T/sample.err"
rcs=$?
check_eq "sample-json: exits 0" "0" "$rcs"
if [ "$rcs" -eq 0 ]; then
  python3 - "$T/sample.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for key in ("cpu", "mem", "procs", "apps", "events", "alert_prefs",
            "alert_profile", "alert_thresholds"):
    if key not in data:
        sys.exit("sample-json: JSON missing key %r" % key)
if "hold" not in (data.get("alert_thresholds") or {}):
    sys.exit("sample-json: alert_thresholds incomplete")
PY
  check_eq "sample-json: JSON parses with core keys" "0" "$?"
else
  echo "  # sample-json stderr:"
  sed 's/^/  /' "$T/sample.err" 2>/dev/null
fi

if [ -f "$T/history.db" ]; then
  ok "collect: wrote to the isolated data directory only"
else
  fail "collect: wrote to the isolated data directory only"
fi

# No live cache: fall back to the snapshot and group only attributed rates.
OMCONTROL_RUN_DIR="$T/other-run"
sqlite3 "$OMCONTROL_DB" <<'SQL'
INSERT OR REPLACE INTO proc_history VALUES (strftime('%s','now'),
'[{"pid":1,"name":"Demo","nr":2,"nt":4},{"pid":2,"name":"demo","nr":7,"nt":1},{"pid":3,"name":"Idle","nr":0,"nt":0},{"pid":4,"name":"Unknown"}]');
SQL
run_interp "$ROOT/backend/sample-json.sh" >"$T/apps.json"
python3 - "$T/apps.json" <<'PY'
import json, sys
apps = {a['name']: a for a in json.load(open(sys.argv[1]))['apps']}
assert (apps['Demo'].get('nr'), apps['Demo'].get('nt')) == (9, 5)
assert apps['Idle']['nr'] == apps['Idle']['nt'] == 0
assert 'nr' not in apps['Unknown'] and 'nt' not in apps['Unknown']
PY
check_eq "apps: sum RX and TX by name, distinguish unknown from idle" 0 "$?"
OMCONTROL_RUN_DIR="$T/run"

# Event details must not borrow a sample outside the five-minute window.
q "$OMCONTROL_DB" "INSERT INTO metrics (ts, cpu_pct) VALUES (1000,10),(1300,99);"
context_cpu() {
  run_interp "$ROOT/backend/event-context.sh" "$1" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("state", {}).get("cpu", "absent"))'
}
check_eq "context: exact match beats the oldest sample" 99.0 "$(context_cpu 1300)"
check_eq "context: nearest earlier sample" 10.0 "$(context_cpu 1149)"
check_eq "context: tie prefers the newer sample" 99.0 "$(context_cpu 1150)"
check_eq "context: inclusive 300-second boundary" 99.0 "$(context_cpu 1600)"
check_eq "context: no stale sample" absent "$(context_cpu 1601)"
check_eq "context: no distant future sample" absent "$(context_cpu 699)"

# Independent resets, unequal intervals, and a cross-bucket interval.
base=$((($(date +%s) / 900 - 1) * 900))
sqlite3 "$OMCONTROL_DB" "DELETE FROM metrics;
  INSERT INTO metrics(ts,net_rx_bytes,net_tx_bytes,mem_total_mb,mem_used_mb) VALUES
  ($base,   9000000,8000000,100,10),
  ($base+2, 9002048,8004096,100,10),
  ($base+4,       0,8008192,100,10),
  ($base+8,   10240,      0,100,10),
  ($base+10,  14336,   4096,100,10);"
printf '0\n' >"$OMCONTROL_DB.rolls.stamp"
run_interp "$ROOT/backend/sample-json.sh" >"$T/rolls.json"
python3 - "$T/rolls.json" <<'PY'
import json, sys
sample = json.load(open(sys.argv[1]))
for key in ('history_1h', 'history_6h', 'history_1d'):
    rates = [(r['rx'], r['tx']) for r in sample[key]]
    assert rates == [(2, 2)] * (2 if key == 'history_1h' else 1), (key, rates)
PY
check_eq "history: time-weight adjacent deltas, skip each reset independently" 0 "$?"

# Pin only the input readings and clock in a throwaway collector. Exercise
# the real SQL batch without stressing the host or sleeping for the cooldown.
mkdir "$T/spikes"
for helper in "$ROOT"/backend/*.sh "$ROOT"/backend/*.py; do
  [ "${helper##*/}" = collect.sh ] || ln -s "$helper" "$T/spikes/"
done
awk '/^SQL="INSERT OR REPLACE INTO metrics/ {
  print "NOW=$TEST_TS CPU_PCT=$TEST_CPU MEM_TOTAL_KB=100 MEM_AVAIL_KB=$TEST_AVAIL"
} { print }' "$ROOT/backend/collect.sh" >"$T/spikes/collect.sh"
export OMCONTROL_DB="$T/spikes.db"
spike_tick() { TEST_TS=$1 TEST_CPU=$2 TEST_AVAIL=$3 run_interp "$T/spikes/collect.sh" >/dev/null; }
spikes() { q "$OMCONTROL_DB" "SELECT count(*) FROM events WHERE type='$1';"; }
check_run "spikes: below both thresholds" spike_tick 1000 94.9 9
check_eq "spikes: no early events" '0:0' "$(spikes cpu_spike):$(spikes mem_spike)"
check_run "spikes: both thresholds reached" spike_tick 1001 95.0 8
check_eq "spikes: CPU recorded" 1 "$(spikes cpu_spike)"
check_eq "spikes: memory recorded" 1 "$(spikes mem_spike)"
check_run "spikes: still hot" spike_tick 1030 99.0 2
check_eq "spikes: cooldown suppresses duplicates" '1:1' "$(spikes cpu_spike):$(spikes mem_spike)"
check_run "spikes: cooldown elapsed" spike_tick 1031 99.0 2
check_eq "spikes: record again after 30 seconds" '2:2' "$(spikes cpu_spike):$(spikes mem_spike)"
q "$OMCONTROL_DB" "CREATE TRIGGER reject_metric BEFORE INSERT ON metrics BEGIN SELECT RAISE(FAIL,'fixture'); END;"
spike_tick 1032 10.0 90 2>"$T/write.err"
check_eq "spikes: failed metrics write reported" 1 "$?"

# Expiry is strict: keep the exact cutoff and preserve names byte-for-byte.
q "$OMCONTROL_DB" "DROP TRIGGER reject_metric;
  INSERT INTO privacy_events(ts,device) VALUES (99,'camera'),(100,'camera'),(101,'camera');"
printf '101 Demo  App\n99 Old\n100 Boundary\n' >"$T/new_apps.log"
touch -d '2 hours ago' "$T/.omc_wal_on" "$OMCONTROL_RUN_DIR/.omc_ps.123" "$OMCONTROL_RUN_DIR/.omc_keep.123"
printf '0\n' >"$OMCONTROL_RUN_DIR/.omc_proc_min"
q "$OMCONTROL_DB" "INSERT INTO metrics(ts) VALUES ($((1209700 - 172801))),($((1209700 - 172800)));"
check_run "retention: tick at event cutoff" spike_tick $((1209600 + 100)) 10 90
check_eq "retention: samples older than two days go, the cutoff stays" "$((1209700 - 172800)),1209700" \
  "$(q "$OMCONTROL_DB" "SELECT group_concat(ts) FROM (SELECT ts FROM metrics ORDER BY ts);")"
check_run "cleanup: leave the persistent WAL marker alone" test -f "$T/.omc_wal_on"
check_run "cleanup: remove interrupted process scratch" test ! -e "$OMCONTROL_RUN_DIR/.omc_ps.123"
check_run "cleanup: ignore unrelated run files" test -e "$OMCONTROL_RUN_DIR/.omc_keep.123"
check_eq "retention: expired privacy rows only" '100,101' \
  "$(q "$OMCONTROL_DB" "SELECT group_concat(ts) FROM (SELECT ts FROM privacy_events WHERE device='camera' ORDER BY ts);")"
check_eq "retention: expired launches only" '101 Demo  App
100 Boundary' "$(awk '$1 <= 101' "$T/new_apps.log")"
printf '%s Current\n' "$(date +%s)" >>"$T/new_apps.log"
check_run "retention: CLI uses the same launch log policy" "$ROOT/omcontrol" prune --events 600
check_eq "retention: CLI retains current launch only" Current "$(awk '{print $2}' "$T/new_apps.log")"
REAL_NOW=$(date +%s)
q "$OMCONTROL_DB" "INSERT INTO metrics(ts) VALUES ($((REAL_NOW - 259200))),($((REAL_NOW - 86400)));"
"$ROOT/omcontrol" prune >/dev/null
check_eq "retention: CLI default keeps two days of samples" "$((REAL_NOW - 86400))" \
  "$(q "$OMCONTROL_DB" "SELECT group_concat(ts) FROM metrics;")"

# Record only df's arguments in a private copy; bootstrap pins PATH.
cp -R "$ROOT/backend" "$T/df-check"
cat >>"$T/df-check/bootstrap.sh" <<'STUB'
df() {
  printf '%s\n' "$*" >"$OMCONTROL_DATA_DIR/df.args"
  command df "$@"
}
STUB
run_interp "$T/df-check/collect.sh" >/dev/null
check_eq "collect: df skips network mounts and firmware variables" "-P -l -x efivarfs" "$(cat "$T/df.args")"

python3 "$DIR/diagnostics.py"
check_eq "diagnostics: pressure, collector cost and quiet system markers" 0 "$?"

# Arguments reach shell arithmetic and SQL: anything but digits is refused.
# (bash evaluates x[$(command)] inside $(( )).)
HOSTILE="x[\$(touch $T/arith.ran)]1"
check_eq "arguments: procs-at answers a hostile timestamp with nothing" "[]" \
  "$(run_interp "$ROOT/backend/procs-at.sh" "$HOSTILE" 2>/dev/null)"
check_eq "arguments: procs-at answers a quoted SQL fragment with nothing" "[]" \
  "$(run_interp "$ROOT/backend/procs-at.sh" "1 OR 1=1" 2>/dev/null)"
"$ROOT/omcontrol" procs-at "$HOSTILE" >/dev/null 2>&1
"$ROOT/omcontrol" top --history "$HOSTILE" >/dev/null 2>&1
"$ROOT/omcontrol" history --seconds "$HOSTILE" >/dev/null 2>&1
check_run "arguments: no hostile argument was evaluated" test ! -e "$T/arith.ran"
q "$OMCONTROL_DB" "INSERT OR REPLACE INTO proc_history VALUES (5000, '[{\"pid\":1}]');"
check_eq "arguments: procs-at still finds the nearest snapshot" '[{"pid":1}]' \
  "$(run_interp "$ROOT/backend/procs-at.sh" 5100)"

# Python given its script on stdin puts the current directory first on its
# module path. The bar runs every helper from $HOME, and the CLI runs wherever
# it is typed: a stray json.py there must never be loaded.
mkdir "$T/cwd"
for mod in json sqlite3 fnmatch pathlib; do
  printf 'open(%s, "a").write("%s\\n")\nraise ImportError("planted")\n' "'$T/planted.log'" "$mod" >"$T/cwd/$mod.py"
done
rm -f "$OMCONTROL_RUN_DIR/.omc_proc_min"
(
  cd "$T/cwd" || exit 1
  export OMCONTROL_RULES="$T/cwd-rules.json"
  run_interp "$ROOT/backend/collect.sh"
  run_interp "$ROOT/backend/sample-json.sh"
  run_interp "$ROOT/backend/unread.sh"
  run_interp "$ROOT/backend/alert-prefs.sh" get
  run_interp "$ROOT/backend/app-stats.sh" omc-none
  run_interp "$ROOT/backend/app-net.sh" sh
  run_interp "$ROOT/backend/event-context.sh" 1 omc-none app_exit
  run_interp "$ROOT/backend/app-action.sh" enable omc-none
  run_interp "$ROOT/backend/match-pids.sh" omc-none
  run_interp "$ROOT/backend/enforce.sh" --dry-run
  for cmd in status "status --json" top "history cpu --format json" "rules list" "events list"; do
    # shellcheck disable=SC2086
    "$ROOT/omcontrol" $cmd
  done
) >/dev/null 2>&1
check_eq "isolation: no helper loads a module from the current directory" "" \
  "$(sort -u "$T/planted.log" 2>/dev/null | tr '\n' ' ')"
check_eq "isolation: every inline python runs isolated" "" \
  "$(grep -n 'python3 \(-[A-Za-z]* \)*-\( \|$\)\|python3 -c' "$ROOT"/backend/*.sh "$ROOT/omcontrol" "$ROOT/omcontrol-poll.sh" |
    grep -v 'python3 -I' | cut -d: -f1,2 | sed "s|$ROOT/||" | tr '\n' ' ')"

finish
