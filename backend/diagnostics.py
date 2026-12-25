"""Local, read-only system inputs; minute snapshots share the history database."""
import datetime
import json
import os
import re
import sqlite3
import subprocess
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


DRIVE_EVERY = 3600
UDISKS = 'org.freedesktop.UDisks2'


def _plain(text):
    return ' '.join(re.sub(r'[^\x20-\x7e]|["\\|]', '', str(text)).split())[:60]


def read_drives(busctl):
    """Fixed drives as UDisks sees them; it holds the rights SMART needs.
    Asks only a UDisks that already runs. Serial numbers are never read."""
    def call(path, iface, method, *args):
        out = subprocess.run([busctl, '--system', '--auto-start=no', '--json=short', 'call', UDISKS, path,
                              iface, method, *args], capture_output=True, timeout=5, check=True).stdout
        return json.loads(out)['data'][0]

    drives = []
    objects = call('/org/freedesktop/UDisks2', 'org.freedesktop.DBus.ObjectManager', 'GetManagedObjects')
    for path, ifs in sorted(objects.items()):
        def get(iface, key, default=0):
            return ifs.get(f'{UDISKS}.{iface}', {}).get(key, {}).get('data', default)
        if f'{UDISKS}.Drive' not in ifs or get('Drive', 'Removable', False) or not get('Drive', 'Size'):
            continue
        d = {'name': _plain(get('Drive', 'Model', '')) or 'Drive', 'size_gb': round(get('Drive', 'Size') / 1e9),
             'kind': 'HDD' if get('Drive', 'RotationRate') > 0 else 'SSD', 'status': 'unknown', 'why': ''}
        if f'{UDISKS}.NVMe.Controller' in ifs:
            d['kind'] = 'NVMe'
            if get('NVMe.Controller', 'SmartUpdated'):
                # A hot drive is the temperature alert's business, not a failure.
                bad = [_plain(w) for w in get('NVMe.Controller', 'SmartCriticalWarning', []) if w != 'temperature']
                attrs = call(path, f'{UDISKS}.NVMe.Controller', 'SmartGetAttributes', 'a{sv}', '0')
                media = int(attrs.get('media_errors', {}).get('data', 0))
                d.update(status='failing' if bad else 'warn' if media else 'ok',
                         why=', '.join(bad) or (f'{media} media errors' if media else ''),
                         hours=int(get('NVMe.Controller', 'SmartPowerOnHours')))
                if 'percent_used' in attrs:
                    d['wear_pct'] = int(attrs['percent_used']['data'])
        elif get('Drive.Ata', 'SmartSupported', False) and get('Drive.Ata', 'SmartUpdated'):
            sectors = max(0, int(get('Drive.Ata', 'SmartNumBadSectors')))
            failing = bool(get('Drive.Ata', 'SmartFailing', False))
            d.update(status='failing' if failing else 'warn' if sectors else 'ok',
                     why='SMART self-assessment failed' if failing else f'{sectors} bad sectors' if sectors else '',
                     hours=int(get('Drive.Ata', 'SmartPowerOnSeconds')) // 3600)
        drives.append(d)
    return drives


def _cached_drives(run):
    try:
        with open(Path(run) / 'drives') as f:
            data = json.load(f)
        if isinstance(data['ts'], int) and all(isinstance(d['name'], str) and isinstance(d['status'], str)
                                               for d in data['drives']):
            return data
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def drive_state(run, now):
    """The last reading, unless two hourly reads in a row were missed."""
    data = _cached_drives(run)
    return data['drives'] if data and 0 <= now - data['ts'] <= 2 * DRIVE_EVERY else []


def _toast(title, msg):
    try:
        subprocess.run(['notify-send', '-a', 'OmaControl', '-u', 'critical', title, msg], check=False,
                       timeout=5, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        pass


def _alerts_on():
    path = os.environ.get('OMCONTROL_ALERT_PREFS') or os.path.join(
        os.environ.get('OMCONTROL_DATA_DIR') or os.path.expanduser('~/.local/share/omcontrol'), 'alert_prefs.json')
    try:
        with open(path) as f:
            return json.load(f).get('enabled', True) not in (False, 0, '0', 'false', 'off', 'no', '')
    except (OSError, ValueError, AttributeError):
        return True


def refresh_drives(run, now, emit, busctl=None, notify=None):
    """Hourly. A drive that starts failing is logged and announced once; the
    run dir is tmpfs, so a drive still failing after a reboot is said again."""
    old = _cached_drives(run)
    if old and 0 <= now - old['ts'] < DRIVE_EVERY:
        return
    try:
        drives = read_drives(busctl or os.environ.get('OMC_BUSCTL') or 'busctl')
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError, subprocess.SubprocessError):
        drives = []  # no UDisks: say nothing rather than show an old verdict
    was = {(d['name'], d.get('size_gb')) for d in (old or {'drives': []})['drives'] if d['status'] == 'failing'}
    for d in drives:
        if d['status'] == 'failing' and (d['name'], d['size_gb']) not in was:
            msg = f"Drive {d['name']} reports a failure: {d['why']}"
            emit(now, 'system_drive', msg)
            if _alerts_on():
                (notify or _toast)('Drive health', msg)
    path = Path(run) / 'drives'
    tmp = path.with_name(f'drives.tmp.{os.getpid()}')
    try:
        tmp.write_text(json.dumps({'ts': now, 'drives': drives}))
        os.replace(tmp, path)
    except OSError:
        pass


FAN_STALE = 180


def read_fans(root):
    """Fan tachometers the kernel exposes through hwmon, in channel order.
    Plain file reads; a board without a loaded sensor driver has none."""
    def number(path):
        return int(re.sub(r'\D', '', path.name) or 0)

    fans = []
    try:
        chips = sorted(Path(root).glob('hwmon[0-9]*'), key=number)
    except OSError:
        return fans
    for chip in chips:
        try:
            name = _plain((chip / 'name').read_text()) or 'hwmon'
            inputs = sorted(chip.glob('fan[0-9]*_input'), key=number)
        except OSError:
            continue
        for path in inputs:
            n = number(path)
            try:
                rpm = int(path.read_text())
            except (OSError, ValueError):
                continue
            try:
                label = _plain((chip / f'fan{n}_label').read_text())
            except OSError:
                label = ''
            fans.append({'id': f'{name}/{n}', 'name': label or f'fan{n}', 'rpm': rpm})
    return fans[:32]


def _cached_fans(run):
    try:
        with open(Path(run) / 'fans') as f:
            data = json.load(f)
        if isinstance(data['ts'], int) and all(
                isinstance(d['id'], str) and isinstance(d['name'], str) and isinstance(d['rpm'], int)
                and isinstance(d['seen'], bool) and isinstance(d['zero'], int) for d in data['fans']):
            return data
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def _fan_prefs():
    """The user's fan settings in barstats.json, keyed by sensor chip and
    channel: `fanNames` ({"nct6687/2": "Pump"}) and `fanCritical`
    (["nct6687/2"]), the fans that never stop on purpose."""
    path = os.environ.get('OMCONTROL_BAR_PREFS') or os.path.join(
        os.environ.get('OMCONTROL_DATA_DIR') or os.path.expanduser('~/.local/share/omcontrol'), 'barstats.json')
    try:
        with open(path) as f:
            prefs = json.load(f)
        names, critical = prefs.get('fanNames'), prefs.get('fanCritical')
    except (OSError, ValueError, AttributeError):
        return {}, set()
    return ({k: _plain(v)[:24] for k, v in names.items() if isinstance(v, str) and _plain(v)}
            if isinstance(names, dict) else {},
            {k for k in critical if isinstance(k, str)} if isinstance(critical, list) else set())


def fan_state(run, now):
    """Fans seen spinning since boot, unless the minute pass stopped running.
    A header that never reported a speed is taken to be empty."""
    data = _cached_fans(run)
    if not data or not 0 <= now - data['ts'] <= FAN_STALE:
        return []
    names, critical = _fan_prefs()
    return [{'name': names.get(d['id']) or d['name'], 'rpm': d['rpm'], 'status': 'stopped' if d['zero'] >= 2 else 'ok',
             **({'critical': True} if d['id'] in critical else {})}
            for d in data['fans'] if d['seen']]


def refresh_fans(run, now, emit=None, root=None, notify=None):
    """Every minute. A fan that was spinning and reads 0 twice in a row is
    marked stopped; the run dir is tmpfs, so that memory starts over at boot.
    A critical fan (a pump) that stops is logged and announced once."""
    old = {d['id']: d for d in (_cached_fans(run) or {'fans': []})['fans']}
    fans = read_fans(root or os.environ.get('OMC_HWMON') or '/sys/class/hwmon')
    names, critical = _fan_prefs()
    for d in fans:
        was = old.get(d['id'], {})
        d['seen'] = bool(was.get('seen')) or d['rpm'] > 0
        d['zero'] = was.get('zero', 0) + 1 if d['seen'] and d['rpm'] == 0 else 0
        if d['zero'] == 2 and d['id'] in critical:
            msg = f"Fan {names.get(d['id']) or d['name']} stopped"
            if emit:
                emit(now, 'system_fan', msg)
            if _alerts_on():
                (notify or _toast)('Fan stopped', msg)
    path = Path(run) / 'fans'
    tmp = path.with_name(f'fans.tmp.{os.getpid()}')
    try:
        tmp.write_text(json.dumps({'ts': now, 'fans': fans}))
        os.replace(tmp, path)
    except OSError:
        pass


MCE_EVERY = 300
MCE_KEEP = 1209600  # as long as events are kept
_MCE = re.compile(r'(\d{9,11})\.\d+ \S+ kernel: \[Hardware Error\]: CPU:(\d{1,4}) .*'
                  r'MC(\d{1,3})_STATUS\[[^\]]*\]: 0x([0-9a-f]{16})')


def read_mce(journalctl, since):
    """Machine checks the kernel decoded (AMD format) since a moment, from
    the kernel log: when, which CPU and bank, corrected or not."""
    out = subprocess.run([journalctl, '-k', '-q', '--no-pager', '-o', 'short-unix', f'--since=@{since}',
                          '-g', 'MC[0-9]+_STATUS'], capture_output=True, timeout=10).stdout
    found = []
    for line in out.decode('ascii', 'replace').splitlines()[-200:]:
        m = _MCE.fullmatch(line.strip())
        if m:
            found.append({'ts': int(m[1]), 'cpu': int(m[2]), 'bank': int(m[3]),
                          'uncorrected': bool(int(m[4], 16) >> 61 & 1)})
    return found


def _cached_mce(run):
    try:
        with open(Path(run) / 'mce') as f:
            data = json.load(f)
        if isinstance(data['ts'], int) and isinstance(data['last'], int) and isinstance(data['ok'], bool):
            return data
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def refresh_mce(run, now, boot, emit, journalctl=None, notify=None):
    """Every few minutes. Each new machine check becomes one event; an
    uncorrected one is also announced. Without a readable kernel log
    nothing is claimed."""
    old = _cached_mce(run)
    if old and 0 <= now - old['ts'] < MCE_EVERY:
        return
    last = max(old['last'] if old else (boot or now) - 1, now - MCE_KEEP)
    ok = True
    try:
        found = read_mce(journalctl or os.environ.get('OMC_JOURNALCTL') or 'journalctl', last + 1)
    except (OSError, ValueError, subprocess.SubprocessError):
        found, ok = [], False
    for e in sorted(found, key=lambda e: e['ts']):
        if not last < e['ts'] <= now + 60:
            continue
        last = e['ts']
        msg = f"{'Uncorrected' if e['uncorrected'] else 'Corrected'} CPU error · CPU{e['cpu']} · bank {e['bank']}"
        emit(e['ts'], 'system_mce_uc' if e['uncorrected'] else 'system_mce', msg)
        if e['uncorrected'] and _alerts_on():
            (notify or _toast)('CPU error', msg)
    path = Path(run) / 'mce'
    tmp = path.with_name(f'mce.tmp.{os.getpid()}')
    try:
        tmp.write_text(json.dumps({'ts': now, 'last': last, 'ok': ok}))
        os.replace(tmp, path)
    except OSError:
        pass


def mce_state(run, con, now):
    """Machine checks among the kept events, or None while the kernel log
    is not being read (then zero would be a guess)."""
    data = _cached_mce(run)
    if not data or not data['ok'] or not 0 <= now - data['ts'] <= 2 * MCE_EVERY:
        return None
    try:
        rows = con.execute("SELECT ts, type, msg FROM events WHERE type IN ('system_mce', 'system_mce_uc')"
                           ' AND ts > ? ORDER BY ts', (now - MCE_KEEP,)).fetchall()
    except sqlite3.Error:
        return None
    state = {'corrected': sum(r[1] == 'system_mce' for r in rows),
             'uncorrected': sum(r[1] == 'system_mce_uc' for r in rows),
             'day': sum(r[1] == 'system_mce' and r[0] > now - 86400 for r in rows)}
    if rows:
        where = re.search(r'CPU(\d{1,4}) · bank (\d{1,3})$', str(rows[-1][2]))
        state.update(last_ts=rows[-1][0], last=f'CPU{where[1]} · bank {where[2]}' if where else '')
    return state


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
    # Before the write lock is taken: this can wait on another process.
    found = []
    if os.environ.get('OMCONTROL_RUN_DIR'):
        refresh_drives(os.environ['OMCONTROL_RUN_DIR'], now, lambda *event: found.append(event))
        refresh_fans(os.environ['OMCONTROL_RUN_DIR'], now, lambda *event: found.append(event))
        refresh_mce(os.environ['OMCONTROL_RUN_DIR'], now, boot, lambda *event: found.append(event))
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

            for event in found:  # a re-read after logging in again must not repeat one
                if not con.execute('SELECT 1 FROM events WHERE ts=? AND type=? AND msg=?', event).fetchone():
                    emit(*event)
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
