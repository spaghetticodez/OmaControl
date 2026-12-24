#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/bootstrap.sh"
# OmaControl app-stats — aggregate per-app resource usage since tracking start,
# derived from the proc_history snapshots. Prints one JSON object:
#   {"name":..., "samples":N, "first_ts":S, "last_ts":S,
#    "max_cpu":maxPct,"avg_cpu":avgPct,"max_mem_pct":maxPct,"avg_mem_pct":avgPct,
#    "max_mem_mb":maxMB,"avg_mem_mb":avgMB,  (null without full RAM history)
#    "max_gpu":maxPct,"max_io_kbs":maxKBps}
DATA_DIR="${OMCONTROL_DATA_DIR:-$HOME/.local/share/omcontrol}"
DB="${OMCONTROL_DB:-$DATA_DIR/history.db}"
NAME="$1"

if [ -z "$NAME" ] || [ ! -f "$DB" ]; then
  echo '{}'
  exit 0
fi

LC_ALL=C NAME="$NAME" python3 -I - "$DB" "$SELF_DIR" <<'PY'
import json, os, sqlite3, sys
sys.path.insert(0, sys.argv[2])
from proc_history import samples

db, name = sys.argv[1], os.environ["NAME"]
cores = os.cpu_count() or 1
con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
n = 0
sum_cpu = sum_pct = sum_mb = 0.0
max_cpu = max_pct = max_mb = max_gpu = max_io = 0.0
complete_mb = True
for ts, p, pct, mb in samples(con):
    if p.get("name") != name:
        continue
    if not n:
        first_ts = ts
    last_ts = ts
    n += 1
    cpu = p.get("cpu") or 0
    sum_cpu += cpu
    max_cpu = max(max_cpu, cpu)
    sum_pct += pct
    max_pct = max(max_pct, pct)
    if mb is None:
        complete_mb = False
    else:
        sum_mb += mb
        max_mb = max(max_mb, mb)
    max_gpu = max(max_gpu, p.get("gpu") or 0)
    max_io = max(max_io, p.get("io_kbs") or 0)
if not n:
    print("{}"); raise SystemExit
out = {
    "name": name,
    "cores": cores,
    "samples": n,
    "first_ts": first_ts,
    "last_ts": last_ts,
    "max_cpu": round(max_cpu, 1),
    "avg_cpu": round(sum_cpu / n, 1),
    "max_mem_pct": round(max_pct, 1),
    "avg_mem_pct": round(sum_pct / n, 1),
    "max_mem_mb": round(max_mb, 1) if complete_mb else None,
    "avg_mem_mb": round(sum_mb / n, 1) if complete_mb else None,
    "max_gpu": round(max_gpu, 1),
    "max_io_kbs": round(max_io, 1),
}
print(json.dumps(out))
PY
