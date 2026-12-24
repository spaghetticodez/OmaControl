#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl events — persistent audit-log interface.
# Usage: events.sh list [--limit N]|unread|read|delete <id> [event|privacy]|read-all|clear
DATA_DIR="${OMCONTROL_DATA_DIR:-$HOME/.local/share/omcontrol}"
DB="${OMCONTROL_DB:-$DATA_DIR/history.db}"
ACTION="$1"

if [ "$ACTION" = "list" ]; then
  LIMIT="${3:-200}"
  case "$LIMIT" in
    '' | *[!0-9]* | 0)
      echo "usage: events.sh list [--limit <positive integer>]" >&2
      exit 1
      ;;
  esac
  sqlite3 -cmd ".timeout 3000" "$DB" "
    SELECT '[' || group_concat(json_object('id', id, 'ts', ts, 'type', type, 'app', app,
                                           'publisher', publisher, 'msg', msg, 'read', read)) || ']'
    FROM (SELECT id, ts, type, app, publisher, msg, read FROM events ORDER BY id DESC LIMIT $LIMIT);" 2>/dev/null
  [ -z "$(sqlite3 -cmd '.timeout 3000' "$DB" 'SELECT 1 FROM events LIMIT 1;' 2>/dev/null)" ] && echo "[]"
  echo ""
elif [ "$ACTION" = "unread" ]; then
  sqlite3 -cmd ".timeout 3000" "$DB" "SELECT count(*) FROM events WHERE read=0;" 2>/dev/null
elif [ "$ACTION" = "read" ] || [ "$ACTION" = "delete" ]; then
  case "$2" in
    '' | *[!0-9]*)
      echo "usage: events.sh $ACTION <integer id>" >&2
      exit 1
      ;;
  esac
  case "${3-event}" in
    event) table=events ;;
    privacy) table=privacy_events ;;
    *) exit 1 ;;
  esac
  if [ "$ACTION" = "read" ]; then
    SQL="UPDATE $table SET read=1 WHERE id=$2;"
  else
    SQL="DELETE FROM $table WHERE id=$2;"
  fi
  sqlite3 -cmd ".timeout 3000" "$DB" "$SQL" 2>/dev/null || exit 1
  echo ok
elif [ "$ACTION" = "read-all" ]; then
  # Only acknowledge rows that exist now, not a later insert in this second.
  sqlite3 -bail -cmd ".timeout 3000" "$DB" "BEGIN IMMEDIATE;
    UPDATE events SET read=1 WHERE read=0;
    UPDATE privacy_events SET read=1 WHERE read=0;
    COMMIT;" 2>/dev/null || exit 1
  echo ok
elif [ "$ACTION" = "clear" ]; then
  sqlite3 -bail -cmd ".timeout 3000" "$DB" "BEGIN IMMEDIATE; DELETE FROM events; DELETE FROM privacy_events; COMMIT;" 2>/dev/null || exit 1
  echo ok
else
  echo "usage: events.sh <list|unread|read ID [event|privacy]|delete ID [event|privacy]|read-all|clear>" >&2
  exit 1
fi
