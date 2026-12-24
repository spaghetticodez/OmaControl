#!/bin/sh
# Resident collector worker (backend/resident.py): the optional engine that
# keeps the process sampler and an NVML handle loaded between polls while
# collect.sh still does everything else. Each stage gets its own throwaway
# data, database and run directory, a fake /proc and a stubbed or absent
# nvidia-smi; NVML itself is a Python double.
#
# Run via tests/run-tests.sh, or directly: ./tests/resident-tests.sh

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$DIR/lib.sh"

T=$(mktemp -d "${TMPDIR:-/tmp}/omc-resident.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM

stage() {
  mkdir "$T/$1"
  OMCONTROL_DATA_DIR="$T/$1" python3 "$DIR/resident.py" "$1"
}

check_run "resident: same sample as the one-shot collector, closed request set" stage parity
check_run "resident: contention, failed writes, updates and deadlines end in a clean fallback" stage faults
check_run "resident: new apps from the worker's process list, ps when it has none" stage names
check_run "resident: NVML fast line, nvidia-smi fallback and paused retry" stage gpu

# The QML half needs a Quickshell runtime, which CI does not have.
if command -v qs >/dev/null 2>&1; then
  check_run "resident: QML supervisor with a real worker, offscreen" stage shell
else
  echo "# skipped: no Quickshell here (QML supervisor not exercised)"
fi

finish
