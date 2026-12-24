#!/bin/sh
# enforce.sh tests: the unit-state capture used when masking (mocked systemctl,
# since enforce.sh's hardened PATH and systemctl's real exit codes would make a
# live call environment-dependent) and the --dry-run JSON contract, which never
# masks, kills, or touches anything outside the temp data directory.
#
# Run via tests/run-tests.sh, or directly: ./tests/enforce-tests.sh

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)
. "$DIR/lib.sh"

ENFORCE="$ROOT/backend/enforce.sh"
STATE_SH="$ROOT/backend/unit-state.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/omc-enforce.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

# --- unit-state capture with a mocked systemctl -----------------------------
# systemctl --user is-active prints the state and exits nonzero for inactive
# units; a naive `|| echo unknown` fallback appends a second line (raw newline).
# unit-state.sh resolves `systemctl` through PATH, so shadow it with a stub
# that reproduces the three real-world branches.
FAKE="$T/bin"
mkdir -p "$FAKE"
cat >"$FAKE/systemctl" <<'STUB'
#!/bin/sh
u=
for a in "$@"; do u=$a; done
case "$u" in
  active.service) echo active; exit 0 ;;
  inactive.service) echo inactive; exit 1 ;;
  silent.service) exit 3 ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$FAKE/systemctl"

check_eq "state: active unit printed once" \
  "active" "$(PATH="$FAKE:$PATH" sh "$STATE_SH" active.service)"
check_eq "state: inactive unit is one line (no unknown fallback)" \
  "inactive" "$(PATH="$FAKE:$PATH" sh "$STATE_SH" inactive.service)"
check_eq "state: silent failure falls back to unknown" \
  "unknown" "$(PATH="$FAKE:$PATH" sh "$STATE_SH" silent.service)"

# Every branch must emit exactly one line regardless of systemctl's exit code.
PATH="$FAKE:$PATH"
for u in active.service inactive.service silent.service; do
  n=$(sh "$STATE_SH" "$u" | wc -l)
  check_eq "state: $u output is exactly one line" "1" "$n"
done

# --- enforce.sh --dry-run JSON contract --------------------------------------
# Dry-run skips mask/stop/unmask and process kills; the only systemctl access
# is the read-only is-active state probe.
RULES="$T/rules.json"
cat >"$RULES" <<'EOF'
{"rules":[
  {"kind":"service","action":"disable","pattern":"omc-test-unit.service","enabled":true},
  {"kind":"service","action":"disable","pattern":"../evil.service","enabled":true},
  {"kind":"app","action":"kill","pattern":"definitelyNotRunning","enabled":true},
  {"kind":"service","action":"disable","pattern":"omc-disabled.service","enabled":false}
]}
EOF

OMCONTROL_DATA_DIR="$T/data" OMCONTROL_RULES="$RULES" OMCONTROL_DB="$T/data/history.db" \
  HOME="$T" sh "$ENFORCE" --dry-run >"$T/out.json" 2>"$T/err.txt"
check_eq "enforce --dry-run: exits 0" "0" "$?"

python3 - "$T/out.json" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
d = json.loads(raw)
assert set(d) == {"killed", "errors"}, d
units = [j for j in d["killed"] if "unit" in j and j.get("masked") == "yes"]
assert len(units) == 1, d
state = units[0]["state"]
# The masked stub is not on enforce.sh's hardened PATH, so this is the real
# systemctl — whatever it reports, it must be one bare token: a raw newline
# would both break this check and have made json.loads reject the document.
assert isinstance(state, str) and "\n" not in state and state, state
errs = d["errors"]
assert any(j.get("unit") == "../evil.service" and "error" in j for j in errs), errs
# The disabled rule and the app-kill rule must not produce enforcement entries.
assert len(d["killed"]) == 1, d
PY
check_eq "enforce --dry-run: JSON contract, single-line state, safe" "0" "$?"

# Nothing may have been written into the real data dirs.
if [ -e "$T/data/masked_services" ]; then
  fail "enforce --dry-run: left a masked_services artifact"
else
  ok "enforce --dry-run: left no masked_services artifact"
fi

# --- protected session processes -------------------------------------------
SELF_DIR="$ROOT/backend"
. "$ROOT/backend/protected.sh"
for n in Hyprland quickshell pipewire wireplumber systemd systemd-logind \
  xdg-desktop-por hyprlock dbus-broker-lau gnome-keyring-d \
  start-hyprland omarchy-launch- omarchy-system- omarchy-hyprlan omarchy-update \
  waitpid; do
  if is_protected "$n"; then ok "protected: $n"; else fail "protected: $n"; fi
done
for n in firefox omc-blocktest brave; do
  if is_protected "$n"; then fail "not protected: $n"; else ok "not protected: $n"; fi
done

# Rules naming protected processes or units are refused, never enforced.
cat >"$T/prot.json" <<'EOF'
{"rules":[
  {"kind":"app","action":"disable","pattern":"Hyprland","enabled":true},
  {"kind":"service","action":"disable","pattern":"wireplumber.service","enabled":true},
  {"kind":"service","action":"disable","pattern":"wayland-wm@hyprland.desktop.service","enabled":true},
  {"kind":"service","action":"disable","pattern":"omarchy-sleep-lock.service","enabled":true}
]}
EOF
OMCONTROL_DATA_DIR="$T/pdata" OMCONTROL_RULES="$T/prot.json" OMCONTROL_DB="$T/pdata/history.db" \
  HOME="$T" sh "$ENFORCE" --dry-run >"$T/prot.out" 2>/dev/null
python3 - "$T/prot.out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["killed"] == [], d
errs = {e.get("pattern"): e.get("error") for e in d["errors"]}
assert errs.get("Hyprland") == "protected session process", d
assert errs.get("wireplumber.service") == "protected session process", d
assert errs.get("wayland-wm@hyprland.desktop.service") == "protected session process", d
assert errs.get("omarchy-sleep-lock.service") == "protected session process", d
PY
check_eq "enforce: protected app and service rules refused" "0" "$?"

# app-action refuses to kill or disable a protected name, and writes no rule.
# (agetty is root-owned, so even a broken guard could not kill it here.)
AA="$T/aa"
mkdir -p "$AA"
for act in kill disable stop; do
  OMCONTROL_DATA_DIR="$AA" OMCONTROL_RULES="$AA/rules.json" OMCONTROL_DB="$AA/history.db" \
    HOME="$T" sh "$ROOT/backend/app-action.sh" "$act" agetty >/dev/null 2>&1
  check_eq "app-action $act: protected name refused (exit 2)" "2" "$?"
done
if [ -e "$AA/rules.json" ]; then
  fail "app-action disable: no rule written for a protected name"
else
  ok "app-action disable: no rule written for a protected name"
fi

# The CLI and enforcer must use the same isolated store as app-action.
(
  unset OMCONTROL_RULES
  export HOME="$T" OMCONTROL_DATA_DIR="$AA" OMCONTROL_DB="$AA/history.db" OMCONTROL_RUN_DIR="$AA/run"
  printf '%s\n' '{"rules":[{"kind":"app","pattern":"agetty","action":"disable","enabled":true}]}' >"$AA/rules.json"
  "$ROOT/omcontrol" rules list | grep -q agetty &&
    run_interp "$ENFORCE" --dry-run | grep -q 'protected session process'
)
check_eq "rules: list and enforce default to the data directory" 0 "$?"
rules_cli() {
  HOME="$T" OMCONTROL_DATA_DIR="$AA" OMCONTROL_RULES="$AA/rules.json" OMCONTROL_DB="$AA/history.db" \
    "$ROOT/omcontrol" rules "$@" >"$T/cli.out" 2>"$T/cli.err"
}
rules_cli add agetty
check_eq "rules: propagate protected refusal" 2 "$?"
check_run "rules: no false success" test ! -s "$T/cli.out"
check_run "rules: refusal on stderr" grep -q refused "$T/cli.err"
check_run "rules: removal still allowed" rules_cli rm agetty
printf '{broken' >"$AA/rules.json"
rules_cli rm agetty
check_eq "rules: fail on unreadable document" 1 "$?"
check_eq "rules: preserve malformed data" '{broken' "$(cat "$AA/rules.json")"
printf '{"rules":[]}' >"$AA/rules.json"
mkdir "$AA/rules.json.tmp"
rules_cli rm agetty
check_eq "rules: propagate failed write" 1 "$?"

# Run with a private CLI and a deterministic absent shell, even on a desktop.
mkdir -p "$T/cli/backend"
cp "$ROOT/omcontrol" "$T/cli/"
cp "$ROOT/backend/bootstrap.sh" "$T/cli/backend/"
printf 'pgrep() { return 1; }\n' >>"$T/cli/backend/bootstrap.sh"
printf '#!/bin/sh\nexit 42\n' >"$T/cli/backend/app-action.sh"
chmod 700 "$T/cli/backend/app-action.sh"
HOME="$T" OMCONTROL_DATA_DIR="$AA" "$T/cli/omcontrol" app enable omc-fixture >/dev/null 2>&1
check_eq "CLI: non-IPC actions work without the shell" 42 "$?"
HOME="$T" OMCONTROL_DATA_DIR="$AA" "$T/cli/omcontrol" bogus >/dev/null 2>&1
check_eq "CLI: unknown command fails" 1 "$?"

# Refused renice must not produce a success record. Only stubs are called.
cp "$ROOT/backend/app-action.sh" "$ROOT/backend/protected.sh" "$ROOT/backend/protected-names" "$T/cli/backend/"
printf 'renice() { return 1; }\n' >>"$T/cli/backend/bootstrap.sh"
printf 'echo 99999999\n' >"$T/cli/backend/match-pids.sh"
for action in fast slow; do
  HOME="$T" OMCONTROL_DATA_DIR="$AA" OMCONTROL_DB="$AA/history.db" run_interp "$T/cli/backend/app-action.sh" "$action" omc-fixture >/dev/null 2>&1
  check_eq "app-action: report failed $action" 1 "$?"
done

# A matching comm must not override protection of the executable or ancestors.
cp -R "$ROOT/backend" "$T/guard"
spawn_named "$T/omc-guard-$$"
guard_pid=$!
sleep 0.1
basename "$(readlink "/proc/$guard_pid/exe")" >>"$T/guard/protected-names"
check_eq "match: protected executable behind another comm" "" "$(run_interp "$T/guard/match-pids.sh" "omc-guard-$$")"
kill "$guard_pid" 2>/dev/null
wait "$guard_pid" 2>/dev/null
if run_interp "$ROOT/backend/match-pids.sh" "$(cat /proc/$$/comm)" | grep -Fxq "$$"; then
  fail "match: exclude ancestors"
else
  ok "match: exclude ancestors"
fi

# The process changes identity during the TERM grace period. It must survive.
python3 - "$T" "$ENFORCE" <<'PY'
import json, os, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
name = 'omc' + str(os.getpid())
rules = root / 'grace.json'
rules.write_text(json.dumps({'rules': [{'action': 'disable', 'enabled': True, 'pattern': name}]}))
child = subprocess.Popen([sys.executable, '-c', '''
import pathlib, signal, sys
comm = pathlib.Path('/proc/self/comm')
signal.signal(signal.SIGTERM, lambda *_: comm.write_text('omc-renamed'))
comm.write_text(sys.argv[1])
print('ready', flush=True)
while True:
    signal.pause()
''', name], stdout=subprocess.PIPE)
try:
    assert child.stdout.readline() == b'ready\n'
    env = dict(os.environ, HOME=str(root), OMCONTROL_DATA_DIR=str(root),
               OMCONTROL_RULES=str(rules), OMCONTROL_DB=str(root / 'grace.db'))
    out = subprocess.check_output(['sh', sys.argv[2], '--apps'], env=env, timeout=8)
    assert [r['pid'] for r in json.loads(out)['killed']] == [child.pid]
    assert child.poll() is None and pathlib.Path(f'/proc/{child.pid}/comm').read_text().strip() == 'omc-renamed'
finally:
    if child.poll() is None:
        child.kill()
    child.wait()
# A stubborn target that still matches must not escape escalation.
child = subprocess.Popen([sys.executable, '-c', '''
import pathlib, signal, sys
signal.signal(signal.SIGTERM, signal.SIG_IGN)
pathlib.Path('/proc/self/comm').write_text(sys.argv[1])
print('ready', flush=True)
signal.pause()
''', name], stdout=subprocess.PIPE)
try:
    assert child.stdout.readline() == b'ready\n'
    subprocess.check_output(['sh', sys.argv[2], '--apps'], env=env, timeout=8)
    assert child.wait(timeout=2) == -9
finally:
    if child.poll() is None:
        child.kill()
    child.wait()
PY
check_eq "enforce: recheck the match before escalation" 0 "$?"

# --- kill-on-launch (--apps, as the bar runs it every tick) ------------------
# A throwaway process under a unique name is the only possible target.
spawn_named "$T/omc-blocktest"
VICTIM=$!
cat >"$T/apps.json" <<'EOF'
{"rules":[
  {"kind":"app","action":"disable","pattern":"omc-blocktest","enabled":true},
  {"kind":"service","action":"disable","pattern":"omc-svc-test.service","enabled":true}
]}
EOF
OMCONTROL_DATA_DIR="$T/kdata" OMCONTROL_RULES="$T/apps.json" OMCONTROL_DB="$T/kdata/history.db" \
  HOME="$T" sh "$ENFORCE" --apps >"$T/apps.out" 2>/dev/null
wait "$VICTIM" 2>/dev/null
if kill -0 "$VICTIM" 2>/dev/null; then
  kill "$VICTIM" 2>/dev/null
  fail "enforce --apps: disabled app was killed"
else
  ok "enforce --apps: disabled app was killed"
fi
python3 - "$T/apps.out" "$VICTIM" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
# Reported even though SIGTERM alone ended it; services untouched in --apps.
assert [k.get("pid") for k in d["killed"]] == [int(sys.argv[2])], d
assert not any("unit" in k for k in d["killed"]), d
PY
check_eq "enforce --apps: kill reported, service rules left alone" "0" "$?"
if [ -e "$T/kdata/masked_services" ]; then
  fail "enforce --apps: no service mask bookkeeping"
else
  ok "enforce --apps: no service mask bookkeeping"
fi

# Fast path: no enabled rule -> empty result straight away.
echo '{"rules":[{"kind":"app","action":"disable","pattern":"x","enabled":false}]}' >"$T/off.json"
check_eq "enforce --apps: nothing enabled, empty result" '{"killed":[],"errors":[]}' \
  "$(OMCONTROL_DATA_DIR="$T/odata" OMCONTROL_RULES="$T/off.json" HOME="$T" sh "$ENFORCE" --apps 2>/dev/null)"

# Full runs use a private backend copy: only its bootstrap sees the stub.
# No session locators, no real home or user unit directories.
S="$T/services"
mkdir -p "$S/bin" "$S/data" "$S/run" || exit 1
mkdir "$S/backend" && cp -R "$ROOT/backend/." "$S/backend/" || exit 1
printf '\nexport PATH="$HOME/bin:/usr/bin:/bin"\n' >>"$S/backend/bootstrap.sh" || exit 1
cat >"$S/bin/systemctl" <<'STUB'
#!/bin/sh
[ "$1" = --user ] || exit 90
for unit in "$@"; do :; done
printf '%s %s\n' "$2" "$unit" >>"$HOME/calls"
case "$2" in
  is-active)
    [ "$unit" != unknown.service ] || exit 1
    if [ "$unit" = idle.service ]; then echo inactive; exit 3; fi
    echo active
    ;;
  show)
    if [ "$unit" = external.service ] || [ -e "$HOME/$unit" ]; then echo masked; else echo loaded; fi
    ;;
  mask) [ "$unit" != failed.service ] || exit 1; touch "$HOME/$unit" ;;
  stop) [ "$unit" != partial.service ] ;;
  unmask) [ ! -e "$HOME/busy" ] || exit 1; rm -f "$HOME/$unit" ;;
  start|restart) exit 0 ;;
  *) exit 91 ;;
esac
STUB
chmod 700 "$S/bin/systemctl" || exit 1
services() {
  : >"$S/calls"
  HOME="$S" OMCONTROL_DATA_DIR="$S/data" OMCONTROL_RULES="$S/rules.json" OMCONTROL_DB="$S/data/history.db" \
    OMCONTROL_RUN_DIR="$S/run" run_interp "$S/backend/enforce.sh" "$@" >"$S/out"
}
tracked="$S/data/masked_services"
cat >"$S/rules.json" <<'EOF'
{"rules":[
  {"kind":"service","pattern":"first.service","action":"disable","enabled":true},
  {"kind":"service","pattern":"failed.service","action":"disable","enabled":true},
  {"kind":"service","pattern":"partial.service","action":"disable","enabled":true},
  {"kind":"service","pattern":"external.service","action":"disable","enabled":true}
]}
EOF
services
check_eq "services: first run tracks owned masks even when stop fails" 'first.service
partial.service' "$(sort "$tracked" 2>/dev/null)"
python3 - "$S" <<'PY'
import json, pathlib, sys
s = pathlib.Path(sys.argv[1])
out = json.loads((s/'out').read_text())
assert [r['unit'] for r in out['killed']] == ['first.service'], out
assert {'failed.service', 'partial.service'} <= {r['unit'] for r in out['errors']}
calls = (s/'calls').read_text()
assert 'stop failed.service' not in calls and 'mask external.service' not in calls
PY
check_eq "services: no false success, no stop after failed mask or adoption of external masks" 0 "$?"
printf 'first.service\npartial.service\n' >"$tracked"
printf '{broken' >"$S/rules.json"
services
check_run "services: malformed rules do not release masks" test ! -s "$S/calls"
printf '{"rules":[{"kind":"service","pattern":"first.service","enabled":true}]}' >"$S/rules.json"
services
check_run "services: incomplete enabled rule cannot release masks" test ! -s "$S/calls"
printf '{"rules":[]}' >"$S/rules.json"
services --apps
check_run "services: app tick ignores existing tracker" test ! -s "$S/calls"
services --dry-run
check_run "services: preview never releases masks" test ! -s "$S/calls"
touch "$S/busy"
services
check_eq "services: failed unmask retained for retry" 'first.service
partial.service' "$(sort "$tracked")"
check_eq "services: no restart after failed unmask" 0 "$(grep -Ec '^(start|restart) ' "$S/calls")"
rm -f "$S/busy"
services
check_eq "services: retry removes both masks" 2 "$(grep -c '^unmask ' "$S/calls")"
check_run "services: success clears tracking" test ! -s "$tracked"
printf '{"rules":[{"kind":"service","pattern":"idle.service","action":"disable","enabled":true}]}' >"$S/rules.json"
services
services
check_eq "services: no duplicate mask" 0 "$(grep -c '^mask ' "$S/calls")"
printf '{"rules":[]}' >"$S/rules.json"
services
check_eq "services: unmask without starting previously idle unit" 'unmask idle.service' "$(grep -E '^(start|restart|unmask) ' "$S/calls")"
printf 'stale.service\n' >"$tracked"
services
check_eq "services: stale tracker cannot start an externally unmasked unit" 0 "$(grep -Ec '^(start|restart|unmask) ' "$S/calls")"
check_run "services: retire stale ownership" test ! -s "$tracked"
printf '{"rules":[{"kind":"service","pattern":"unknown.service","action":"disable","enabled":true}]}' >"$S/rules.json"
services
check_eq "services: never mask or stop when current activity is unknown" 0 "$(grep -Ec '^(mask|stop) ' "$S/calls")"
printf '{"rules":[]}' >"$S/rules.json"
printf 'wireplumber.service\n--bad.service\n' >"$tracked"
services
check_run "services: never act on protected or invalid tracker entries" test ! -s "$S/calls"

# A file name may hold tabs and newlines; the audit log is tab-separated rows.
L="$T/logname"
mkdir "$L"
(. "$ROOT/backend/schema.sh" && schema_repair "$L/history.db" "$L")
FORGED=$(printf 'omc-x\tPublisher\nprivacy\t1\tstart\tcamera\tZoom\t1')
HOME="$T" OMCONTROL_DATA_DIR="$L" OMCONTROL_RULES="$L/rules.json" OMCONTROL_DB="$L/history.db" \
  run_interp "$ROOT/backend/app-action.sh" enable "$FORGED" >/dev/null 2>&1
check_eq "audit log: a name with tabs and newlines stays one row in its own field" \
  "1|0|omc-xPublisherprivacy1startcameraZoom1|Unknown" \
  "$(sqlite3 "$L/history.db" "SELECT (SELECT count(*) FROM events), (SELECT count(*) FROM privacy_events), app, publisher FROM events;")"

# Scratch files belong in the private run dir, not in a shared /tmp.
check_eq "scratch: no helper creates files in /tmp or an inherited TMPDIR" "" \
  "$(grep -n 'mktemp\|/tmp' "$ROOT"/backend/*.sh | grep -v 'mktemp "\$OMCONTROL_RUN_DIR/\|mktemp "\$_log\.' | cut -d: -f1,2 | sed "s|$ROOT/||" | tr '\n' ' ')"

finish
