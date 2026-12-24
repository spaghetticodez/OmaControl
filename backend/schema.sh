#!/bin/sh
# OmaControl schema helpers — versioned DDL plus idempotent repair for the
# plugin's SQLite history database.
#
# Sourced by backend/collect.sh (as rendered by the plugin's own /bin/sh
# runner) and by tests/schema-tests.sh. Nothing here performs filesystem or
# network work beyond sqlite3 calls; every statement is idempotent (CREATE
# ... IF NOT EXISTS, ALTER with ignored errors), so re-running against a
# partially-migrated DB converges instead of failing.

# Schema version this build expects. Advancing it is gated on a fully
# verified state — see schema_repair(). No version is ever bumped before the
# complete object set and column set are proven present, so an interrupted
# migration can never leave a permanently-stuck, version-marked DB.
SCHEMA_VERSION=7

# Five tables and two indexes, including the formerly optional privacy log.
REQUIRED_BASE_TABLES="'metrics','proc_history','app_meta','events','privacy_events'"
REQUIRED_BASE_INDEXES="'idx_events_ts','idx_priv_ts'"
# Dropped in v7: ts is the INTEGER PRIMARY KEY of both tables, so these only
# duplicated it. A pre-v7 collector recreates them; repair drops them again.
LEGACY_INDEXES="'idx_metrics_ts','idx_proc_history_ts'"
# Metrics columns added after the version-4 layout (repaired independently of
# the table/index check so a fresh ALTER path can be exercised).
REQUIRED_METRICS_COLS="'disk_pct','disk_io','disk_r','disk_w','net_rx_bytes','net_tx_bytes'"

# Base tables (idempotent — safe to run at any time, in any order).
bootstrap_tables() {
  sqlite3 -cmd ".timeout 1500" "$DB" <<'SQL' 2>/dev/null
CREATE TABLE IF NOT EXISTS metrics (
  ts INTEGER PRIMARY KEY,
  cpu_pct REAL,
  mem_used_mb INTEGER,
  mem_total_mb INTEGER,
  gpu_pct REAL,
  gpu_mem_mb INTEGER,
  gpu_temp INTEGER,
  cpu_temp INTEGER,
  proc_count INTEGER,
  disk_pct REAL,
  disk_io REAL,
  disk_r REAL,
  disk_w REAL,
  net_rx_bytes INTEGER,
  net_tx_bytes INTEGER
);
CREATE TABLE IF NOT EXISTS proc_history (
  ts INTEGER PRIMARY KEY,
  procs TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS app_meta (
  name TEXT PRIMARY KEY, exe TEXT, pkg TEXT, publisher TEXT,
  desc TEXT, verified INTEGER DEFAULT 0, source TEXT DEFAULT 'unknown',
  first_seen INTEGER, updated INTEGER
);
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER, type TEXT, app TEXT, publisher TEXT, msg TEXT, read INTEGER DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts);
CREATE TABLE IF NOT EXISTS privacy_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER, action TEXT, device TEXT, name TEXT, pid INTEGER,
  read INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_priv_ts ON privacy_events(ts);
SQL
}

# Verify a database converges on the complete schema and version.
#   usage: schema_repair DB [DATA_DIR]
# Returns 0 when the schema is complete (creating/repairing as needed) and
# 1 when it cannot be repaired (e.g. the file is not a readable SQLite DB).
schema_repair() {
  DB="$1"
  DATA_DIR="${2:-$OMCONTROL_DATA_DIR}"

  # Fast path, every tick: version, objects and columns in ONE sqlite3 call.
  # Anything short of a complete, current schema takes the full repair below.
  OBJECT_COUNT="(SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ($REQUIRED_BASE_TABLES)) + (SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ($REQUIRED_BASE_INDEXES) AND sql IS NOT NULL)"
  PRIV_READ="(SELECT count(*) FROM pragma_table_info('privacy_events') WHERE name='read')"
  LEGACY_COUNT="(SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ($LEGACY_INDEXES))"
  SCHEMA_STATE=$(sqlite3 -cmd ".timeout 1500" "$DB" "SELECT (SELECT user_version FROM pragma_user_version), $OBJECT_COUNT, (SELECT count(*) FROM pragma_table_info('metrics') WHERE name IN ($REQUIRED_METRICS_COLS)), $PRIV_READ, $LEGACY_COUNT, (SELECT journal_mode FROM pragma_journal_mode);" 2>/dev/null) || return 1
  if [ "$SCHEMA_STATE" = "$SCHEMA_VERSION|7|6|1|0|wal" ] && [ -f "$DATA_DIR/.omc_wal_on" ] &&
    [ ! -e "${DB}.schema_mark_v4" ]; then
    return 0
  fi

  SCHEMA_UV=${SCHEMA_STATE%%|*}
  case "$SCHEMA_UV" in '' | *[!0-9]*) return 1 ;; esac

  # A version-marked DB may lack objects, or have a pre-v6 privacy log.
  # Recheck after creation before allowing the version to advance.
  bootstrap_tables || return 1
  REQUIRED_SCHEMA=$(sqlite3 -cmd ".timeout 1500" "$DB" "SELECT $OBJECT_COUNT, $PRIV_READ;" 2>/dev/null)
  if [ "$REQUIRED_SCHEMA" = "7|0" ]; then
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE privacy_events ADD COLUMN read INTEGER NOT NULL DEFAULT 0;" 2>/dev/null || return 1
    REQUIRED_SCHEMA=$(sqlite3 -cmd ".timeout 1500" "$DB" "SELECT $OBJECT_COUNT, $PRIV_READ;" 2>/dev/null)
  fi
  [ "$REQUIRED_SCHEMA" = "7|1" ] || return 1
  sqlite3 -bail -cmd ".timeout 1500" "$DB" "DROP INDEX IF EXISTS idx_metrics_ts; DROP INDEX IF EXISTS idx_proc_history_ts;" 2>/dev/null || return 1

  # Column repair is separate from the object check: a DB can have all seven
  # objects yet predate the v5 column additions.
  REQUIRED_COLS=$(sqlite3 -cmd ".timeout 1500" "$DB" "SELECT count(*) FROM pragma_table_info('metrics') WHERE name IN ($REQUIRED_METRICS_COLS);" 2>/dev/null)
  if [ "${REQUIRED_COLS:-0}" != "6" ]; then
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN disk_pct REAL;" 2>/dev/null || true
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN disk_io REAL;" 2>/dev/null || true
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN disk_r REAL;" 2>/dev/null || true
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN disk_w REAL;" 2>/dev/null || true
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN net_rx_bytes INTEGER;" 2>/dev/null || true
    sqlite3 -cmd ".timeout 1500" "$DB" "ALTER TABLE metrics ADD COLUMN net_tx_bytes INTEGER;" 2>/dev/null || true
    REQUIRED_COLS=$(sqlite3 -cmd ".timeout 1500" "$DB" "SELECT count(*) FROM pragma_table_info('metrics') WHERE name IN ($REQUIRED_METRICS_COLS);" 2>/dev/null)
  fi

  if [ "${REQUIRED_COLS:-0}" = "6" ]; then
    # The marker is only a hint: WAL belongs to the DB, not its directory.
    # SQLite can accept the PRAGMA but return the previous journal mode.
    WAL_MODE=$(sqlite3 -cmd ".timeout 1500" "$DB" "PRAGMA journal_mode=WAL;" 2>/dev/null) || return 1
    [ "$WAL_MODE" = wal ] || return 1
    if [ "$SCHEMA_UV" -lt "$SCHEMA_VERSION" ]; then
      UPDATED=$(sqlite3 -bail -cmd ".timeout 1500" "$DB" "PRAGMA user_version = $SCHEMA_VERSION; PRAGMA user_version;" 2>/dev/null) || return 1
      [ "$UPDATED" = "$SCHEMA_VERSION" ] || return 1
    fi
    # Drop the legacy marker once the schema converges; version is authoritative.
    rm -f "${DB}.schema_mark_v4"

    [ -f "$DATA_DIR/.omc_wal_on" ] || touch "$DATA_DIR/.omc_wal_on" || return 1
    return 0
  fi
  echo "schema migration incomplete: metrics missing $((6 - ${REQUIRED_COLS:-0})) of 6 required columns" >&2
  return 1
}
