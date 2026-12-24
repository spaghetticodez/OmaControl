#!/usr/bin/python3
"""OmaControl resident sampler: one collector tick per request, on pipes.

Optional replacement for starting `collect.sh` once per poll. The bar keeps
this process alive and writes "tick\\n" to its stdin; each request runs the
unchanged collect.sh once and answers with one line: its JSON on one line,
or `null` when the tick produced nothing (lock held elsewhere, failed
write). What stays resident is only what was expensive to start every poll:
the Python process sampler (whose /proc pass also lists the running program
names, sparing collect.sh a ps scan) and, on NVIDIA, an NVML handle. History, events,
retention, rules and every SQLite write remain in collect.sh.

No socket, no listener, no arguments from the peer: the only accepted
request is the literal tick. Ends at EOF on stdin, so it cannot outlive the
shell that started it.

usage: resident.py [SHELL [ARG...]]     (default /bin/sh; tests pass theirs)

Exit: 0 EOF, 2 unknown request, 3 backend files changed on disk (start a
fresh worker), 4 sampler failure. A lost reply is never replayed here; the
caller decides what the next poll does.
"""
import importlib.util
import json
import os
import select
import shutil
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
LIMIT = 1048576  # reply cap, as OMCONTROL_MAX_OUT_BYTES for the one-shot path
DEADLINE = 10.0  # per tick, then SIGTERM to collect.sh's group
GRACE = 2.0      # then SIGKILL: the bar's `timeout -k 2 10` for the one-shot
GPU_RETRY = 60.0
PARTS = ('resident.py', 'proc-sample.py', 'nvml.py')


def load(name, filename):
    # `python3 -I` keeps this directory off sys.path; load siblings by path.
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def signature():
    """Identity of the code held in memory. collect.sh is read fresh every
    tick, so after an update the resident half must not lag behind it."""
    try:
        return [(s.st_ino, s.st_size, s.st_mtime_ns)
                for s in (os.stat(os.path.join(HERE, p)) for p in PARTS)]
    except OSError:
        return None


class Worker:
    def __init__(self, shell, gpu_factory=None):
        self.shell = list(shell)
        self.sampler = load('omc_proc_sample', 'proc-sample.py')
        self.gpu_factory = gpu_factory
        self.gpu = None
        self.gpu_retry = 0.0

    def close(self):
        if self.gpu:
            self.gpu.close()
            self.gpu = None

    def gpu_line(self):
        """NVML fields for collect.sh, or '' to let it run nvidia-smi."""
        factory = self.gpu_factory
        if factory is None:
            # Same switch as collect.sh: a stub (tests) or no NVIDIA tools at
            # all means no NVIDIA probe from here either.
            if 'OMC_NVIDIA_SMI' in os.environ or not shutil.which('nvidia-smi'):
                return ''
        if time.monotonic() < self.gpu_retry:
            return ''
        try:
            if self.gpu is None:
                self.gpu = (factory or load('omc_nvml', 'nvml.py').GPU)()
            return self.gpu.read()
        except (OSError, AttributeError):
            # Driver reload, suspend, missing symbol: all-or-nothing. Drop the
            # handle and leave the GPU to nvidia-smi for a while.
            if self.gpu:
                try:
                    self.gpu.close()
                except (OSError, AttributeError):
                    pass
                self.gpu = None
            self.gpu_retry = time.monotonic() + GPU_RETRY
            return ''

    def sample(self, run, pid):
        """Write what collect.sh expects from proc-sample.py; return its reply."""
        if not os.path.isabs(run) or not os.path.isdir(run):
            raise OSError('run directory')
        begin = time.process_time()
        # Names follow collect.sh's scratch files for its own pid ($$).
        with open(os.path.join(run, '.omc_ps.%d' % pid), 'w') as out:
            if self.sampler.sample(os.path.join(run, 'proc.state'),
                                   os.path.join(run, '.omc_proc_io_rate.%d' % pid), 20,
                                   os.path.join(run, '.omc_psi.%d' % pid), out,
                                   os.path.join(run, '.omc_names.%d' % pid)):
                raise OSError('sampler')
        line = self.gpu_line()
        return ('%d %s\n' % (round(1000 * (time.process_time() - begin)), line)).encode('ascii')

    def tick(self):
        """Parsed collect.sh output, or None. Raises when sampling itself fails."""
        child = subprocess.Popen(
            self.shell + [os.path.join(HERE, 'collect.sh')],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            env=dict(os.environ, OMC_RESIDENT='1'), start_new_session=True)
        end = time.monotonic() + DEADLINE
        try:
            buf = read(child.stdout, end, first_line=True)
            if buf.startswith(b'sample ') and buf.count(b'\n') == 1 and buf.endswith(b'\n'):
                # collect.sh holds the collector lock and waits for this reply.
                reply = self.sample(os.fsdecode(buf[7:-1]), child.pid)
                try:
                    child.stdin.write(reply)
                    child.stdin.flush()
                except BrokenPipeError:
                    pass
                buf = b''
            # Anything else is a collector that sampled by itself (an older
            # collect.sh during an update) or one that lost the lock.
            try:
                child.stdin.close()
            except BrokenPipeError:
                pass
            buf += read(child.stdout, end)
            rc = child.wait(timeout=max(0.0, end - time.monotonic()))
        except (TimeoutError, subprocess.TimeoutExpired, OverflowError):
            return None
        finally:
            stop(child)
        if rc or not buf:
            return None
        try:
            data = json.loads(buf.decode('utf-8', 'replace'))
        except ValueError:
            return None
        return data if isinstance(data, dict) else None


def read(pipe, end, first_line=False):
    """Up to EOF (or the first newline). TimeoutError at the deadline,
    OverflowError beyond the reply cap."""
    buf = bytearray()
    fd = pipe.fileno()
    while True:
        if not select.select([fd], [], [], max(0.0, end - time.monotonic()))[0]:
            raise TimeoutError
        chunk = os.read(fd, 65536)
        if not chunk:
            return bytes(buf)
        buf += chunk
        if len(buf) > LIMIT:
            raise OverflowError
        if first_line and b'\n' in buf:
            return bytes(buf)


def stop(child):
    """Reap collect.sh; past the deadline, end its whole process group."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        if child.poll() is not None:
            break
        # Not reaped yet, so the pid (and group id) still names our child.
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=GRACE)
        except subprocess.TimeoutExpired:
            pass
    for pipe in (child.stdin, child.stdout):
        try:
            pipe.close()
        except OSError:
            pass


def main(argv):
    os.umask(0o077)
    worker = Worker(argv[1:] or ['/bin/sh'])
    loaded = signature()
    requests, replies = sys.stdin.buffer, sys.stdout.buffer
    try:
        while True:
            line = requests.readline(6)
            if not line:
                return 0
            if line != b'tick\n':
                return 2
            if loaded is None or signature() != loaded:
                return 3
            try:
                data = worker.tick()
            except Exception as e:  # noqa: BLE001 - report the class, never data
                print('omcontrol resident: sampling failed (%s)' % type(e).__name__, file=sys.stderr)
                return 4
            try:
                text = json.dumps(data, separators=(',', ':'), allow_nan=False)
            except ValueError:
                text = 'null'
            try:
                replies.write(text.encode('ascii') + b'\n')
                replies.flush()
            except BrokenPipeError:
                return 0
    finally:
        worker.close()


if __name__ == '__main__':
    sys.exit(main(sys.argv))
