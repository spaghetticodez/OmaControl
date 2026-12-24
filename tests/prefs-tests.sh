#!/bin/sh
# prefs.py tests: schema validation/rejection and the flock + atomic-rename
# guarantee under concurrent writers and readers (a reader must never observe
# a torn document, and no write may be lost or corrupt the store).
#
# Run via tests/run-tests.sh, or directly: ./tests/prefs-tests.sh

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)
. "$DIR/lib.sh"

PREFS="$ROOT/backend/prefs.py"
TMPROOT="${TMPDIR:-/tmp}"
T=$(mktemp -d "$TMPROOT/omc-prefs.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

P="$T/barstats.json"

# --- corruption: a corrupt store must warn, quarantine a backup, and read {}
#     rather than silently passing bad state or being silently erased.
printf '{broken' >"$P"
python3 "$PREFS" read "$P" >"$T/corrupt-read.out" 2>"$T/corrupt-read.err"
check_eq "corrupt store: read degrades to empty" "{}" "$(cat "$T/corrupt-read.out")"
if [ -f "$P.corrupt" ]; then
  ok "corrupt store: backup preserved at \$P.corrupt"
else
  fail "corrupt store: backup preserved at \$P.corrupt"
fi
if grep -q "corrupt" "$T/corrupt-read.err" 2>/dev/null; then
  ok "corrupt store: warns on stderr"
else
  fail "corrupt store: warns on stderr"
fi
printf '{"mode":"bogus"}' >"$P"
python3 "$PREFS" read "$P" >"$T/corrupt2.out" 2>"$T/corrupt2.err"
check_eq "schema-invalid store: read degrades to empty" "{}" "$(cat "$T/corrupt2.out")"
if grep -q "corrupt" "$T/corrupt2.err" 2>/dev/null; then
  ok "schema-invalid store: warns on stderr"
else
  fail "schema-invalid store: warns on stderr"
fi
rm -f "$P" "$P.corrupt"
python3 "$PREFS" read "$P" >"$T/absent.out" 2>"$T/absent.err"
check_eq "absent store: silent empty read" "{}" "$(cat "$T/absent.out")"
check_eq "absent store: no warning on stderr" "" "$(cat "$T/absent.err")"
check_eq "absent store: no backup quarantined" "" "$([ -f "$P.corrupt" ] && echo yes)"

# --- input validation -------------------------------------------------------
printf 'not json' | python3 "$PREFS" write "$P" >/dev/null 2>&1
check_eq "invalid JSON: rejected (exit 1)" "1" "$?"

printf '{"mode":"bogus"}' | python3 "$PREFS" write "$P" >/dev/null 2>&1
check_eq "bad mode: rejected (exit 2)" "2" "$?"

printf '{"stats":[123]}' | python3 "$PREFS" write "$P" >/dev/null 2>&1
check_eq "bad stat entry: rejected (exit 2)" "2" "$?"

printf '{"stats":["cpu"],"mode":"name","barShowBell":true,"perProcNet":1}' |
  python3 "$PREFS" write "$P" >"$T/ok.out" 2>&1
check_eq "valid payload: accepted (exit 0)" "0" "$?"
check_eq "valid payload: prints ok" "ok" "$(cat "$T/ok.out")"

# --- concurrency ------------------------------------------------------------
# 30 writers race 30 readers through one prefs file. flock serializes the
# writers and the atomic rename means a reader observes either the previous or
# the new document, never a partial one.
: >"$T/reads"
(
  n=0
  while [ "$n" -lt 30 ]; do
    python3 "$PREFS" read "$P" >>"$T/reads" 2>/dev/null
    n=$((n + 1))
  done
) &
reader=$!

n=0
while [ "$n" -lt 30 ]; do
  printf '{"stats":["s%d"],"mode":"name"}' "$n" |
    python3 "$PREFS" write "$P" >/dev/null 2>&1 &
  n=$((n + 1))
done

wait "$reader" 2>/dev/null
wait 2>/dev/null

python3 - "$T/reads" "$P" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1]) if l.strip()]
assert len(lines) >= 15, "too few concurrent reads observed: %d" % len(lines)
for l in lines:
    json.loads(l)
final = json.load(open(sys.argv[2]))
assert final["mode"] == "name", final
assert isinstance(final["stats"], list) and final["stats"][0].startswith("s"), final
PY
check_eq "concurrent writers/readers: no torn reads, valid final file" "0" "$?"

# Hold the same lock as another writer. The bell setter must read *after*
# that writer publishes its change, not just wait to rename a stale copy.
export OMCONTROL_DATA_DIR="$T" OMCONTROL_BAR_PREFS="$P"
python3 - "$P" "$ROOT/backend/bar-prefs.sh" "$OMC_TEST_SH" <<'PY'
import fcntl, json, pathlib, subprocess, sys
p = pathlib.Path(sys.argv[1])
with open(str(p) + '.lock', 'a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    child = subprocess.Popen(sys.argv[3].split() + [sys.argv[2], 'set-show-bell', 'off'], stdout=subprocess.PIPE)
    try:
        child.wait(timeout=0.4)
        raise AssertionError('setter ignored the lock')
    except subprocess.TimeoutExpired:
        pass
    p.write_text('{"mode":"none","showBuyButton":false,"extra":42}')
assert child.wait(timeout=5) == 0
assert json.loads(p.read_text()) == dict(mode='none', showBuyButton=False, extra=42, barShowBell=False)
PY
check_eq "bell: read under lock, preserve concurrent fields and opt-out" 0 "$?"
printf '{"mode":"name"}' | python3 "$PREFS" merge "$P" >/dev/null
check_eq "merge: valid field patch accepted" 0 "$?"
printf '{"mode":"bogus"}' | python3 "$PREFS" merge "$P" >/dev/null 2>&1
check_eq "merge: invalid patch rejected" 2 "$?"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == dict(mode="name",showBuyButton=False,extra=42,barShowBell=False)' "$P"
check_eq "merge: no stale full-document replacement" 0 "$?"
# The collector engine switch: a strict boolean, kept by unrelated edits.
printf '{"residentCollector":"yes"}' | python3 "$PREFS" merge "$P" >/dev/null 2>&1
check_eq "engine: non-boolean switch rejected" 2 "$?"
printf '{"residentCollector":true}' | python3 "$PREFS" merge "$P" >/dev/null
run_interp "$ROOT/backend/bar-prefs.sh" set-show-bell on >/dev/null
python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); assert d["residentCollector"] is True and d["barShowBell"] is True, d' "$P"
check_eq "engine: switch survives another setter" 0 "$?"

finish
