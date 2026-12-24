#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl enforcement engine — reads rules.json and enforces persistent rules.
# Usage: enforce.sh [--dry-run] [--apps]
#   kind=app,     action=disable -> kill any matching process (kill-on-launch)
#   kind=service, action=disable -> systemctl --user mask the unit (persistent)
#   (legacy kill rules are honoured as well)
#   --apps: kill-on-launch only (the bar runs this every tick). Service masks
#           are persistent and left alone, and it exits at once when no rule
#           is enabled.
# Names in protected-names (compositor, shell, audio, bus, ...) are never
# matched; a rule naming one is reported as an error instead.

DATA_DIR="${OMCONTROL_DATA_DIR:-$HOME/.local/share/omcontrol}"
RULES_FILE="${OMCONTROL_RULES:-$DATA_DIR/rules.json}"
DB="${OMCONTROL_DB:-$DATA_DIR/history.db}"
DRY_RUN=""
APPS_ONLY=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --apps) APPS_ONLY=1 ;;
  esac
done

if [ ! -f "$RULES_FILE" ]; then
  echo '{"killed":[],"errors":[]}'
  exit 0
fi
# Per-tick fast path: nothing enabled, nothing to do (a full run still has to
# unmask services whose rule was switched off, so this is --apps only).
if [ -n "$APPS_ONLY" ] && ! grep -q '"enabled"[[:space:]]*:[[:space:]]*true' "$RULES_FILE" 2>/dev/null; then
  echo '{"killed":[],"errors":[]}'
  exit 0
fi
NOW=$(date +%s)

# Serialize full runs before taking a rules snapshot. Never block bar ticks.
if [ -z "$APPS_ONLY" ] && [ -z "$DRY_RUN" ]; then
  exec 9>"$DATA_DIR/masked_services.lock" || exit 1
  flock -w 2 9 || exit 1
fi

# Scratch lives in the private run dir, not in a shared temp dir.
omc_run_dir
# Rows accumulate here and are flushed to sql-ins.py once, after the loop.
LFILE=$(mktemp "$OMCONTROL_RUN_DIR/.omc_enf_log.XXXXXX") || exit 1

log_block() {
  pid="$1"
  name="$2"
  pattern="$3"
  printf 'event\t%s\tpublisher_block\t%s\tOmaControl\tBlocked forbidden app: %s (%s)\t0\n' \
    "$NOW" "$name" "$name" "$pattern" >>"$LFILE"
}

trap 'rm -f "$TMP" "$KFILE" "$EFILE" "$LFILE"' EXIT INT TERM
TMP=$(mktemp "$OMCONTROL_RUN_DIR/.omc_enf_rules.XXXXXX") || exit 1
KFILE=$(mktemp "$OMCONTROL_RUN_DIR/.omc_enf_done.XXXXXX") || exit 1
EFILE=$(mktemp "$OMCONTROL_RUN_DIR/.omc_enf_err.XXXXXX") || exit 1

# One python pass parses the rules, applies the protected list and matches
# app rules against /proc (comm OR the full exe basename: comm is cut to 15
# characters). No per-process forks, so the bar can afford it every tick.
# Deliberately no command-line matching: argv can merely mention a name.
# Output lines: protected|<pattern>  app|<pattern>|<pid>|<name>
python3 -I - "$RULES_FILE" "$SELF_DIR/protected-names" "${DRY_RUN:-0}" "${APPS_ONLY:-0}" "$KFILE" "$EFILE" >"$TMP" <<'PY'
import fnmatch, json, os, sys

rules_path, prot_path, dry_flag, apps_flag, done_path, error_path = sys.argv[1:]
dry, apps_only = dry_flag == "1", apps_flag == "1"
try:
    with open(rules_path) as f:
        data = json.load(f)
    rules = data.get("rules") if isinstance(data, dict) else None
    if not isinstance(rules, list) or not all(isinstance(r, dict) for r in rules):
        raise ValueError
except (OSError, ValueError):
    sys.exit(1)

# Fail closed: without a readable protected list, everything is protected.
try:
    with open(prot_path) as f:
        prot = [l.strip() for l in f if l.strip() and not l.lstrip().startswith("#")]
    if not prot:
        raise OSError
    def protected(name):
        return any(fnmatch.fnmatchcase(name, p) for p in prot)
except OSError:
    def protected(name):
        return True

def clean(s):
    return "".join(c for c in s if c not in '|"\\' and ord(c) >= 32 and ord(c) != 127)

apps = set()
services = set()
for r in rules:
    if not isinstance(r.get("enabled", False), bool):
        sys.exit(1)
    kind = r.get("kind", "app")
    if kind not in ("app", "service") or (kind == "service" and "enabled" not in r):
        sys.exit(1)
    if not r.get("enabled"):
        continue
    if r.get("action") not in ("disable", "kill"):
        if kind == "service" and not apps_only:
            sys.exit(1)
        continue
    pat = r.get("pattern", "")
    if kind == "service":
        if apps_only:
            continue
        if not isinstance(pat, str) or not pat:
            sys.exit(1)
        services.add(pat)
    elif not isinstance(pat, str) or not pat or clean(pat) != pat:
        continue
    elif protected(pat):
        print("protected|%s" % pat)
    else:
        apps.add(pat)

if not apps_only:
    sys.path.insert(0, os.path.dirname(prot_path))
    from service_masks import reconcile
    with open(done_path, 'a') as done, open(error_path, 'a') as errors:
        reconcile(services, protected, dry, done, errors)

if apps and not dry:
    import signal, time
    sys.path.insert(0, os.path.dirname(prot_path))
    from process_targets import match, targets

    # Keep a handle across the grace period: a reused PID must never receive
    # the follow-up signal. Also recheck names in case the same task exec'd.
    pending = []
    for pid, hit, exe in targets(apps, protected):
        try:
            fd = os.pidfd_open(pid)
        except ProcessLookupError:
            continue
        if match(pid, {hit}, protected) != (hit, exe):
            os.close(fd)
            continue
        try:
            signal.pidfd_send_signal(fd, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            os.close(fd)
            continue
        pending.append((fd, pid, hit, exe))
        print("app|%s|%s|%s" % (hit, pid, clean(exe) or "unknown"))
    if pending:
        time.sleep(1)
    for fd, pid, hit, exe in pending:
        try:
            if match(pid, {hit}, protected) == (hit, exe):
                signal.pidfd_send_signal(fd, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        finally:
            os.close(fd)
PY
if [ "$?" -ne 0 ]; then
  echo '{"killed":[],"errors":[{"error":"cannot process rules or mask state"}]}'
  exit 1
fi

while IFS='|' read -r kind pattern pid name; do
  case "$kind" in
    protected)
      printf '%s\n' "{\"pattern\":\"$pattern\",\"error\":\"protected session process\"}" >>"$EFILE"
      ;;
    app)
      log_block "$pid" "$name" "$pattern"
      printf '%s\n' "{\"pid\":$pid,\"name\":\"$name\",\"pattern\":\"$pattern\"}" >>"$KFILE"
      ;;
  esac
done <"$TMP"

# Flush audit rows through the parameterized writer (one transaction).
if [ -s "$LFILE" ]; then
  OMCONTROL_DB="$DB" python3 "$(dirname "$0")/sql-ins.py" <"$LFILE" 2>/dev/null
fi
KILLED_LIST="$(paste -sd, "$KFILE" 2>/dev/null)"
ERRORS_LIST="$(paste -sd, "$EFILE" 2>/dev/null)"
cat <<ENDJSON
{"killed":[$KILLED_LIST],"errors":[$ERRORS_LIST]}
ENDJSON
