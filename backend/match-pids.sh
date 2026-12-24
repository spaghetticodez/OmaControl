#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# match-pids.sh <name> — print pids (one per line) whose process comm OR
# resolved exe basename equals <name>.
#
# comm (as shown by `ps -o comm` and /proc/<pid>/comm) is truncated to 15
# characters, so two long-lived binaries can collide on the same truncated
# name. The /proc/<pid>/exe symlink resolves to the real binary; matching the
# full basename catches processes whose comm was truncated, and is what rule
# matching should use everywhere (enforce.sh, app-action.sh).
NAME="$1"
[ -n "$NAME" ] || exit 0
python3 -I - "$SELF_DIR" "$NAME" <<'PY'
import fnmatch, pathlib, sys
sys.path.insert(0, sys.argv[1])
from process_targets import targets

with (pathlib.Path(sys.argv[1]) / 'protected-names').open() as f:
    patterns = [s.strip() for s in f if s.strip() and not s.lstrip().startswith('#')]

def protected(name):
    return not patterns or any(fnmatch.fnmatchcase(name, p) for p in patterns)

for pid, _, _ in targets({sys.argv[2]}, protected):
    print(pid)
PY
