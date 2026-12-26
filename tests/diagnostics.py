"""Exercise the collector, window and CLI against private pressure/log fixtures."""
import datetime as dt
import json
import os
from pathlib import Path
import sqlite3
import subprocess as sp
import sys
import time

root = Path(__file__).resolve().parents[1]
base = Path(os.environ['OMCONTROL_DATA_DIR']) / 'diagnostics'
base.mkdir()
proc = base / 'proc'
(proc / 'pressure').mkdir(parents=True)
log = base / 'pacman.log'
log.write_text('')
db = base / 'history.db'
env = dict(os.environ, HOME=str(base), OMCONTROL_DATA_DIR=str(base), OMCONTROL_DB=str(db),
           OMCONTROL_RUN_DIR=str(base / 'run'), OMC_PROC_ROOT=str(proc), OMC_PACMAN_LOG=str(log),
           OMC_NVIDIA_SMI=str(base / 'missing'))
sh = os.environ.get('OMC_TEST_SH', 'sh').split()

def tick():
    (base / 'run/.omc_proc_min').unlink(missing_ok=True)
    return json.loads(sp.check_output(sh + [root / 'backend/collect.sh'], env=env))

def sample():
    return json.loads(sp.check_output(sh + [root / 'backend/sample-json.sh'], env=env))

for key, value in [('cpu', '1.23'), ('memory', '0.00'), ('io', '4.56')]:
    (proc / 'pressure' / key).write_text(f'some avg10={value} avg60=2.00 avg300=0.00 total=8\nfull avg10=9.00\n')
now = int(time.time())
(proc / 'stat').write_text(f'btime {now-500}\n')
stamp = dt.datetime.fromtimestamp(now).astimezone().strftime('[%Y-%m-%dT%H:%M:%S%z]')
def line(s):
    return f'{stamp} [ALPM] {s}\n'
log.write_text(line('transaction started') + line('upgraded linux (1 -> 2)') + line('transaction completed'))
a = tick()
assert a.get('psi') == {'cpu': 1.23, 'mem': 0, 'io': 4.56}, a.get('psi')
assert 0 <= a['collector_cpu_ms'] < 60000 and 0 <= a['collector_wall_ms'] < 60000
con = sqlite3.connect(db)
def markers():
    return con.execute("SELECT type,msg,read FROM events WHERE type GLOB 'system_*' ORDER BY id").fetchall()
assert [r[0] for r in markers()] == ['system_boot'], markers()
with log.open('a') as f:
    f.write(line('transaction started') + line('upgraded omarchy (4.6.1-1 -> 4.6.2-1)') + line('upgraded private-app (old -> new)'))
    f.write(f'{stamp} [PACMAN] Running private-arguments\n')
tick()
assert len(markers()) == 1
with log.open('a') as f:
    f.write(line('transaction completed'))
tick(); tick()
assert [r[0] for r in markers()] == ['system_boot','system_update'], markers()
assert all(r[2] == 1 and 'private' not in r[1] for r in markers()) and '4.6.2-1' in markers()[1][1]
s = sample()
assert s['psi'] == a['psi'] and s['pressure_history'][-1]['io'] == 4.56
assert all(s[k] >= 0 for k in ('collector_cpu_ms','collector_wall_ms'))
con.executemany('insert or ignore into pressure values (?,?,?,?)',
                [(now-60*i, 1, 0, 2) for i in range(1, 1440)])
con.commit()
bounded = sp.check_output(sh + [root / 'backend/sample-json.sh'], env=dict(env, OMCONTROL_MAX_OUT_BYTES='40000'))
assert len(bounded) <= 40000 and json.loads(bounded)['pressure_history'] == []
status = json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))
assert status['psi'] == a['psi'] and status['collector_wall_ms'] == s['collector_wall_ms']
(proc / 'pressure/cpu').unlink()
(proc / 'pressure/io').write_text('some avg10=nan\n')
(proc / 'pressure/memory').write_text('some avg10=101.0\n')
assert tick()['psi'] == dict.fromkeys(('cpu', 'mem', 'io'))
sys.path.insert(0, str(root / 'backend'))
from diagnostics import record_minute
for gap in [0, 95, 95, 99]:
    record_minute(db, now, a['psi'], gap=gap, boot=now-500, log=log)
assert [r[0] for r in markers()].count('system_resume') == 1, markers()
log.rename(base / 'old')
log.write_text(line('transaction started') + line('upgraded linux-omarchy (1 -> 2)') + line('transaction completed'))
record_minute(db, now+60, a['psi'], gap=0, boot=now+10, log=log)
assert [r[0] for r in markers()].count('system_boot') == 2
assert [r[0] for r in markers()].count('system_update') == 2
assert [r[0] for r in markers()].count('system_resume') == 1
record_minute(db, now+86500, a['psi'], gap=0, boot=now+10, log=log)
assert con.execute('select count(*) from pressure').fetchone()[0] == 1
assert con.execute('pragma integrity_check').fetchone()[0] == 'ok'
con.execute('insert into pressure(ts) values (?)', (now-3600,))
con.commit()
sp.check_call([root / 'omcontrol', 'prune', '--metrics', '300'], env=env, stdout=sp.DEVNULL)
assert con.execute('select count(*) from pressure where ts < ?', (now-300,)).fetchone()[0] == 0
con.executemany("insert into events(ts,type,read) values (?, 'app_exit',1)", [(now,)] * 205)
con.commit()
assert any(r['kind'] == 'system_update' for r in sample()['milestones'])
from diagnostics import live_cost
assert live_cost(base / 'run', now+600) == {}
(proc / 'stat').unlink()
log.unlink()
con.execute('delete from pressure')
con.commit()
tick()
assert con.execute('select count(*) from pressure').fetchone()[0] == 1

# ---- drive health: a stub busctl plays UDisks; nothing reaches the system bus
from diagnostics import drive_state, refresh_drives
calls = base / 'busctl.calls'
objects = base / 'udisks.json'
stub = base / 'busctl'
stub.write_text(f"""#!/bin/sh
printf '%s\\n' "$*" >>'{calls}'
case "$*" in
  *--auto-start=no*) ;;
  *) exit 9 ;;
esac
case "$*" in
  *GetManagedObjects*) cat '{objects}' ;;
  *SmartGetAttributes*) printf '%s' '{{"type":"a{{sv}}","data":[{{"percent_used":{{"type":"y","data":7}},"media_errors":{{"type":"t","data":0}}}}]}}' ;;
esac
""")
stub.chmod(0o700)
def v(t, d):
    return {'type': t, 'data': d}
def nvme(model, warn, updated=1, size=10**12, removable=False):
    return {'org.freedesktop.UDisks2.Drive': {'Model': v('s', model), 'Size': v('t', size),
                                              'Removable': v('b', removable), 'RotationRate': v('i', 0),
                                              'Serial': v('s', 'SECRET-SERIAL')},
            'org.freedesktop.UDisks2.NVMe.Controller': {'SmartUpdated': v('t', updated),
                                                        'SmartCriticalWarning': v('as', warn),
                                                        'SmartPowerOnHours': v('t', 5774)}}
def udisks(**drives):
    objects.write_text(json.dumps({'type': 'a{oa{sa{sv}}}', 'data': [{
        '/org/freedesktop/UDisks2/drives/' + k: d for k, d in drives.items()} | {
        '/org/freedesktop/UDisks2/block_devices/x': {'org.freedesktop.UDisks2.Block': {}}}]}))
sata = {'org.freedesktop.UDisks2.Drive': {'Model': v('s', 'Old "Spinner"\n'), 'Size': v('t', 2 * 10**12),
                                          'Removable': v('b', False), 'RotationRate': v('i', 7200)},
        'org.freedesktop.UDisks2.Drive.Ata': {'SmartSupported': v('b', True), 'SmartUpdated': v('t', 1),
                                              'SmartFailing': v('b', False), 'SmartNumBadSectors': v('x', 3),
                                              'SmartPowerOnSeconds': v('t', 7200)}}
udisks(a=nvme('Fast One', ['temperature']), b=sata, usb=nvme('Stick', [], removable=True),
       blind=nvme('No Smart', [], updated=0))
run, toasts = base / 'drives-run', []
run.mkdir()
def refresh(t):
    events = []
    refresh_drives(run, t, lambda ts, kind, msg, read=1: events.append((kind, msg, read)),
                   busctl=str(stub), notify=lambda title, msg: toasts.append(msg))
    return events
assert refresh(now) == [] and toasts == []
got = {d['name']: d for d in drive_state(run, now)}
assert set(got) == {'Fast One', 'Old Spinner', 'No Smart'}, got           # removable left out, name cleaned
assert got['Fast One'] == {'name': 'Fast One', 'size_gb': 1000, 'kind': 'NVMe', 'status': 'ok', 'why': '',
                           'wear_pct': 7, 'hours': 5774}, got['Fast One']  # a hot drive is not a failing drive
assert (got['Old Spinner']['status'], got['Old Spinner']['why'], got['Old Spinner']['hours']) == ('warn', '3 bad sectors', 2), got
assert got['No Smart']['status'] == 'unknown'
assert 'SECRET' not in (run / 'drives').read_text()
n = len(calls.read_text().splitlines())
assert refresh(now + 3599) == [] and len(calls.read_text().splitlines()) == n   # cached for an hour
udisks(a=nvme('Fast One', ['spare', 'temperature']), b=sata)
ev = refresh(now + 3600)
assert ev == [('system_drive', 'Drive Fast One reports a failure: spare', 1)] and len(toasts) == 1, (ev, toasts)
assert 'Fast One' in toasts[0]
assert refresh(now + 7200) == [] and len(toasts) == 1                          # still failing: said once
assert drive_state(run, now + 7200)[0]['status'] == 'failing'
assert drive_state(run, now + 7200 + 7201) == []                               # two missed reads: stale, not shown
udisks(a=nvme('Fast One', []), b=sata)
assert refresh(now + 10800) == []
udisks(a=nvme('Fast One', ['degraded']), b=sata)
assert len(refresh(now + 14400)) == 1 and len(toasts) == 2                     # recovered, then failing again
(base / 'alert_prefs.json').write_text('{"enabled": false}')
udisks(b=dict(sata, **{'org.freedesktop.UDisks2.Drive.Ata': dict(sata['org.freedesktop.UDisks2.Drive.Ata'], SmartFailing=v('b', True))}))
os.environ['OMCONTROL_ALERT_PREFS'] = str(base / 'alert_prefs.json')
assert len(refresh(now + 18000)) == 1 and len(toasts) == 2                     # alerts off: logged, no pop-up
del os.environ['OMCONTROL_ALERT_PREFS']
(base / 'alert_prefs.json').unlink()
for broken in ('not json', '{"data": [42]}', ''):                              # UDisks absent or garbled
    objects.write_text(broken)
    assert refresh(now + 30000) == [] and drive_state(run, now + 30000) == []
    (run / 'drives').unlink()
refresh_drives(run, now, lambda *a, **k: None, busctl=str(base / 'missing'), notify=lambda title, msg: toasts.append(msg))
assert drive_state(run, now) == [] and len(toasts) == 2
# End to end: the collector's minute pass fills the cache, window and CLI read it.
udisks(a=nvme('Fast One', []))
env['OMC_BUSCTL'] = str(stub)
assert json.loads((base / 'run/drives').read_text())['drives'] == []    # earlier ticks: no bus, read once
(base / 'run/drives').unlink()
tick()
assert [d['status'] for d in sample()['drives']] == ['ok']
assert json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))['drives'][0]['name'] == 'Fast One'

# ---- fans: a private hwmon tree; the real /sys/class/hwmon is never read
from diagnostics import fan_state, refresh_fans
hw = base / 'hwmon'
def chip(d, name, **files):
    (hw / d).mkdir(parents=True, exist_ok=True)
    (hw / d / 'name').write_text(name + '\n')
    for k, val in files.items():
        (hw / d / k).write_text(f'{val}\n')
chip('hwmon2', 'nct6687', fan1_input=850, fan2_input=1840, fan3_input=0, fan12_input=1450,
     fan2_label='Pump <b>"x"</b>', fan1_min=0, fan1_pulses=2, pwm1=116, temp1_input=51000)
chip('hwmon10', 'other', fan1_input='garbled', fan2_input=-5)
chip('hwmon0', 'nvme', temp1_input=40000)
frun = base / 'fans-run'
frun.mkdir()
def fans(t):
    refresh_fans(frun, t, root=str(hw))
    return {f['name']: (f['rpm'], f['status']) for f in fan_state(frun, t)}
# An empty header (never seen spinning) is not a fan; unreadable values are skipped.
assert fans(now) == {'fan1': (850, 'ok'), 'Pump <b>x</b>': (1840, 'ok'), 'fan12': (1450, 'ok')}, fans(now)
assert [f['name'] for f in fan_state(frun, now)] == ['fan1', 'Pump <b>x</b>', 'fan12']    # numeric, not fan1 < fan12 < fan2
assert set(fan_state(frun, now)[0]) == {'name', 'rpm', 'status'}
chip('hwmon2', 'nct6687', fan12_input=0)
assert fans(now + 60)['fan12'] == (0, 'ok')                 # one zero reading can be a glitch
assert fans(now + 120)['fan12'] == (0, 'stopped')           # two in a row: it was spinning and is not
assert fans(now + 180)['fan1'] == (850, 'ok')
chip('hwmon2', 'nct6687', fan12_input=1400)
assert fans(now + 240)['fan12'] == (1400, 'ok')             # back
chip('hwmon2', 'nct6687', fan12_input=0)
assert fans(now + 300)['fan12'] == (0, 'ok')                # and the count starts over
assert fan_state(frun, now + 300 + 180) != [] and fan_state(frun, now + 300 + 181) == []   # no minute pass: stale
# Written by a tick that began just after the reader took its clock: fresh. Far ahead: not trusted.
from diagnostics import drive_state, fresh, live_cost, mce_state as _ms, temp_state as _ts
assert fan_state(frun, now + 300 - 2) != [] and fan_state(frun, now + 300 - 6) == []
assert fresh(100, 105, 20) and fresh(100, 80, 20) and not fresh(100, 106, 20) and not fresh(100, 79, 20)
skew = base / 'skew-run'
skew.mkdir()
(skew / 'proc.live').write_text(json.dumps({'ts': now + 2, 'psi': {}, 'collector_cpu_ms': 1, 'collector_wall_ms': 2}))
(skew / 'drives').write_text(json.dumps({'ts': now + 2, 'drives': [{'name': 'D', 'status': 'ok'}]}))
(skew / 'temps').write_text(json.dumps({'ts': now + 2, 'temps': [{'name': 'CPU', 'c': 50, 'status': 'ok'}]}))
(skew / 'mce').write_text(json.dumps({'ts': now + 2, 'last': now, 'ok': True}))
_c = sqlite3.connect(':memory:')
_c.execute('create table events(ts, type, msg)')
_c.execute('create table mce(ts, cpu, bank, status, uncorrected)')
assert live_cost(skew, now)['collector_cpu_ms'] == 1 and live_cost(skew, now - 4) == {}
assert len(drive_state(skew, now)) == 1 and drive_state(skew, now - 4) == []
assert len(_ts(skew, now)) == 1 and _ts(skew, now - 4) == []
assert _ms(skew, _c, now) is not None and _ms(skew, _c, now - 4) is None
(hw / 'hwmon2' / 'fan12_input').unlink()
assert 'fan12' not in fans(now + 360)                       # channel gone: not shown, not "stopped"
refresh_fans(frun, now + 420, root=str(base / 'missing'))
assert fan_state(frun, now + 420) == []                     # driver unloaded
(frun / 'fans').write_text('{"ts": "x"')
assert fan_state(frun, now) == [] and fans(now)['fan1'] == (850, 'ok')                 # garbled cache
# End to end: the minute pass fills the cache, window and CLI read it.
assert sample()['fans'] == []
env['OMC_HWMON'] = str(hw)
tick()
assert [(f['name'], f['rpm']) for f in sample()['fans']] == [('fan1', 850), ('Pump <b>x</b>', 1840)], sample()['fans']
assert json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))['fans'][1]['rpm'] == 1840
# The user's names replace the kernel's, per chip and channel; junk is ignored.
(base / 'barstats.json').write_text(json.dumps({'residentCollector': False, 'fanNames': {
    'nct6687/1': 'CPU "cooler"\n', 'nct6687/12': 'Rear', 'other/2': 'Wrong chip', 'nct6687/2': 7}}))
assert [f['name'] for f in sample()['fans']] == ['CPU cooler', 'Pump <b>x</b>'], sample()['fans']
assert json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))['fans'][0]['name'] == 'CPU cooler'
for junk in ('{"fanNames": ["x"]}', '{"fanNames": "x"}', '[1]', 'not json'):
    (base / 'barstats.json').write_text(junk)
    os.environ['OMCONTROL_BAR_PREFS'] = str(base / 'barstats.json')
    assert [f['name'] for f in fan_state(base / 'run', int(time.time()))] == ['fan1', 'Pump <b>x</b>'], junk
    del os.environ['OMCONTROL_BAR_PREFS']
(base / 'barstats.json').unlink()
# ---- a critical fan (a pump never stops on purpose): logged and announced once
hw = base / 'hwmon-pump'
crun, said = base / 'pump-run', []
crun.mkdir()
prefs = base / 'pump-prefs.json'
os.environ['OMCONTROL_BAR_PREFS'] = str(prefs)
def pump(t, critical=('nct6687/2',), **rpm):
    prefs.write_text(json.dumps({'fanNames': {'nct6687/2': 'Pump'}, 'fanCritical': critical}))
    chip('hwmon3', 'nct6687', **{f'{k}_input': v for k, v in rpm.items()})
    events = []
    refresh_fans(crun, t, lambda ts, kind, msg: events.append((kind, msg)), root=str(hw),
                 notify=lambda title, msg: said.append((title, msg)))
    return events
assert pump(now, fan1=800, fan2=1800) == []
assert pump(now + 60, fan1=0, fan2=0) == [] and said == []                    # one zero reading: not yet
assert pump(now + 120, fan1=0, fan2=0) == [('system_fan', 'Fan Pump stopped')]   # the case fan stopped too: quiet
assert said == [('Fan stopped', 'Fan Pump stopped')]
state = {f['name']: f for f in fan_state(crun, now + 120)}
assert state['Pump'] == {'name': 'Pump', 'rpm': 0, 'status': 'stopped', 'critical': True}, state
assert state['fan1'] == {'name': 'fan1', 'rpm': 0, 'status': 'stopped'}, state
assert pump(now + 180, fan1=0, fan2=0) == [] and len(said) == 1               # still stopped: said once
assert pump(now + 240, fan1=0, fan2=1700) == []
assert pump(now + 300, fan1=0, fan2=0) == []
assert len(pump(now + 360, fan1=0, fan2=0)) == 1 and len(said) == 2           # recovered, then stopped again
(base / 'alert_prefs.json').write_text('{"enabled": false}')
os.environ['OMCONTROL_ALERT_PREFS'] = str(base / 'alert_prefs.json')
pump(now + 420, fan1=0, fan2=1700)
pump(now + 480, fan1=0, fan2=0)
assert len(pump(now + 540, fan1=0, fan2=0)) == 1 and len(said) == 2           # alerts off: logged, no pop-up
del os.environ['OMCONTROL_ALERT_PREFS']
for junk in ('nct6687/2', {'nct6687/2': 1}, [2, None], None):                 # a garbled list marks nothing
    pump(now + 600, critical=junk, fan1=0, fan2=1700)
    pump(now + 660, critical=junk, fan1=0, fan2=0)
    assert pump(now + 720, critical=junk, fan1=0, fan2=0) == [] and len(said) == 2, junk
    assert 'critical' not in fan_state(crun, now + 720)[1]
# A named or critical fan is expected: dead since boot is noticed too, an unnamed empty header is not.
brun = base / 'boot-run'
brun.mkdir()
def boot(t):
    prefs.write_text(json.dumps({'fanNames': {'nct6687/3': 'Rear'}, 'fanCritical': ['nct6687/2']}))
    chip('hwmon3', 'nct6687', fan1_input=800, fan2_input=0, fan3_input=0, fan4_input=0)
    events = []
    refresh_fans(brun, t, lambda ts, kind, msg: events.append(msg), root=str(hw), notify=lambda title, msg: said.append(msg))
    return events, {f['name']: f['status'] for f in fan_state(brun, t)}
assert boot(now) == ([], {'fan1': 'ok', 'fan2': 'ok', 'Rear': 'ok'})          # first reading: could still be starting
n = len(said)
assert boot(now + 60) == (['Fan fan2 stopped'], {'fan1': 'ok', 'fan2': 'stopped', 'Rear': 'stopped'}) and len(said) == n + 1
del os.environ['OMCONTROL_BAR_PREFS']
# End to end: the minute pass writes the event.
(base / 'barstats.json').write_text(json.dumps({'fanCritical': ['nct6687/2']}))
env['OMC_HWMON'] = str(hw)
chip('hwmon3', 'nct6687', fan2_input=1800)
tick()
chip('hwmon3', 'nct6687', fan2_input=0)
tick(); tick()
assert ('system_fan', 'Fan fan2 stopped', 1) in markers(), markers()
assert sample()['fans'][1] == {'name': 'fan2', 'rpm': 0, 'status': 'stopped', 'critical': True}, sample()['fans']
(base / 'barstats.json').unlink()
(base / 'alert_prefs.json').unlink()

# ---- CPU machine checks: a stub journalctl plays the kernel log
from diagnostics import mce_state, record_minute, refresh_mce
jstub, jlog, jcalls = base / 'journalctl', base / 'kernel.log', base / 'journalctl.calls'
jstub.write_text(f"""#!/bin/sh
printf '%s\\n' "$*" >>'{jcalls}'
case "$*" in
  "-k -q --no-pager -o short-unix --since=@"*" -g MC[0-9]+_STATUS") cat '{jlog}' ;;
  *) exit 9 ;;
esac
""")
jstub.chmod(0o700)
CE, UC = '9c20000006060011', 'bc20000006060011'
def mc(t, status=CE, cpu=17, bank=1):
    return (f'{t}.947146 host kernel: [Hardware Error]: CPU:{cpu} (19:61:2) '
            f'MC{bank}_STATUS[-|CE|MiscV|AddrV|-|-|SyndV|-|-|-]: 0x{status}\n')
# Older than is kept, in the future, or not a decoded status line: not ours.
noise = (f'{now}.1 host kernel: [Hardware Error]: Error Addr: 0x000055d7e1863000\n'
         f'{now}.2 host kernel: user said MC1_STATUS[x]: 0xzz\n' + mc(now - 1209600 - 5) + mc(now + 9000))
mrun = base / 'mce-run'
mrun.mkdir()
jlog.write_text(noise + mc(now - 100) + mc(now - 90000))
got = refresh_mce(mrun, now, journalctl=str(jstub))
assert [(e['ts'], e['cpu'], e['bank'], e['status'], e['uncorrected']) for e in got] == [
    (now - 90000, 17, 1, CE, False), (now - 100, 17, 1, CE, False)], got
assert f'--since=@{now - 1209600} ' in jcalls.read_text()                      # everything kept, whatever was seen before
n = len(jcalls.read_text().splitlines())
assert refresh_mce(mrun, now + 299, journalctl=str(jstub)) is None and len(jcalls.read_text().splitlines()) == n
assert refresh_mce(mrun, now + 300, journalctl=str(jstub)) is not None
blind = base / 'mce-blind'
blind.mkdir()
mdb = base / 'mce.db'
mcon = sqlite3.connect(mdb)
mcon.execute('create table events(id integer primary key, ts, type, app, publisher, msg, read)')
mcon.commit()
assert refresh_mce(blind, now, journalctl=str(base / 'missing')) is None and mce_state(blind, mcon, now) is None
assert mce_state(base / 'nowhere', mcon, now) is None
assert mce_state(mrun, mcon, now + 300) is None                                 # read, but nothing stored yet: no claim
# The minute pass stores them in their own table and logs each one once.
shouted, saved = [], {k: os.environ.get(k) for k in ('OMCONTROL_RUN_DIR', 'OMC_JOURNALCTL', 'OMCONTROL_ALERT_PREFS')}
def minute(t):
    (mrun / 'mce').unlink(missing_ok=True)                                      # as after logging in again
    os.environ.update(OMCONTROL_RUN_DIR=str(mrun), OMC_JOURNALCTL=str(jstub))
    record_minute(str(mdb), t, {'cpu': 0, 'mem': 0, 'io': 0}, gap=0, boot=now - 500, log=str(base / 'no.log'),
                  notify=lambda title, msg: shouted.append((title, msg)))
    return mcon.execute("select ts, type, msg from events where type glob 'system_mce*' order by ts").fetchall()
two = [(now - 90000, 'system_mce', f'Corrected CPU error · CPU17 · bank 1 · 0x{CE}'),
       (now - 100, 'system_mce', f'Corrected CPU error · CPU17 · bank 1 · 0x{CE}')]
assert minute(now) == two and shouted == []                                     # also the ones from before this boot
assert mce_state(mrun, mcon, now) == {'corrected': 2, 'uncorrected': 0, 'unacked': 0, 'day': 1,
                                      'last_ts': now - 100, 'last': 'CPU17 · bank 1'}, mce_state(mrun, mcon, now)
assert minute(now + 300) == two                                                 # read again: not logged again
mcon.execute('delete from events')                                              # the user clears the Events list
mcon.commit()
assert minute(now + 600) == []                                                  # not logged again either,
assert mce_state(mrun, mcon, now + 600)['corrected'] == 2                       # and the count is still there
jlog.write_text(noise + mc(now - 100) + mc(now - 90000) + mc(now + 650, UC, cpu=3, bank=5) + mc(now - 5000, UC, cpu=4, bank=2))
assert [r[1:] for r in minute(now + 700)] == [('system_mce_uc', f'Uncorrected CPU error · CPU4 · bank 2 · 0x{UC}'),
                                              ('system_mce_uc', f'Uncorrected CPU error · CPU3 · bank 5 · 0x{UC}')]
assert shouted == [('CPU error', f'Uncorrected CPU error · CPU3 · bank 5 · 0x{UC}')]   # the one that just happened
state = mce_state(mrun, mcon, now + 700)
assert (state['corrected'], state['uncorrected'], state['unacked'], state['last']) == (2, 2, 2, 'CPU3 · bank 5'), state
(base / 'alert_prefs.json').write_text('{"enabled": false}')
os.environ['OMCONTROL_ALERT_PREFS'] = str(base / 'alert_prefs.json')
jlog.write_text(mc(now + 1100, UC, cpu=5))
assert len(minute(now + 1200)) == 3 and len(shouted) == 1                       # alerts off: logged, no pop-up
(base / 'alert_prefs.json').unlink()
mcon.execute('delete from events')
mcon.commit()
state = mce_state(mrun, mcon, now + 1200)
assert (state['uncorrected'], state['unacked']) == (3, 0), state               # cleared: acknowledged, still counted
assert mce_state(mrun, mcon, now + 1200 + 600) is not None and mce_state(mrun, mcon, now + 1200 + 601) is None   # stale
jlog.write_text('')
minute(now + 1209600 + 700)                                                     # 14 days on: only the last one is left
assert mcon.execute('select count(*) from mce').fetchone()[0] == 1
for k, v in saved.items():
    os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
# End to end: logged once, also when the run dir was lost; clearing events keeps the count.
assert sample()['mce'] is None
env['OMC_JOURNALCTL'] = str(jstub)
jlog.write_text(mc(int(time.time()) - 5))
(base / 'run/mce').unlink(missing_ok=True)
tick()
(base / 'run/mce').unlink()
tick()
assert [r[:2] for r in markers() if r[0] == 'system_mce'] == [('system_mce', f'Corrected CPU error · CPU17 · bank 1 · 0x{CE}')], markers()
got = sample()['mce']
assert (got['corrected'], got['uncorrected'], got['day'], got['last']) == (1, 0, 1, 'CPU17 · bank 1'), got
assert json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))['mce']['corrected'] == 1
kept = con.execute("select ts, type, msg from events where type glob 'system_*'").fetchall()
sp.check_call(sh + [root / 'backend/events.sh', 'clear'], env=env, stdout=sp.DEVNULL)
(base / 'run/mce').unlink()
tick()
assert sample()['mce']['corrected'] == 1 and not [r for r in markers() if r[0] == 'system_mce']
con.executemany("insert into events(ts, type, app, publisher, msg, read) values (?, ?, '', '', ?, 1)", kept)
con.commit()

# ---- temperatures: the hottest sensor per kind of part, and the part's own alarms
from diagnostics import refresh_temps, temp_state
hw = base / 'hwmon-temps'
trun = base / 'temps-run'
trun.mkdir()
def temps(t=now):
    refresh_temps(trun, t, root=str(hw))
    return [(d['name'], d['c'], d['status']) for d in temp_state(trun, t)]
chip('hwmon4', 'k10temp', temp1_input=54875, temp3_input=58375, temp1_label='Tctl')
chip('hwmon0', 'nvme', temp1_input=34850, temp1_crit=84850, temp1_alarm=0, temp2_input=37850, temp2_max=65261850)
chip('hwmon1', 'nvme', temp1_input=44850, temp1_crit=94850, temp1_alarm=0, temp2_input=58850)
chip('hwmon5', 'spd5118', temp1_input=42750, temp1_max=55000, temp1_crit=85000, temp1_max_alarm=1, temp1_crit_alarm=0)
chip('hwmon8', 'nct6687', temp1_input=99000, temp1_label='AMD TSI Addr 98h', temp1_crit=0, temp2_input=41500, temp2_crit=0,
     temp3_input=0, temp4_input=127000, temp5_input='junk', fan1_input=800)
chip('hwmon7', 'r8169_0_700:00', temp1_input=43500, temp1_max=120000)
chip('hwmon2', 'prom21_xhci', temp1_input=56459)
chip('hwmon9', 'mystery <b>', temp1_input=30400)
# Known kinds first, the rest by name; the board's CPU copy, 0, 127 and junk are not readings;
# a soft "max" (RAM at 55) and a crit of 0 are not alarms.
assert temps() == [('CPU', 58, 'ok'), ('RAM', 43, 'ok'), ('NVMe', 59, 'ok'), ('Chipset', 56, 'ok'),
                   ('Network', 44, 'ok'), ('Board', 42, 'ok'), ('mystery <b>', 30, 'ok')], temps()
chip('hwmon0', 'nvme', temp1_alarm=1)
assert ('NVMe', 59, 'alarm') in temps()                                         # the drive's own warning
chip('hwmon1', 'nvme', temp1_input=94850)
assert ('NVMe', 95, 'critical') in temps()                                      # at its critical limit: worse than an alarm
chip('hwmon0', 'nvme', temp1_alarm=0)
chip('hwmon1', 'nvme', temp1_input=44850)
chip('hwmon5', 'spd5118', temp1_crit_alarm=1)
assert ('RAM', 43, 'critical') in temps() and ('NVMe', 59, 'ok') in temps()
assert temp_state(trun, now + 180) != [] and temp_state(trun, now + 181) == []  # no minute pass: stale
xml = trun / 'gpu0.xml'
def gpu(temp, **reasons):
    xml.write_text('<gpu><clocks_event_reasons>' + ''.join(
        f'<clocks_event_reason_{k}>{v}</clocks_event_reason_{k}>' for k, v in reasons.items())
        + f'</clocks_event_reasons><temperature><gpu_temp>{temp} C</gpu_temp></temperature></gpu>')
    os.utime(xml, (now, now))
    return temps()[1]
assert gpu('34.88', sw_power_cap='Active', gpu_idle='Active', hw_thermal_slowdown='Not Active') == ('GPU', 35, 'ok')   # a power cap is a setting
assert gpu('87', hw_thermal_slowdown='Active') == ('GPU', 87, 'throttling')
assert gpu('87', sw_thermal_slowdown='Active') == ('GPU', 87, 'throttling')
os.utime(xml, (now + 0.6, now + 0.6))
assert temps()[1] == ('GPU', 87, 'throttling')                                 # written in this tick, after its clock was read
os.utime(xml, (now + 61, now + 61))
assert 'GPU' not in [d[0] for d in temps()]                                     # a clock that jumped back: not trusted
os.utime(xml, (now - 181, now - 181))
assert 'GPU' not in [d[0] for d in temps()]                                     # an old dump says nothing about now
gpu('N/A')
assert 'GPU' not in [d[0] for d in temps()]
chip('hwmon3', 'amdgpu', temp1_input=61000)
assert gpu('87', hw_thermal_slowdown='Active') == ('GPU', 61, 'ok')            # a card with its own sensor: that one
refresh_temps(trun, now, root=str(base / 'missing'))
xml.unlink()
refresh_temps(trun, now, root=str(base / 'missing'))
assert temp_state(trun, now) == []
(trun / 'temps').write_text('{"ts": 1, "temps": [{"name": "x", "c": "hot", "status": "ok"}]}')
assert temp_state(trun, 1) == []
# End to end
env['OMC_HWMON'] = str(hw)
tick()
assert sample()['temps'][0] == {'name': 'CPU', 'c': 58, 'status': 'ok'}, sample()['temps']
assert json.loads(sp.check_output([root / 'omcontrol', 'status', '--json'], env=env))['temps'][0]['name'] == 'CPU'

# ---- the bar: every tick passes on the minute pass's health line, or nothing
health = base / 'run/health'
got = tick()['health']
assert got['temps'][0] == {'name': 'CPU', 'c': 58, 'status': 'ok'} and got['mce']['corrected'] == 1, got
assert got['fans'] == sample()['fans'] and got['drives'] == sample()['drives'] and abs(got['ts'] - time.time()) < 30
assert health.read_text().count('\n') == 1 and health.stat().st_mode & 0o077 == 0
def later_tick(text):                        # a tick with no minute pass: the file is passed on, not rewritten
    health.write_text(text)
    (base / 'run/.omc_proc_min').write_text(str(int(time.time()) // 60 + 5))
    return json.loads(sp.check_output(sh + [root / 'backend/collect.sh'], env=env))['health']
assert later_tick('{"ts": 7, "fans": []}\n') == {'ts': 7, 'fans': []}
for junk in ('', 'null', '[1]', '{"ts": x}', '"ts"', '{"other": 1}', '{"ts": 1'):
    assert later_tick(junk) is None, junk
health.unlink()
(base / 'run/.omc_proc_min').write_text(str(int(time.time()) // 60 + 5))
assert json.loads(sp.check_output(sh + [root / 'backend/collect.sh'], env=env))['health'] is None
(base / 'run/.omc_proc_min').unlink()
print('pressure, status, markers, rotation, stale data, pruning, drive health, fans, machine checks, temperatures and bar health OK')
