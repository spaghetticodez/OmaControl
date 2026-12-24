"""Local, read-only system inputs; minute snapshots share the history database."""
import datetime
import json
import os
import re
import sqlite3
import time
from pathlib import Path


def live_cost(run, now):
    try:
        with open(Path(run) / 'proc.live') as f:
            data = json.load(f)
        if 0 <= now - data['ts'] <= 20:
            cost = {k: data[k] for k in ('psi', 'collector_cpu_ms', 'collector_wall_ms')}
            if data.get('collector_engine') in ('oneshot', 'resident'):
                cost['collector_engine'] = data['collector_engine']
            return cost
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return {}


def updates(log, cursor, now, emit):
    # Start at EOF. Ignore command lines, hooks and arbitrary package names.
    # Keep only a count and allowlisted versions across partial transactions.
    try:
        with open(log, 'rb') as f:
            st = os.fstat(f.fileno())
            identity = [st.st_dev, st.st_ino]
            if not cursor:
                return [identity, st.st_size, None]
            old, offset, pending = cursor
            if old != identity or offset > st.st_size:
                offset, pending = 0, None
            f.seek(offset)
            chunk = f.read(1024 * 1024)
    except OSError:
        return cursor
    end = chunk.rfind(b'\n') + 1
    if not end and len(chunk) == 1024 * 1024:
        return [identity, offset + len(chunk), None]
    for raw in chunk[:end].splitlines():
        m = re.fullmatch(rb'\[([0-9T:+-]{19,32})\] \[ALPM\] (.{1,512})', raw)
        if not m:
            continue
        text = m[2]
        if text == b'transaction started':
            pending = [0, {}]
        elif pending is not None and text.startswith(b'upgraded '):
            pending[0] += 1
            pkg = re.fullmatch(rb'upgraded (omarchy|linux-omarchy|nvidia-utils|hyprland|quickshell) \([^()]+ -> ([a-zA-Z0-9.+_:-]{1,64})\)', text)
            if pkg:
                pending[1][pkg[1].decode()] = pkg[2].decode()
        elif text == b'transaction completed' and pending is not None:
            try:
                ts = int(datetime.datetime.fromisoformat(m[1].decode()).timestamp())
            except (ValueError, OverflowError, OSError):
                ts = 0
            if pending[0] and now - 1209600 <= ts <= now:
                detail = ', '.join(f'{k} {v}' for k, v in pending[1].items())
                emit(ts, 'system_update', f'Packages upgraded: {pending[0]}' + (f' · {detail}' if detail else ''))
            pending = None
    return [identity, offset + end, pending]


def record_minute(db, now, psi, *, gap=None, boot=None, log=None):
    if gap is None:
        gap = round(time.clock_gettime(time.CLOCK_BOOTTIME) - time.monotonic())
    if boot is None:
        try:
            with open(Path(os.environ.get('OMC_PROC_ROOT', '/proc')) / 'stat') as f:
                boot = next((int(s.split()[1]) for s in f if s.startswith('btime ')), None)
        except (OSError, ValueError, IndexError):
            pass  # Missing boot metadata must not suppress PSI history.
    if log is None:
        log = os.environ.get('OMC_PACMAN_LOG', '/var/log/pacman.log')
    con = sqlite3.connect(db, timeout=1)
    try:
        with con:
            con.execute('BEGIN IMMEDIATE')
            # Optional companions, not changes to any v6 columns or row formats.
            con.execute('CREATE TABLE IF NOT EXISTS pressure(ts INTEGER PRIMARY KEY, cpu REAL, mem REAL, io REAL)')
            con.execute('CREATE TABLE IF NOT EXISTS diagnostic_state(id INTEGER PRIMARY KEY, boot INTEGER, gap INTEGER, cursor TEXT)')
            con.execute('INSERT OR REPLACE INTO pressure VALUES (?,?,?,?)',
                        (now // 60 * 60, psi['cpu'], psi['mem'], psi['io']))
            con.execute('DELETE FROM pressure WHERE ts <= ?', (now - 86400,))
            prev = con.execute('SELECT boot,gap,cursor FROM diagnostic_state WHERE id=1').fetchone()

            def emit(ts, kind, msg):
                con.execute("INSERT INTO events(ts,type,app,publisher,msg,read) VALUES(?,?,'','',?,1)", (ts, kind, msg))

            last_boot, last_gap, cursor = prev or (None, gap, 'null')
            if boot and (last_boot is None or boot > last_boot + 2):
                if now - 1209600 <= boot <= now:
                    emit(boot, 'system_boot', 'System booted')
            elif gap - last_gap >= 60:
                emit(now, 'system_resume', f'Resumed after {gap - last_gap} s asleep')
            cursor = updates(log, json.loads(cursor), now, emit)
            con.execute('INSERT OR REPLACE INTO diagnostic_state VALUES(1,?,?,?)',
                        (boot or last_boot, gap, json.dumps(cursor)))
    finally:
        con.close()
