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
print('pressure, status, markers, rotation, stale data and pruning OK')
