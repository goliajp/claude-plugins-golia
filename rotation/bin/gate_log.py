"""Fetch the wrapper log, authenticate the run markers and parse the isolated test output."""
import hashlib
import os
import re
import subprocess
import tempfile

RUN_LINE = re.compile(rb'ROTATION-RUN ([0-9a-f]{32}) kind=(\S+) sha=([0-9a-f]{40})$')
END_LINE = re.compile(rb'ROTATION-END ([0-9a-f]{32}) rc=(0|[1-9][0-9]{0,2})$')
COUNT_LINE = re.compile(r'GATE-COLLECT sha=([0-9a-f]{7,40}) pass=([0-9]+) fail=([0-9]+) skip=([0-9]+)$')
RUN_LOG = re.compile(r'(/|~/)[A-Za-z0-9._/+-]+$')


class Refuse(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


def env_without_run(**extra):
    env = {k: v for k, v in os.environ.items() if k != 'ROTATION_GATE_RUN'}
    env.update(extra)
    return env


def run_cmd(argv, timeout, env):
    try:
        r = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, env=env)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return None, b'', b''
    except OSError as e:
        raise Refuse(7, f"could not start {argv[0]}: {e}") from e


def fetch(state, sha, token, remote, timeout):
    host, run_log = remote['host'], remote['runLog']
    d = os.path.join(state, 'gate-collect')
    os.makedirs(d, exist_ok=True)
    n = 1
    while True:
        stem = os.path.join(d, f'{sha}-{token}.{n}')
        dest = stem + '.log'
        if not os.path.lexists(dest) and not os.path.lexists(stem + '.slice'):
            break
        n += 1
    cmd = os.environ.get('ROTATION_GATE_COLLECT_FETCH_CMD', '')
    if cmd:
        argv = ['bash', '--', cmd, host, run_log, dest]
        rc, _, err = run_cmd(argv, timeout, env_without_run(ROTATION_GATE_PLATFORM='', ROTATION_GATE_SHA=sha))
    else:
        try:
            with open(dest, 'xb') as out:
                p = subprocess.run(['ssh', '-n', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', host,
                                    f"cat {run_log}"], stdin=subprocess.DEVNULL, stdout=out,
                                   stderr=subprocess.PIPE, timeout=timeout, env=env_without_run())
                rc, err = p.returncode, p.stderr
        except subprocess.TimeoutExpired:
            rc, err = None, b''
        except OSError as e:
            raise Refuse(7, f"ssh could not fetch {run_log} from {host}: {e}") from e
    what = 'ROTATION_GATE_COLLECT_FETCH_CMD' if cmd else 'ssh'
    if rc is None:
        raise Refuse(7, f"{what} did not end within {timeout} s fetching {run_log} from {host}")
    if rc != 0:
        tail = err.decode('utf-8', 'replace').strip().splitlines()[-1:] or ['']
        raise Refuse(7, f"{what} exited {rc} fetching {run_log} from {host}: {tail[0]}")
    if not os.path.isfile(dest) or os.path.islink(dest):
        raise Refuse(7, f"{what} exited 0 but left no file at {dest}")
    return dest


def verify(path, sha, token, kind):
    try:
        with open(path, 'rb') as f:
            data = f.read()
    except OSError as e:
        raise Refuse(7, f"could not read the fetched log {path}: {e}") from e
    if b'\0' in data:
        raise Refuse(9, f"{path} holds a NUL byte: not a log the wrapper wrote whole")
    if not data.endswith(b'\n'):
        raise Refuse(9, f"{path} does not end with a newline: the job did not finish, or the log was cut short")
    lines = data[:-1].split(b'\n')
    m = RUN_LINE.match(lines[0])
    if not m or m.group(1).decode() != token:
        raise Refuse(9, f"the first line of {path} is not the ROTATION-RUN line of run {token}: the wrapper did not "
                        f"create this file, or it was truncated or replaced")
    if m.group(2).decode('utf-8', 'replace') != kind:
        raise Refuse(9, f"the ROTATION-RUN line of {path} names kind {m.group(2).decode('utf-8', 'replace')}, the row {kind}")
    e = END_LINE.match(lines[-1]) if len(lines) > 1 else None
    if not e or e.group(1).decode() != token or int(e.group(2)) > 255:
        raise Refuse(9, f"the last line of {path} is not the ROTATION-END line of run {token}: the job did not finish, "
                        f"the log was cut short, or something wrote after its end")
    for n, l in enumerate(lines[1:-1], 2):
        if l.startswith(b'ROTATION-RUN') or l.startswith(b'ROTATION-END'):
            raise Refuse(9, f"line {n} of {path} is another marker line: the log is not one run's")
    if m.group(3).decode() != sha:
        raise Refuse(10, f"the ROTATION-RUN line of {path} records sha {m.group(3).decode()}, the run is {sha}")
    body = lines[1:-1]
    if not any(body):
        raise Refuse(9, f"{path} holds nothing between its ROTATION-RUN and ROTATION-END lines")
    return b''.join(l + b'\n' for l in body), int(e.group(2)), hashlib.sha256(data).hexdigest()


def parse(sha, slice_bytes, timeout):
    cmd = os.environ['ROTATION_GATE_COLLECT_PARSE_CMD']
    with tempfile.TemporaryDirectory(prefix='rotation-collect-') as d:
        p = os.path.join(d, 'slice.log')
        with open(p, 'wb') as f:
            f.write(slice_bytes)
        rc, out, _ = run_cmd(['bash', '--', cmd, sha, p], timeout, env_without_run(ROTATION_GATE_PLATFORM=''))
    if rc is None:
        raise Refuse(7, f"ROTATION_GATE_COLLECT_PARSE_CMD did not end within {timeout} s")
    if rc != 0:
        raise Refuse(7, f"ROTATION_GATE_COLLECT_PARSE_CMD exited {rc}: it could not count the slice")
    text = out.decode('utf-8', 'replace')
    if text.endswith('\n'):
        text = text[:-1]
    m = COUNT_LINE.match(text) if '\n' not in text else None
    if not m:
        raise Refuse(8, f"ROTATION_GATE_COLLECT_PARSE_CMD printed {text[:200]!r}: its output is exactly one line "
                        f"'GATE-COLLECT sha=<7-40 hex> pass=<n> fail=<n> skip=<n>'")
    try:
        return m.group(1), int(m.group(2)), int(m.group(3)), int(m.group(4))
    except ValueError as e:
        raise Refuse(8, 'ROTATION_GATE_COLLECT_PARSE_CMD printed a count too large to read') from e
