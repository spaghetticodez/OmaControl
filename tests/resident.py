"""Resident collector worker against private fixtures. Never the live data,
run dir, desktop session or a real GPU driver.

usage: resident.py parity|faults|names|gpu|shell   (OMCONTROL_DATA_DIR = an empty temp dir)
"""
import contextlib
import ctypes
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess as sp
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
HOME = Path(os.environ['OMCONTROL_DATA_DIR'])
SH = os.environ.get('OMC_TEST_SH', 'sh').split()
SECRET = b'never-persist-this-argument'
os.umask(0o077)

PROC = HOME / 'proc' / '5000003'
PROC.mkdir(parents=True)
(PROC.parent / 'meminfo').write_text('MemTotal: 16777216 kB\n')
(PROC / 'stat').write_text('5000003 (Demo  App) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 99 0 1024\n')
(PROC / 'status').write_text('VmSwap: 4096 kB\n')
(PROC / 'io').write_text('read_bytes: 4096\nwrite_bytes: 0\n')
(PROC / 'cmdline').write_bytes(b'demo\0' + SECRET + b'\0')
(HOME / 'metrics_prefs.json').write_text('{"perProcNet":false}')
# The whole environment, so nothing of the session reaches a helper.
ENV = dict(PATH='/usr/bin:/bin', LC_ALL='C', HOME=str(HOME), TMPDIR=str(HOME),
           OMCONTROL_DATA_DIR=str(HOME), OMCONTROL_DB=str(HOME / 'history.db'),
           OMCONTROL_RUN_DIR=str(HOME / 'run'), OMC_PROC_ROOT=str(PROC.parent),
           OMC_PACMAN_LOG=str(HOME / 'missing'), OMC_NVIDIA_SMI=str(HOME / 'no-gpu'))
os.environ.clear()
os.environ.update(ENV)
GPU_KEYS = ('gpu_pct', 'gpu_mem_mb', 'gpu_mem_total_mb', 'gpu_temp', 'gpu_power_w',
            'gpu_fan_pct', 'gpu_clock_mhz', 'gpu_enc_pct', 'gpu_dec_pct')


def stock(backend=ROOT / 'backend'):
    return json.loads(sp.check_output(SH + [backend / 'collect.sh'], env=ENV, timeout=15))


def start(backend=ROOT / 'backend', stderr=None):
    return sp.Popen(['/usr/bin/python3', '-I', backend / 'resident.py', *SH],
                    env=ENV, stdin=sp.PIPE, stdout=sp.PIPE, stderr=stderr)


def ask(worker, request=b'tick\n'):
    worker.stdin.write(request)
    worker.stdin.flush()
    line = worker.stdout.readline()
    return json.loads(line) if line else 'exited'


def ended(worker):
    worker.stdin.close()
    rc = worker.wait(timeout=5)
    worker.stdout.close()
    return rc


def copy(name, replace=()):
    """A private backend; never a symlink, so edits cannot reach the source."""
    dest = HOME / name
    shutil.copytree(ROOT / 'backend', dest, ignore=shutil.ignore_patterns('__pycache__'))
    for filename, text in dict(replace).items():
        (dest / filename).write_text(text)
    return dest


def module(backend=ROOT / 'backend'):
    spec = importlib.util.spec_from_file_location('resident_under_test', backend / 'resident.py')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def verify(data, engine):
    assert data['collector_engine'] == engine, data['collector_engine']
    assert data['psi'] == dict.fromkeys(('cpu', 'mem', 'io'))
    assert 0 <= data['collector_cpu_ms'] < 60000 and 0 <= data['collector_wall_ms'] < 60000
    row, = data['processes']
    assert row['name'] == 'Demo  App' and row['swap'] == 4 and row['rss_mb'] > 0, row
    live = json.loads((HOME / 'run/proc.live').read_bytes())
    assert live['procs'] == data['processes'] and live['collector_engine'] == engine
    with contextlib.closing(sqlite3.connect(HOME / 'history.db')) as db:
        assert db.execute('pragma user_version').fetchone() == (6,)
        assert db.execute('pragma quick_check').fetchone() == ('ok',)
        assert db.execute('select count(*) from metrics where ts=?', (data['ts'],)).fetchone() == (1,)
    assert SECRET not in json.dumps(data).encode()
    for path in HOME.rglob('*'):
        if path.is_file() and 'proc' not in path.relative_to(HOME).parts:
            assert SECRET not in path.read_bytes(), path
    assert not [p.name for p in (HOME / 'run').iterdir() if p.name.rsplit('.', 1)[-1].isdigit()]


def parity():
    base = stock()
    verify(base, 'oneshot')
    worker = start()
    (HOME / 'run/.omc_proc_min').unlink()
    a = ask(worker)
    verify(a, 'resident')
    assert a.keys() == base.keys(), a.keys() ^ base.keys()
    strip = lambda rows: [{k: v for k, v in r.items() if k != 'cpu'} for r in rows]
    assert strip(a['processes']) == strip(base['processes'])
    with contextlib.closing(sqlite3.connect(HOME / 'history.db')) as db:
        saved = json.loads(db.execute('select procs from proc_history order by ts desc limit 1').fetchone()[0])
        assert saved[0]['name'] == 'Demo  App' and db.execute('select count(*) from pressure').fetchone()[0]
    stat = PROC / 'stat'
    idle = stat.read_text()
    stat.write_text(idle.replace('0 0 0 0 20 0 1', '50 0 0 0 20 0 1'))
    (PROC / 'io').write_text('read_bytes: 1048576\nwrite_bytes: 0\n')
    active = ask(worker)['processes'][0]
    assert active['cpu'] > 0 and active['io_kbs'] > 0, active
    # A reused PID has a new start time: none of the old owner's counters.
    stat.write_text(idle.replace(' 99 0 1024', ' 101 0 1024'))
    (PROC / 'io').write_text('read_bytes: 32768\nwrite_bytes: 0\n')
    reused = ask(worker)['processes'][0]
    assert reused['cpu'] == 0 and reused['io_kbs'] > 0, reused
    # Both engines share one baseline, so they can alternate tick by tick.
    assert stock()['processes'][0]['io_kbs'] == 0
    verify(ask(worker), 'resident')
    window = json.loads(sp.check_output(SH + [ROOT / 'backend/sample-json.sh'], env=ENV, timeout=15))
    assert window['p_list'] and window['collector_engine'] == 'resident'
    status = json.loads(sp.check_output([ROOT / 'omcontrol', 'status', '--json'], env=ENV, timeout=15))
    assert status['collector_engine'] == 'resident'
    assert worker.poll() is None and ended(worker) == 0
    verify(stock(), 'oneshot')
    for bad in (b'run something\n', b'tick extra\n', b'x' * 2048, b'tic', b'\n'):
        worker = start()
        out, _ = worker.communicate(bad, timeout=5)
        assert not out and worker.returncode == 2, (bad[:12], len(out), worker.returncode)
    print('same fields and rows as the one-shot collector, live deltas, PID reuse, EOF, closed requests')


def faults():
    stock()
    worker = start()
    verify(ask(worker), 'resident')
    before = (HOME / 'run/proc.live').read_bytes()
    with open(HOME / '.omc_collect.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        assert ask(worker) is None and (HOME / 'run/proc.live').read_bytes() == before
    with contextlib.closing(sqlite3.connect(HOME / 'history.db')) as db, db:
        db.execute("create trigger reject before insert on metrics begin select raise(fail,'test'); end")
    assert ask(worker) is None and (HOME / 'run/proc.live').read_bytes() == before
    with contextlib.closing(sqlite3.connect(HOME / 'history.db')) as db, db:
        db.execute('drop trigger reject')
    verify(ask(worker), 'resident')
    assert ended(worker) == 0

    # Updated on disk while running: stop before the next tick mixes versions.
    live = copy('updated')
    worker = start(live)
    verify(ask(worker), 'resident')
    text = (live / 'proc-sample.py').read_text()
    (live / 'proc-sample.py').unlink()
    (live / 'proc-sample.py').write_text(text)
    assert ask(worker) == 'exited' and ended(worker) == 3

    # A collect.sh that does not know the worker samples by itself.
    old = copy('older')
    script = (old / 'collect.sh').read_text()
    assert script.count('"${OMC_RESIDENT:-}" = 1') == 1
    (old / 'collect.sh').write_text(script.replace('"${OMC_RESIDENT:-}" = 1', '"" = 1'))
    worker = start(old)
    verify(ask(worker), 'oneshot')
    assert ended(worker) == 0

    # The sampler itself failing ends the worker; the caller falls back.
    broken = copy('broken', {'proc-sample.py': 'def sample(*args):\n    raise RuntimeError("fixture")\n'})
    worker = start(broken, stderr=sp.DEVNULL)
    assert ask(worker) == 'exited' and ended(worker) == 4
    verify(stock(), 'oneshot')

    (HOME / 'flood.json').write_text(json.dumps({'pad': 'x' * 4000}))  # valid, but over the cap
    for name, body in [('stalled', '#!/bin/sh\necho $$ >"$OMCONTROL_DATA_DIR/stalled.pid"\nsleep 30 &\nwait\n'),
                       ('deaf', '#!/bin/sh\ntrap "" TERM\necho $$ >"$OMCONTROL_DATA_DIR/stalled.pid"\nwhile :; do sleep 1; done\n'),
                       ('flood', '#!/bin/sh\ncat "$OMCONTROL_DATA_DIR/flood.json"\n'),
                       ('garbage', '#!/bin/sh\necho "{not json"\n'),
                       ('array', '#!/bin/sh\necho "[1]"\n'),
                       ('failed', '#!/bin/sh\necho "{}"\nexit 1\n')]:
        fixture = module(copy(name, {'collect.sh': body}))
        fixture.DEADLINE, fixture.GRACE, fixture.LIMIT = 0.6, 0.6, 1024
        began = time.monotonic()
        assert fixture.Worker(SH).tick() is None, name
        assert time.monotonic() - began < 4, name
        if name in ('stalled', 'deaf'):
            group = int((HOME / 'stalled.pid').read_text())
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                try:
                    os.killpg(group, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            else:
                raise AssertionError(name + ': collector group survived its deadline')
    # Bytes that are not UTF-8 in a sample (a mount point, a GPU name) cost
    # no tick: they are replaced, as the bar does for the one-shot path.
    fixture = module(copy('latin', {'collect.sh': '#!/bin/sh\nprintf \'{"name":"a\\377b"}\\n\'\n'}))
    assert fixture.Worker(SH).tick() == {'name': 'a\ufffdb'}
    print('lock and write failures, update on disk, older collector, sampler failure, deadline and reply cap')


def fake(pid, comm, state=b'S', ppid=1):
    entry = PROC.parent / str(pid)
    entry.mkdir()
    (entry / 'stat').write_bytes(b'%d (%s) %s %d 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 99 0 1024\n' % (pid, comm, state, ppid))
    (entry / 'status').write_text('VmSwap: 0 kB\n')
    (entry / 'io').write_text('read_bytes: 0\nwrite_bytes: 0\n')


def names():
    """New-app detection from the worker's own /proc pass instead of ps."""
    odd = b'omc\xc3\xa9\xff t'  # valid UTF-8, an invalid byte, a space
    child = os.fork()
    if child == 0:
        ctypes.CDLL(None).prctl(15, odd, 0, 0, 0)  # PR_SET_NAME
        time.sleep(60)
        os._exit(0)
    try:
        time.sleep(0.2)
        launched = lambda data: sorted(app['name'] for app in data['new_apps'])
        # One-shot: real ps, real processes. Seen once, then a new app.
        assert 'omc??? t' not in launched(stock())
        assert 'omc??? t' in launched(stock()), 'ps prints such a name differently here'
    finally:
        os.kill(child, 9)
        os.waitpid(child, 0)

    fake(5000004, b'omc-fresh-app')
    fake(5000005, b'Demo  App')  # a second process of a known name
    fake(5000006, b'kfixture', ppid=2)  # kernel thread
    fake(2, b'kthreadd', ppid=0)
    fake(5000007, b'gone-app', state=b'Z')
    fake(5000008, b'sleep')  # helper names never count
    fake(5000009, odd + b'2')
    worker = start()
    first = ask(worker)
    # First sight of the fixture names: candidates, nothing promoted yet.
    assert first['collector_engine'] == 'resident' and first['new_apps'] == [], launched(first)[:3]
    assert len(first['processes']) == 8 and '\ufffd' in json.dumps(first['processes'], ensure_ascii=False)
    assert launched(ask(worker)) == ['Demo  App', 'omc-fresh-app', 'omc??? t2']
    assert ask(worker)['new_apps'] == []
    seen = (HOME / 'apps_seen').read_text().split('\n')
    assert 'omc-fresh-app' in seen and 'omc??? t' in seen and not {'kfixture', 'kthreadd', 'gone-app', 'sleep'} & set(seen)
    with contextlib.closing(sqlite3.connect(HOME / 'history.db')) as db:
        logged = [r[0] for r in db.execute("select app from events where msg like 'App started:%' order by app")]
    assert logged.count('omc-fresh-app') == 1 and logged.count('omc??? t2') == 1, len(logged)
    assert ended(worker) == 0
    assert not [p.name for p in (HOME / 'run').iterdir() if p.name.rsplit('.', 1)[-1].isdigit()]

    # A worker that lists no names (older, or nothing to list): ps as before.
    plain = copy('plain')
    text = (plain / 'resident.py').read_text()
    listing = "os.path.join(run, '.omc_names.%d' % pid)"
    assert text.count(listing) == 1
    (plain / 'resident.py').write_text(text.replace(listing, 'None'))
    (HOME / 'apps_seen').unlink()
    worker = start(plain)
    assert ask(worker)['collector_engine'] == 'resident'
    candidates = (HOME / 'run/apps_cand').read_text().split('\n')
    assert 'python3' in candidates and 'omc-fresh-app' not in candidates
    assert ended(worker) == 0
    print('names from the worker: userspace only, helpers filtered, ps spelling, once per app; ps without a list')


class FakeNvml:
    """Just the calls nvml.py makes; byref arguments expose the target as _obj."""
    def __init__(self):
        self.rc = {}
        self.inits = self.shutdowns = 0
        self.values = dict(Temperature=41, PowerUsage=96330, FanSpeed=30, ClockInfo=2520,
                           EncoderUtilization=3, DecoderUtilization=4)

    def nvmlInit_v2(self):
        self.inits += 1
        return self.rc.get('Init', 0)

    def nvmlShutdown(self):
        self.shutdowns += 1
        return 0

    def nvmlDeviceGetHandleByIndex_v2(self, index, handle):
        assert index == 0
        return self.rc.get('Handle', 0)

    def nvmlDeviceGetUtilizationRates(self, handle, rates):
        rates._obj[0] = 12
        return self.rc.get('UtilizationRates', 0)

    def nvmlDeviceGetMemoryInfo_v2(self, handle, memory):
        memory._obj.used, memory._obj.total = 2150 * 1048576, 32607 * 1048576
        return self.rc.get('MemoryInfo_v2', 0)

    def __getattr__(self, name):
        key = name.replace('nvmlDeviceGet', '')
        if key not in self.values:
            raise AttributeError(name)

        def call(handle, *args):
            target = args[1] if key in ('ClockInfo', 'Temperature') else args[0]
            target._obj.value = self.values[key]
            return self.rc.get(key, 0)
        return call


def gpu():
    spec = importlib.util.spec_from_file_location('nvml_under_test', ROOT / 'backend/nvml.py')
    nvml = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(nvml)
    lib = FakeNvml()
    card = nvml.GPU(lib)
    assert card.read() == '12,2150,32607,41,96.33,30,2520,3,4', card.read()
    lib.rc = dict(FanSpeed=3, PowerUsage=3, EncoderUtilization=3)
    assert card.read() == '12,2150,32607,41,0.00,0,2520,0,4', card.read()
    for failing in (dict(FanSpeed=1), dict(Temperature=3), dict(UtilizationRates=15), dict(MemoryInfo_v2=3)):
        lib.rc = failing
        try:
            card.read()
            raise AssertionError('accepted %r' % failing)
        except OSError:
            pass
    lib.rc, lib.values['EncoderUtilization'] = {}, 101
    try:
        card.read()
        raise AssertionError('accepted an impossible percentage')
    except OSError:
        pass
    card.close()
    for failing in (dict(Init=1), dict(Handle=6)):
        lib = FakeNvml()
        lib.rc = failing
        try:
            nvml.GPU(lib)
            raise AssertionError('accepted %r' % failing)
        except OSError:
            assert lib.shutdowns == ('Handle' in failing)

    # collect.sh takes the worker's line over the per-tick nvidia-smi query;
    # identity still comes from the (stubbed) XML dump.
    stub = HOME / 'no-gpu'
    stub.write_text('#!/bin/sh\ncase "$1" in\n'
                    '--query-gpu=*) printf "%s\\n" "55, 42, 1024, 33.25, 45.7, 11, 1440, 7, 8" ;;\n'
                    '*) printf "%s\\n" "<product_name>Fixture GPU</product_name>" ;;\nesac\n')
    stub.chmod(0o700)
    res = module()
    lib = FakeNvml()
    made = []

    def factory():
        made.append(1)
        return nvml.GPU(lib)
    worker = res.Worker(SH, gpu_factory=factory)
    fast = worker.tick()
    assert [fast[k] for k in GPU_KEYS] == [12, 2150, 32607, 41, 96.33, 30, 2520, 3, 4]
    assert fast['gpu_name'] == 'Fixture GPU' and fast['collector_engine'] == 'resident'
    assert worker.tick()['gpu_pct'] == 12 and len(made) == 1 and lib.inits == 1
    lib.rc = dict(UtilizationRates=15)  # e.g. the driver went away under the handle
    slow = worker.tick()
    assert [slow[k] for k in GPU_KEYS] == [55, 42, 1024, 33.25, 45.7, 11, 1440, 7, 8]
    assert lib.shutdowns == 1 and worker.gpu is None
    lib.rc = {}
    assert worker.tick()['gpu_pct'] == 55 and len(made) == 1, 'retried NVML before the pause ended'
    worker.gpu_retry = 0
    assert worker.tick()['gpu_pct'] == 12 and len(made) == 2
    worker.close()
    assert lib.shutdowns == 2
    # Without an injected adapter the nvidia-smi stub switches NVML off.
    plain = res.Worker(SH)
    assert plain.tick()['gpu_pct'] == 55 and plain.gpu is None
    print('NVML line format, unsupported and failing queries, fallback to nvidia-smi and paused retry')


def shell():
    """The real QML supervisor and a real worker in an offscreen Quickshell
    with its own runtime, config, cache and data directories."""
    private = {k: str(HOME / 'xdg') for k in ('XDG_RUNTIME_DIR', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME',
                                              'XDG_STATE_HOME', 'XDG_DATA_HOME')}
    (HOME / 'xdg').mkdir(mode=0o700)
    (HOME / 'qml').mkdir()
    backend = copy('backend')  # the harness replaces one of its files
    for source in ('ResidentCollector.qml', 'Model.js', 'tests/ResidentHarness.qml'):
        shutil.copy(ROOT / source, HOME / 'qml')
    run = sp.run(['qs', '--path', HOME / 'qml/ResidentHarness.qml', '--no-color'], timeout=90,
                 env=dict(ENV, **private, OMC_TEST_BACKEND=str(backend), QT_QPA_PLATFORM='offscreen',
                          QT_QPA_PLATFORMTHEME='', QT_STYLE_OVERRIDE='Fusion'),
                 stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.STDOUT, text=True)
    verdict = [line.split('RESIDENT_TEST ', 1)[1] for line in run.stdout.splitlines() if 'RESIDENT_TEST ' in line]
    assert verdict == ['PASS'], verdict or run.stdout[-2000:]
    assert sp.run(['pgrep', '-f', str(backend / 'resident.py')], stdout=sp.DEVNULL).returncode == 1, \
        'a worker outlived its shell'
    with open(HOME / '.omc_collect.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # the harness's lock holder may outlive it briefly
    verify(stock(), 'oneshot')
    print('supervisor: start, single in-flight poll, backoff, restart, update, empty replies, stall, stop; worker gone with the shell')


if __name__ == '__main__':
    {'parity': parity, 'faults': faults, 'names': names, 'gpu': gpu, 'shell': shell}[sys.argv[1]]()
