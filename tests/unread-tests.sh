#!/bin/sh
# unread.sh (the bar bell) in an isolated data and run directory:
#
#   * unread events and privacy starts count only for enabled sensitivities
#   * the answer is cached in the run dir and served from it while the
#     inputs are unchanged (no python start)
#   * each input invalidates the cache: marking events read, the last-read
#     mark for privacy rows, and the prefs
#
# Run via tests/run-tests.sh, or directly: ./tests/unread-tests.sh

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)
. "$DIR/lib.sh"

TMPROOT="${TMPDIR:-/tmp}"
T=$(mktemp -d "$TMPROOT/omc-unread.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

export OMCONTROL_DATA_DIR="$T"
export OMCONTROL_DB="$T/history.db"
export OMCONTROL_RUN_DIR="$T/run"
export OMCONTROL_ALERT_PREFS="$T/alert_prefs.json"

sqlite3 "$OMCONTROL_DB" "
CREATE TABLE events (id INTEGER PRIMARY KEY, ts INTEGER, type TEXT, app TEXT, publisher TEXT, msg TEXT, read INTEGER DEFAULT 0);
CREATE TABLE privacy_events (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, action TEXT, device TEXT, name TEXT, pid INTEGER);
INSERT INTO events (ts, type, app, msg) VALUES (100, 'app_launch', 'a', 'x'), (101, 'app_launch', 'b', 'y');
INSERT INTO privacy_events (ts, action, device, name, pid) VALUES (200, 'start', 'microphone', 'rec', 1);"
echo '{"enabled": true, "types": {"New App Launch": "notify", "Mic or Cam Access": "notify"}}' >"$OMCONTROL_ALERT_PREFS"

run() { run_interp "$ROOT/backend/unread.sh" 2>/dev/null; }

check_eq "unread: events and privacy starts counted, privacy color wins" \
  '{"count": 3, "color": "danger"}' "$(run)"
if [ -s "$OMCONTROL_RUN_DIR/unread.cache" ]; then ok "unread: answer cached in the run dir"; else fail "unread: answer cached in the run dir"; fi

# Unchanged inputs are served from the cache: plant a marker answer under
# the current key and expect it back.
KEY=$(sed -n 1p "$OMCONTROL_RUN_DIR/unread.cache")
printf '%s\n%s\n' "$KEY" '{"count": 99, "color": "dim"}' >"$OMCONTROL_RUN_DIR/unread.cache"
check_eq "unread: unchanged inputs served from the cache" '{"count": 99, "color": "dim"}' "$(run)"

sqlite3 "$OMCONTROL_DB" "UPDATE events SET read=1 WHERE app='a';"
check_eq "unread: marking an event read invalidates the cache" \
  '{"count": 2, "color": "danger"}' "$(run)"

echo 300 >"$T/events_lastread_ts"
check_eq "unread: last-read mark hides older privacy rows" \
  '{"count": 1, "color": "green"}' "$(run)"

echo '{"enabled": true, "types": {"New App Launch": "none"}}' >"$OMCONTROL_ALERT_PREFS"
check_eq "unread: a prefs change invalidates the cache" \
  '{"count": 0, "color": "dim"}' "$(run)"

printf '%s\n' '{"types":{"New App Launch":false}}' >"$OMCONTROL_ALERT_PREFS"
check_eq "unread: legacy false silences launches" '{"count": 0, "color": "dim"}' "$(run)"
printf '%s\n' '{"types":{"New App Launch":true}}' >"$OMCONTROL_ALERT_PREFS"
check_eq "unread: legacy true enables launches" '{"count": 1, "color": "green"}' "$(run)"
printf '%s\n' '{"enabled":"OFF","types":{"New App Launch":"notify"}}' >"$OMCONTROL_ALERT_PREFS"
check_eq "unread: master off matches toast gating" '{"count": 0, "color": "dim"}' "$(run)"
printf '0\n' >"$T/events_lastread_ts"
printf '%s\n' '{"types":{"Mic or Cam Access":false,"New App Launch":true}}' >"$OMCONTROL_ALERT_PREFS"
check_eq "unread: legacy false privacy rows do not raise priority" '{"count": 1, "color": "green"}' "$(run)"

# Upgrade an existing privacy log. The old timestamp covers just the first
# start; newer starts share both a timestamp and IDs with ordinary events.
. "$ROOT/backend/schema.sh"
printf '200\n' >"$T/events_lastread_ts"
printf '%s\n' '{"types":{"New App Launch":"notify","Mic or Cam Access":"notify"}}' >"$OMCONTROL_ALERT_PREFS"
sqlite3 "$OMCONTROL_DB" "PRAGMA user_version=5;
  INSERT INTO privacy_events (ts,action,device,name,pid) VALUES
    (201,'start','microphone','rec',1),(201,'start','camera','cam',2);"
check_run "events: upgrade legacy log" schema_repair "$OMCONTROL_DB" "$T"
check_eq "events: privacy flags added without dropping rows" 3 \
  "$(sqlite3 "$OMCONTROL_DB" 'SELECT count(*) FROM privacy_events WHERE read=0;' 2>/dev/null)"
events() { run_interp "$ROOT/backend/events.sh" "$@"; }
feed() {
  run_interp "$ROOT/backend/sample-json.sh" | python3 -c 'import json,sys
rows = json.load(sys.stdin)["events"]
print(" ".join(sorted("%s:%s:%s" % (e.get("source"),e["id"],e["read"]) for e in rows)))'
}
check_eq "events: source labels and old mark survive upgrade" \
  'event:1:1 event:2:0 privacy:1:1 privacy:2:0 privacy:3:0' "$(feed)"
check_eq "events: initial bell count" '{"count": 3, "color": "danger"}' "$(run)"
check_eq "events: acknowledge a single privacy row" ok "$(events read 2 privacy)"
check_eq "events: identical ID and timestamp do not alias" \
  'event:1:1 event:2:0 privacy:1:1 privacy:2:1 privacy:3:0' "$(feed)"
check_eq "events: single privacy read invalidates cache" '{"count": 2, "color": "danger"}' "$(run)"
events read 2 bogus >/dev/null 2>&1
check_eq "events: reject unknown source" 1 "$?"
events read bad privacy >/dev/null 2>&1
check_eq "events: reject invalid privacy ID" 1 "$?"
check_eq "events: invalid requests leave bell unchanged" '{"count": 2, "color": "danger"}' "$(run)"
check_eq "events: ordinary read" ok "$(events read 2 event)"
check_eq "events: only camera remains" '{"count": 1, "color": "danger"}' "$(run)"
check_eq "events: acknowledge all" ok "$(events read-all)"
check_eq "events: feed and bell agree after read-all" '{"count": 0, "color": "dim"}' "$(run)"
sqlite3 "$OMCONTROL_DB" "INSERT INTO privacy_events (ts,action,device,name,pid) VALUES (201,'start','camera','cam',2);"
check_eq "events: later insert in the same second is unread" '{"count": 1, "color": "danger"}' "$(run)"
check_eq "events: read-all does not advance the old timestamp" \
  'event:1:1 event:2:1 privacy:1:1 privacy:2:1 privacy:3:1 privacy:4:0' "$(feed)"
sqlite3 "$OMCONTROL_DB" "UPDATE events SET read=0 WHERE id=2;
  CREATE TRIGGER reject_read BEFORE UPDATE ON privacy_events BEGIN SELECT RAISE(FAIL,'fixture'); END;"
events read-all >/dev/null 2>&1
check_eq "events: read-all reports a failed privacy write" 1 "$?"
check_eq "events: failed read-all leaves ordinary rows untouched" 0 \
  "$(sqlite3 "$OMCONTROL_DB" 'SELECT read FROM events WHERE id=2;')"
check_eq "events: old read ID syntax still marks an ordinary event" ok "$(events read 2)"
check_eq "events: legacy read cannot change privacy flags" '{"count": 1, "color": "danger"}' "$(run)"

# Clearing one row: only that row of that source goes, and the bell follows.
events delete 4 bogus >/dev/null 2>&1
check_eq "events: delete rejects an unknown source" 1 "$?"
events delete "4 OR 1" privacy >/dev/null 2>&1
check_eq "events: delete rejects an invalid ID" 1 "$?"
check_eq "events: rejected deletes remove nothing" \
  'event:1:1 event:2:1 privacy:1:1 privacy:2:1 privacy:3:1 privacy:4:0' "$(feed)"
check_eq "events: delete one privacy row" ok "$(events delete 4 privacy)"
check_eq "events: bell drops the deleted unread row" '{"count": 0, "color": "dim"}' "$(run)"
check_eq "events: delete one ordinary row" ok "$(events delete 2 event)"
check_eq "events: same ID in the other source survives" \
  'event:1:1 privacy:1:1 privacy:2:1 privacy:3:1' "$(feed)"

finish
