#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl app-action — quick actions on a running app (by process name).
# Usage: app-action.sh <action> <name>
#   kill    -> SIGTERM all processes of this name (one-off)
#   killall -> SIGKILL all processes of this name (one-off)
#   stop    -> SIGSTOP (suspend)
#   cont    -> SIGCONT (resume)
#   fast    -> renice -5 (priority boost)
#   slow    -> renice +5 (priority drop)
#   disable -> persistent rule: kill now + enforce kill-on-launch from now on
#   enable  -> remove the persistent disable rule

DATA_DIR="${OMCONTROL_DATA_DIR:-$HOME/.local/share/omcontrol}"
RULES_FILE="${OMCONTROL_RULES:-$DATA_DIR/rules.json}"
DB="${OMCONTROL_DB:-$DATA_DIR/history.db}"
mkdir -p "$DATA_DIR"

ACTION="$1"
NAME="$2"
[ -n "$ACTION" ] && [ -n "$NAME" ] || {
  echo "usage: app-action.sh <kill|killall|stop|cont|fast|slow|disable|enable> <name>" >&2
  exit 1
}

# Session-critical processes (compositor, shell, audio, bus, portals, lock
# screen, ...) can't be killed, paused or blocked: doing so ends the session
# or locks the user out, and a disable rule would repeat it at every launch.
# Resume, priority changes and removing a rule stay allowed.
. "$SELF_DIR/protected.sh"
case "$ACTION" in
  kill | killall | stop | disable)
    if is_protected "$NAME"; then
      echo "refused: $NAME is a protected session process" >&2
      REFUSED=1
    fi
    ;;
esac

LOG_NAME=$(printf '%s' "$NAME" | tr -d '\000-\037\177')

log_event() {
  type="$1" msg="$2" now=""
  [ -f "$DB" ] || return 0
  now=$(date +%s)
  # Publisher is resolved from app_meta inside sql-ins.py (bound params).
  # Rows are tab-separated lines and a file name may hold tabs or newlines.
  printf 'event\t%s\t%s\t%s\t\t%s\t0\n' "$now" "$type" "$LOG_NAME" "$msg" |
    OMCONTROL_DB="$DB" python3 "$(dirname "$0")/sql-ins.py" 2>/dev/null
}

# Read-modify-write of rules.json, serialized with flock (a double-click or a
# GUI action racing enforce.sh/poll would otherwise clobber a concurrent write)
# and written atomically (tmp + rename).
rules_set_state() {
  {
    flock 9 || return 1
    python3 -I - "$RULES_FILE" "$NAME" "$1" <<'PY'
import json, os, sys
path, name, on = sys.argv[1], sys.argv[2], sys.argv[3] == "on"
try:
    with open(path) as f:
        data = json.load(f)
except FileNotFoundError:
    data = {"rules": []}
except (OSError, ValueError):
    sys.exit("cannot read rules file")
if not isinstance(data, dict) or not isinstance(data.get("rules"), list):
    sys.exit("invalid rules document")
rules = [r for r in data["rules"] if not (r.get("kind") == "app" and r.get("pattern") == name)]
if on:
    rules.append({"kind": "app", "pattern": name, "name": name, "action": "disable", "enabled": True})
data["rules"] = rules
os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp, path)
print("ok")
PY
  } 9>"$RULES_FILE.lock"
}

if [ -n "${REFUSED:-}" ]; then
  log_event "user_refused" "Refused to $ACTION $LOG_NAME: protected session process"
  exit 2
fi

case "$ACTION" in
  kill)
    PIDS=$(sh "$(dirname "$0")/match-pids.sh" "$NAME")
    [ -n "$PIDS" ] && kill -TERM $PIDS 2>/dev/null
    log_event "user_kill" "Terminated $LOG_NAME"
    ;;
  killall)
    PIDS=$(sh "$(dirname "$0")/match-pids.sh" "$NAME")
    [ -n "$PIDS" ] && kill -KILL $PIDS 2>/dev/null
    log_event "user_kill" "Force-killed $LOG_NAME"
    ;;
  stop)
    PIDS=$(sh "$(dirname "$0")/match-pids.sh" "$NAME")
    [ -n "$PIDS" ] && kill -STOP $PIDS 2>/dev/null
    log_event "user_pause" "Paused $LOG_NAME"
    ;;
  cont)
    PIDS=$(sh "$(dirname "$0")/match-pids.sh" "$NAME")
    [ -n "$PIDS" ] && kill -CONT $PIDS 2>/dev/null
    log_event "user_resume" "Resumed $LOG_NAME"
    ;;
  fast | slow)
    PIDS=$(sh "$SELF_DIR/match-pids.sh" "$NAME") || exit 1
    priority=5
    [ "$ACTION" = fast ] && priority=-5
    if [ -z "$PIDS" ] || ! renice -n "$priority" -p $PIDS >/dev/null 2>&1; then
      echo "could not change priority for $NAME" >&2
      exit 1
    fi
    log_event "user_priority" "Set nice value to $priority for $LOG_NAME"
    ;;
  disable)
    rules_set_state on || exit 1
    PIDS=$(sh "$(dirname "$0")/match-pids.sh" "$NAME")
    [ -n "$PIDS" ] && kill -KILL $PIDS 2>/dev/null
    log_event "user_disable" "Disabled $LOG_NAME (blocked from launching)"
    ;;
  enable)
    rules_set_state off || exit 1
    log_event "user_enable" "Re-enabled $LOG_NAME"
    ;;
  *)
    echo "unknown action: $ACTION" >&2
    exit 1
    ;;
esac
exit $?
