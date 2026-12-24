"""Shared /proc checks for manual actions and automatic rules."""
import os
from pathlib import Path


def ancestors():
    skip = {1}
    pid = os.getpid()
    while pid > 1 and pid not in skip:
        skip.add(pid)
        # comm can contain spaces, parentheses and newlines.
        stat = Path(f'/proc/{pid}/stat').read_bytes().rsplit(b')', 1)[1]
        pid = int(stat.split()[1])
    return skip


def match(pid, names, protected):
    try:
        comm = os.fsdecode(Path(f'/proc/{pid}/comm').read_bytes().removesuffix(b'\n'))
        exe = os.path.basename(os.readlink(f'/proc/{pid}/exe')).removesuffix(' (deleted)')
    except OSError:
        return None
    hit = comm if comm in names else exe if exe in names else None
    if not hit or protected(comm) or protected(exe):
        return None
    return hit, exe


def targets(names, protected):
    skip = ancestors()
    for entry in os.listdir('/proc'):
        if not entry.isdigit() or int(entry) in skip:
            continue
        pid = int(entry)
        result = match(pid, names, protected)
        if result:
            yield pid, *result
