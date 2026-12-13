#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl bar preferences. Usage: bar-prefs.sh set-show-bell <on|off>
# ALL writes go through the shared prefs.py store (flock + fsync + atomic
# rename + schema validation) so bar and app-window writers can't race.
case "${1:-}:${2:-}" in
  set-show-bell:on) value=true ;;
  set-show-bell:off) value=false ;;
  *)
    echo "usage: bar-prefs.sh set-show-bell <on|off>" >&2
    exit 1
    ;;
esac
printf '{"barShowBell":%s}\n' "$value" | "$SELF_DIR/prefs.py" merge
