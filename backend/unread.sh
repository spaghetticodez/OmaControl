#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl unread count for the top-bar bell — events whose sensitivity mode
# is not "none", gated by the master Alerts ON/OFF flag.
DATA_DIR="${OMCONTROL_DATA_DIR:-$HOME/.local/share/omcontrol}"
DB="${OMCONTROL_DB:-$DATA_DIR/history.db}"
PREFS="${OMCONTROL_ALERT_PREFS:-$DATA_DIR/alert_prefs.json}"
BACKEND="$SELF_DIR"
LASTREAD_FILE="${DB%/*}/events_lastread_ts"

# The bar asks every tick, but the answer only changes with its inputs:
# unread events per type, privacy starts since the last-read mark, the prefs
# and this code. Key a run-dir cache on them (one read-only sqlite3 query),
# so python only starts when one of them changed.
omc_run_dir
CACHE="$OMCONTROL_RUN_DIR/unread.cache"
LR=""
[ -r "$LASTREAD_FILE" ] && IFS= read -r LR <"$LASTREAD_FILE"
case "$LR" in '' | *[!0-9]*) LR=0 ;; esac
EVENT_COUNTS="SELECT json_array('event', type, count(*)) FROM events WHERE read=0 GROUP BY type;"
PRIV_COUNTS="SELECT json_array('privacy', device, count(*)) FROM privacy_events WHERE action='start' AND ts > $LR"
# A v5 database may be polled before the first v6 collector tick.
Q=$(sqlite3 -readonly -cmd ".timeout 1500" "$DB" "$EVENT_COUNTS $PRIV_COUNTS AND read=0 GROUP BY device;" 2>/dev/null) ||
  Q=$(sqlite3 -readonly -cmd ".timeout 1500" "$DB" "$EVENT_COUNTS $PRIV_COUNTS GROUP BY device;" 2>/dev/null)
KEY=$({
  printf '%s\n' "$Q"
  cat "$PREFS" "$LASTREAD_FILE" "$SELF_DIR/unread.sh" "$SELF_DIR/omc_prefs.py" 2>/dev/null
} | cksum)
if [ -s "$CACHE" ]; then
  {
    IFS= read -r CACHED_KEY
    IFS= read -r CACHED_OUT
  } <"$CACHE"
  if [ "$CACHED_KEY" = "$KEY" ] && [ -n "$CACHED_OUT" ]; then
    printf '%s\n' "$CACHED_OUT"
    exit 0
  fi
fi

OUT=$(
  OMC_BACKEND="$BACKEND" OMC_COUNTS="$Q" python3 -I - "$PREFS" <<'PY'
import json, os, sys
sys.path.insert(0, os.environ["OMC_BACKEND"])
from omc_prefs import DEVICE_TO_SENS, KIND_TO_SENS, alerts_enabled, normalize_mode
prefs_path = sys.argv[1]
try:
    prefs = json.load(open(prefs_path))
except Exception:
    prefs = {"enabled": True, "types": {}}
if not isinstance(prefs, dict) or not alerts_enabled(prefs):
    print(json.dumps({"count": 0, "color": "dim"}))
    raise SystemExit
types = prefs.get("types", {})
# DB "type"/"device" -> alert sensitivity label is shared via omc_prefs
# (same table sql-ins.py uses for toast gating).
# Map sensitivity label → chart color token (matches HistoryGraph.evColor).
COLORS = {
    "App Exit": "dim",
    "New App Launch": "green",
    "Mic or Cam Access": "danger", "Location Tracking": "danger",
    "Unsigned App Launch": "danger", "New Suspicious App": "danger",
    "Service Change": "accent", "New Service Launch": "accent",
    "App Update": "accent",
}
PRIORITY = ["danger", "green", "accent", "dim"]

# Count the exact snapshot used for the cache key, not a second DB read.
top = "dim"
total = 0
for line in os.environ["OMC_COUNTS"].splitlines():
    source, kind, count = json.loads(line)
    mapping = DEVICE_TO_SENS if source == "privacy" else KIND_TO_SENS
    sens = mapping.get(kind)
    if not sens or normalize_mode(types.get(sens), sens) == "none":
        continue
    total += count
    tok = COLORS.get(sens, "accent")
    if PRIORITY.index(tok) < PRIORITY.index(top):
        top = tok
print(json.dumps({"count": total, "color": top}))
PY
)
printf '%s\n' "$OUT"
case "$OUT" in
  '{'*) printf '%s\n%s\n' "$KEY" "$OUT" >"$CACHE" 2>/dev/null ;;
esac
