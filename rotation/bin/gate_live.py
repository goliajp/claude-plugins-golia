#!/usr/bin/env python3
"""The liveness lock of a gate run: <state>/gate-run/<token>.live, flocked exclusive on descriptor 198 by the
launcher (adapter_run.sh gate) and inherited by everything the gate command starts on this machine. A flock belongs
to the open file description, so it stays held after this helper exits, until the last process holding descriptor
198 has exited.

  take             flock descriptor 198 exclusive, non-blocking          exit 0 taken · 1 not
  probe <path>     from a separate open of <path>, try the same flock    exit 0 held by someone else · 1 free ·
                   (released at once when obtained)                      2 the file cannot be opened
  launch <path>    record that a wrapped job is about to start (exit 2 if the descriptor is outside the run)
  exit <path> <rc> record the gate command's observed exit before writing gate.exit
  write-error <path> <kind>  record an event append failure inside the launcher tree
  prune <dir> <events> <host>  remove released lock files for runs with a recorded gate.end on this host
"""
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def take():
    try:
        fcntl.flock(198, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as e:
        print(f"gate_live: flock on descriptor 198: {e}", file=sys.stderr)
        return 1
    return 0


def probe(path):
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError as e:
        print(f"gate_live: {path}: {e}", file=sys.stderr)
        return 2
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return 0
    except OSError as e:
        print(f"gate_live: flock on {path}: {e}", file=sys.stderr)
        return 2
    finally:
        os.close(fd)
    return 1


def note(path, text):
    try:
        fd = os.fstat(198)
        named = os.stat(path)
    except OSError:
        return 2
    if (fd.st_dev, fd.st_ino) != (named.st_dev, named.st_ino):
        return 2
    data = (text + '\n').encode('ascii')
    try:
        if os.write(198, data) != len(data):
            raise OSError('short write')
    except OSError as e:
        print(f'gate_live: could not write to {path}: {e}', file=sys.stderr)
        try:
            os.unlink(path)
        except OSError as unlink_error:
            print(f'gate_live: could not remove {path}: {unlink_error}', file=sys.stderr)
        return 1
    return 0


def receipts(fd):
    data = os.pread(fd, os.fstat(fd).st_size, 0)
    lines = data.split(b'\n')
    if lines.pop():
        raise ValueError('the liveness file ends in a cut receipt')
    launches = 0
    rc = None
    for line in lines:
        if line == b'launch':
            launches += 1
        elif rc is None and re.fullmatch(rb'exit [0-9]{1,3}', line) and int(line[5:]) <= 255:
            rc = int(line[5:])
        elif line.startswith(b'write-error '):
            raise ValueError('could not append ' + line[len(b'write-error '):].decode('ascii'))
        else:
            raise ValueError('the liveness file contains an invalid or duplicate receipt')
    return launches, rc


def lock_holders(path):
    try:
        r = subprocess.run(['lsof', '-t', '--', path], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return ''
    return ' '.join(r.stdout.split())


def prune(live_dir, events_path, host):
    local_runs, completed = set(), set()
    with open(events_path, 'rb') as events:
        for line in events:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            token = e.get('run') if isinstance(e, dict) else None
            if not isinstance(token, str) or not re.fullmatch('[0-9a-f]{32}', token):
                continue
            start = e.get('start')
            if e.get('kind') == 'gate.start' and isinstance(start, dict) and start.get('host') == host:
                local_runs.add(token)
            elif e.get('kind') == 'gate.end':
                completed.add(token)
    for token in local_runs & completed:
        path = Path(live_dir, token + '.live')
        try:
            with path.open('rb') as live:
                fcntl.flock(live, fcntl.LOCK_EX | fcntl.LOCK_NB)
                path.unlink()
        except (BlockingIOError, FileNotFoundError):
            continue
    return 0


def main(argv):
    if argv[:1] == ['take'] and len(argv) == 1:
        return take()
    if argv[:1] == ['probe'] and len(argv) == 2:
        return probe(argv[1])
    if argv[:1] == ['launch'] and len(argv) == 2:
        return note(argv[1], 'launch')
    if argv[:1] == ['exit'] and len(argv) == 3:
        return note(argv[1], 'exit ' + argv[2])
    if argv[:1] == ['write-error'] and len(argv) == 3:
        return note(argv[1], 'write-error ' + argv[2])
    if argv[:1] == ['prune'] and len(argv) == 4:
        return prune(*argv[1:])
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
