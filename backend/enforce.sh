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

# Rows accumulate here and are flushed to sql-ins.py once, after the loop.
LFILE=$(mktemp /tmp/omc_lblock.XXXXXX)

log_block() {
  pid="$1"
  name="$2"
  pattern="$3"
  printf 'event\t%s\tpublisher_block\t%s\tOmaControl\tBlocked forbidden app: %s (%s)\t0\n' \
    "$NOW" "$name" "$name" "$pattern" >>"$LFILE"
}

TMP=$(mktemp /tmp/omc_rules.XXXXXX)
KFILE=$(mktemp /tmp/omc_killed.XXXXXX)
EFILE=$(mktemp /tmp/omc_errors.XXXXXX)
PFILE=$(mktemp /tmp/omc_pfile.XXXXXX)
trap 'rm -f "$TMP" "$KFILE" "$EFILE" "$LFILE" "$PFILE"' EXIT INT TERM

# One python pass parses the rules, applies the protected list and matches
# app rules against /proc (comm OR the full exe basename: comm is cut to 15
# characters). No per-process forks, so the bar can afford it every tick.
# Deliberately no command-line matching: argv can merely mention a name.
# Output lines: protected|<pattern>  app|<pattern>|<pid>|<name>
python3 - "$RULES_FILE" "$SELF_DIR/protected-names" "$$" "${DRY_RUN:-0}" "${APPS_ONLY:-0}" "$KFILE" "$EFILE" >"$TMP" <<'PY'
import fnmatch, json, os, sys

rules_path, prot_path, parent = sys.argv[1], sys.argv[2], sys.argv[3]
dry, apps_only = sys.argv[4] == "1", sys.argv[5] == "1"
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
    with open(sys.argv[6], 'a') as done, open(sys.argv[7], 'a') as errors:
        reconcile(services, protected, dry, done, errors)

if apps and not dry:
    skip = {"1", parent, str(os.getpid()), str(os.getppid())}
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or pid in skip:
            continue
        try:
            with open("/proc/%s/comm" % pid) as f:
                comm = f.read().rstrip("\n")
        except OSError:
            continue
        try:
            exe = os.path.basename(os.readlink("/proc/%s/exe" % pid))
        except OSError:
            exe = ""
        hit = comm if comm in apps else (exe if exe in apps else "")
        # Re-check the actual process: an unprotected rule name must not
        # reach a protected process through its other name.
        if not hit or protected(comm) or (exe and protected(exe)):
            continue
        print("app|%s|%s|%s" % (hit, pid, clean(exe) or "unknown"))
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
      printf '%s|%s|%s\n' "$pid" "$name" "$pattern" >>"$PFILE"
      ;;
  esac
done <"$TMP"

# Reap collected app-match targets with a SIGTERM grace before SIGKILL:
# a well-behaved app exits on TERM (a user kill, a rule, whatever), and only
# survivors after the grace get the SIGKILL. Every target is logged and
# reported, whether TERM or KILL ended it.
if [ -z "$DRY_RUN" ] && [ -s "$PFILE" ]; then
  while IFS='|' read -r pid name pat; do
    [ -z "$pid" ] && continue
    kill -TERM "$pid" 2>/dev/null
  done <"$PFILE"
  sleep 1
  while IFS='|' read -r pid name pat; do
    [ -z "$pid" ] && continue
    [ -d "/proc/$pid" ] && kill -KILL "$pid" 2>/dev/null
    log_block "$pid" "$name" "$pat"
    printf '%s\n' "{\"pid\":$pid,\"name\":\"$name\",\"pattern\":\"$pat\"}" >>"$KFILE"
  done <"$PFILE"
fi

# Flush audit rows through the parameterized writer (one transaction).
if [ -s "$LFILE" ]; then
  OMCONTROL_DB="$DB" python3 "$(dirname "$0")/sql-ins.py" <"$LFILE" 2>/dev/null
fi
KILLED_LIST="$(paste -sd, "$KFILE" 2>/dev/null)"
ERRORS_LIST="$(paste -sd, "$EFILE" 2>/dev/null)"
cat <<ENDJSON
{"killed":[$KILLED_LIST],"errors":[$ERRORS_LIST]}
ENDJSON
