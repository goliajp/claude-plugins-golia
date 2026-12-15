#!/usr/bin/env python3
"""`adapter_run.sh gate --collect <sha>` after gate_collect.sh checked the arguments and the commands: the gate.end
of a single-platform gate run that ended on its runner after its launcher lost the ssh, written only when every
recorded fact and every line of the job's log prove one finished run. Anything absent, duplicated, unreadable or
unprovable is a refusal: exit <code>, one line on stderr starting `gate --collect:`, nothing appended.

  1  the lane's collect lock <state>/gate-collect.lock (flock, non-blocking)          held: 14
  3  one snapshot of events.jsonl (its bytes and length); every decision reads it
  4  the argument resolved to one full sha (gate.start / gate rows on record, git)   more than one: 2
  5  the run: the token (envelope `run`) of the last gate.start of that sha          none: 13 when gate rows of the
                                                                                    sha exist, else 4; no valid
                                                                                    token: 13
  3b from the sha's first gate.start on, a line that is not a JSON object, or a
     file that does not end with a newline                                         11
  6  a gate.end of the run, or of the sha (full, or a prefix of 7+ hex)              6
  7  two gate.start or two gate.exit of the run: 11 · its gate.exit rc 0, 1, 2 or
     not an integer: 12
  8  after its gate.start, a gate.start / gate.exit / gate.end / gate remote.start
     of another or no token, unless it names another full sha                       11
  9  the run's gate rows: none: 13 (no runner job through the kernel) · the multi-
     platform shape (a host-less row, remote.platforms, a gate-<platform> row): 13
     (not collected in this version) · two rows, or a row of another sha: 11
  11 the job row not started by the kernel wrapper (remote.wrapped, remote.runLog): 13 ·
     another remote.start of the run with no remote.end of the run: 11
  12 a remote.end of the run, or a token-less one that touches it, not exactly ok
     with rc absent or 0; a remote.abandon of it                                     12
  13 the run and every earlier launcher of the commit have released their liveness
     locks on this machine (held to the end)                                       12
     one wrapped launch receipt, and no receipt of a gate exit 0 through 2          11–13
  14 fetch the job's file (remote.runLog): ssh, or ROTATION_GATE_COLLECT_FETCH_CMD   7
     verify it: first line its ROTATION-RUN (token, kind), last line its
     ROTATION-END, no other marker line, no NUL, ends with a newline, a slice
     with a non-empty line                                                          9
     its RUN sha is another commit's                                                10
     parse the slice alone (ROTATION_GATE_COLLECT_PARSE_CMD <sha> <slice file>):
     failed or timed out 7 · not exactly one GATE-COLLECT line 8
     the line's sha not a prefix of the sha (7+ hex), no test counted, or the job
     exited non-zero while no test failed                                           10
  16 append under the events flock, after checking the file's first <length> bytes
     are the snapshot's                                                             changed: 11 · write failed: 2
  17 `N pass / F fail / S skip` on stdout, `gate --collect: collected <sha> run=<token>` on stderr; exit 0 when
     F = 0, else 1

usage: gate_collect.py <events.jsonl> <state dir> <project dir> <vcs bin> <sha> <hostname> <rotationId> <head> <lane>
"""
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time

from gate_jobs import gate_kind, log_path, open_jobs
from gate_live import lock_holders, receipts
from gate_log import RUN_LOG, Refuse, fetch, parse, verify

HEX32 = re.compile(r'[0-9a-f]{32}$')
HEX40 = re.compile(r'[0-9a-f]{40}$')
HOST = re.compile(r'[A-Za-z0-9._@-]+')
CONTRACT = 'docs/configuration.md#the-gate-collect-command'


def obj(e, key):
    v = e.get(key)
    return v if isinstance(v, dict) else {}


def is_row(e):
    return e.get('kind') == 'remote.start' and gate_kind(obj(e, 'remote').get('kind'))


def sha_of(e):
    k = e.get('kind')
    if k == 'gate.start':
        return obj(e, 'start').get('sha')
    if k == 'gate.exit':
        return obj(e, 'exit').get('sha')
    if k == 'gate.end':
        return obj(e, 'gate').get('sha')
    return obj(e, 'remote').get('sha')


def full(s):
    return isinstance(s, str) and bool(HEX40.fullmatch(s))


def run_token(s):
    return isinstance(s, str) and bool(HEX32.fullmatch(s))


def git_commits(vcs, proj, prefix):
    """the commits the version control knows by this prefix; [] when it knows none or cannot answer"""
    if not proj or not vcs:
        return []
    try:
        r = subprocess.run([vcs, '-C', proj, 'rev-parse', f'--disambiguate={prefix}'], capture_output=True,
                           text=True, timeout=30)
        objs = r.stdout.split() if r.returncode == 0 else []
        if not objs:
            return []
        t = subprocess.run([vcs, '-C', proj, 'cat-file', '--batch-check=%(objectname) %(objecttype)'],
                           input='\n'.join(objs) + '\n', capture_output=True, text=True, timeout=30)
        return sorted({l.split()[0] for l in t.stdout.splitlines() if l.endswith(' commit')})
    except (OSError, subprocess.TimeoutExpired):
        return []


def lock_collect(state):
    path = os.path.join(state, 'gate-collect.lock')
    os.makedirs(state, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        held = os.pread(fd, 4096, 0).decode('utf-8', 'replace').strip()
        raise Refuse(14, f"another collect of this lane is running (lock {path}: {held or 'no holder written'}); run it again when it has ended")
    lstart = subprocess.run(['ps', '-o', 'lstart=', '-p', str(os.getpid())], capture_output=True, text=True,
                            env=dict(os.environ, LC_ALL='C')).stdout
    os.ftruncate(fd, 0)
    os.pwrite(fd, f"{os.getpid()} {' '.join(lstart.split())} {os.uname().nodename}\n".encode(), 0)
    return fd


def reject_constant(text):
    raise ValueError(f'{text} is not JSON')


def snapshot(path):
    try:
        with open(path, 'rb') as f:
            data = f.read()
    except FileNotFoundError:
        data = b''
    raw = data.split(b'\n')
    tail = raw.pop()  # b'' when the file ends with a newline
    lines = raw + ([tail] if tail else [])
    events = []  # (line index, dict or None)
    for i, l in enumerate(lines):
        try:
            e = json.loads(l.decode('utf-8'), parse_constant=reject_constant)
        except ValueError:
            e = None
        events.append((i, e if isinstance(e, dict) else None))
    return data, events, (not data) or data.endswith(b'\n')


def resolve(events, want, vcs, proj):
    cands = set()
    loose = False
    for _, e in events:
        if e is None:
            continue
        if e.get('kind') == 'gate.start' or is_row(e):
            s = sha_of(e)
            if full(s) and s.startswith(want):
                cands.add(s)
            elif isinstance(s, str) and s and (s.startswith(want) or want.startswith(s)):
                loose = True
    for c in git_commits(vcs, proj, want):
        if full(c):
            cands.add(c)
    if len(cands) > 1:
        raise Refuse(2, f"{want} names more than one commit ({', '.join(sorted(cands))}): give more of the sha")
    if not cands:
        if loose:
            raise Refuse(13, f"the gate rows of {want} on record name no full sha and were not recorded by a gate run "
                             f"with a token: not collectable ({CONTRACT})")
        raise Refuse(4, f"nothing on record for {want}: no gate.start and no gate row")
    return cands.pop()


def select(events, sha, ends_nl):
    starts = [(i, e) for i, e in events if e is not None and e.get('kind') == 'gate.start' and obj(e, 'start').get('sha') == sha]
    if not starts:
        if any(e is not None and is_row(e) and isinstance(sha_of(e), str) and sha_of(e) and
               (sha.startswith(sha_of(e)) or sha_of(e).startswith(sha)) for _, e in events):
            raise Refuse(13, f"{sha} has gate rows but no gate.start: the run was recorded before 2.6.11 or outside "
                             f"`adapter_run.sh gate`, has no token and cannot be collected; run the gate again ({CONTRACT})")
        raise Refuse(4, f"nothing on record for {sha}: no gate.start and no gate row")
    # the record from the sha's first gate.start on must be whole: a line that is no JSON object may be any event
    first = starts[0][0]
    for i, e in events:
        if i >= first and e is None:
            raise Refuse(11, f"line {i + 1} of the events log is not a JSON object (after the first gate.start of {sha}): "
                             f"the record cannot be read whole; repair it before collecting")
    if not ends_nl:
        raise Refuse(11, "the events log does not end with a newline: a write was cut short; repair it before collecting")
    pos, start = starts[-1]
    token = start.get('run')
    if not run_token(token):
        raise Refuse(13, f"the last gate.start of {sha} ({start.get('at')}) carries no valid run token: not collectable ({CONTRACT})")
    return pos, start, token, [e for _, e in starts[:-1]]


def decide(events, sha, pos, token):
    evs = [(i, e) for i, e in events if e is not None]
    mine = [e for _, e in evs if e.get('run') == token]

    # 6
    for _, e in evs:
        if e.get('kind') != 'gate.end':
            continue
        g = obj(e, 'gate').get('sha')
        if e.get('run') == token or g == sha or (isinstance(g, str) and len(g) >= 7 and re.fullmatch(r'[0-9a-f]+', g) and sha.startswith(g)):
            raise Refuse(6, f"{sha} already has gate.end ({e.get('at')}, {obj(e, 'gate').get('pass')} pass / "
                            f"{obj(e, 'gate').get('fail')} fail / {obj(e, 'gate').get('skip')} skip): its result is on record")
    # 7
    if sum(1 for e in mine if e.get('kind') == 'gate.start') > 1:
        raise Refuse(11, f"run {token} has more than one gate.start")
    exits = [e for e in mine if e.get('kind') == 'gate.exit']
    if len(exits) > 1:
        raise Refuse(11, f"run {token} has more than one gate.exit")
    event_exit = None
    if exits:
        event_exit = obj(exits[0], 'exit').get('rc')
        if type(event_exit) is not int or not 3 <= event_exit <= 255:
            raise Refuse(12, f"the gate command of run {token} ({sha}) exited {event_exit!r} ({exits[0].get('at')}): it finished or "
                             f"did not record a usable exit; only a run that did not finish (exit 3 or more, or a launcher "
                             f"that died) is collected")
    # 8
    for i, e in evs:
        if i <= pos or e.get('run') == token:
            continue
        if e.get('kind') in ('gate.start', 'gate.exit', 'gate.end') or is_row(e):
            s = sha_of(e)
            if full(s) and s != sha:
                continue
            raise Refuse(11, f"after the gate.start of run {token} another gate of {sha} (or of an unnamed commit) is on "
                             f"record: {e.get('kind')} ({e.get('at')}, run {e.get('run') or 'none'}); which result is this "
                             f"run's cannot be told; run the gate again")
    # 9
    rows = [e for e in mine if is_row(e)]
    if not rows:
        raise Refuse(13, f"run {token} of {sha} recorded no gate row: its job was not started through the kernel "
                         f"(remote_run.sh) and cannot be collected ({CONTRACT})")
    if any(obj(e, 'remote').get('kind') != 'gate' or not obj(e, 'remote').get('host')
           or 'platforms' in obj(e, 'remote') for e in rows):
        raise Refuse(13, f"run {token} of {sha} has the multi-platform shape (a host-less row, remote.platforms or a "
                         f"gate-<platform> row): multi-platform collect is not in this version; run the gate again")
    if len(rows) > 1:
        raise Refuse(11, f"run {token} of {sha} has {len(rows)} gate rows: which job is its result cannot be told")
    row = rows[0]
    r = obj(row, 'remote')
    if r.get('sha') != sha:
        raise Refuse(11, f"the gate row of run {token} records sha {r.get('sha')}, the run is {sha}")
    # 11
    expect_log = f"{r.get('log')}.rotation-{token}-{r.get('kind')}"
    if r.get('wrapped') is not True or not isinstance(r.get('log'), str) or not isinstance(r.get('runLog'), str) \
            or not RUN_LOG.fullmatch(r['runLog']) or r['runLog'] != expect_log \
            or not isinstance(r['host'], str) or r['host'].startswith('-') or not HOST.fullmatch(r['host']):
        raise Refuse(13, f"the job of run {token} ({r.get('log')} on {r.get('host')}) was not started through the kernel "
                         f"wrapper (remote.wrapped, remote.runLog; ROTATION_GATE_WRAP=1 in rotation.conf): its log does "
                         f"not prove the run ({CONTRACT})")
    pending, ambiguous_end = open_jobs(mine)
    if ambiguous_end is not None:
        raise Refuse(11, f"a remote.end of run {token} ({ambiguous_end.get('at')}, "
                         f"log {ambiguous_end['remote'].get('log')}) matches more than one open job")
    for e in pending:
        q = obj(e, 'remote')
        if not gate_kind(q.get('kind')):
            raise Refuse(11, f"run {token} started {q.get('kind')} ({q.get('log')}) and recorded no remote.end of it")
    # 12
    row_logs = {log_path(r.get('log'))}
    for i, e in evs:
        if e.get('kind') not in ('remote.end', 'remote.abandon'):
            continue
        q = obj(e, 'remote')
        if e.get('run') == token:
            ours = True
        elif not run_token(e.get('run')) and i > pos:
            ours = not other_job(evs, i, q, sha, token, row_logs)
        else:
            ours = False
        if not ours:
            continue
        if e.get('kind') == 'remote.abandon':
            raise Refuse(12, f"run {token} has a remote.abandon ({e.get('at')}): the job was given up")
        rc = q.get('rc')
        if q.get('status') != 'ok' or ('rc' in q and (type(rc) is not int or rc != 0)):
            raise Refuse(12, f"a remote.end of run {token} ({e.get('at')}, log {q.get('log')}) has status "
                             f"{q.get('status')!r} rc {rc!r}: its result is on record and is not replaced")
    return row, any(e is row for e in pending), event_exit


def other_job(evs, i, q, sha, token, row_logs):
    """a token-less remote.end / remote.abandon recorded after the run's gate.start is another job's when it names
    a kind that is not a gate's, another full sha, or the log of an earlier remote.start that is not this run's"""
    k = q.get('kind')
    if isinstance(k, str) and k and not gate_kind(k):
        return True
    if full(q.get('sha')) and q['sha'] != sha:
        return True
    lg = log_path(q.get('log'))
    if lg and lg not in row_logs:
        for j, e in evs:
            if j >= i:
                break
            if e.get('kind') == 'remote.start' and e.get('run') != token and log_path(obj(e, 'remote').get('log')) == lg:
                return True
    return False


def take_live(state, token, start, host_here):
    path = os.path.join(state, 'gate-run', f'{token}.live')
    st = obj(start, 'start')
    who = f"pid {st.get('pid')}, started {st.get('pidStart')}"
    if st.get('host') != host_here:
        raise Refuse(12, f"the launcher of run {token} ran on {st.get('host')} ({who}); "
                         f"its end cannot be proven from here: collect on that machine")
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        raise Refuse(12, f"the liveness lock {path} of run {token} is missing: that its launcher ({who}) finished "
                         f"cannot be proven")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        holders = lock_holders(path)
        os.close(fd)
        raise Refuse(12, f"a process of the launcher tree of run {token} ({who}) is still running (it holds {path}"
                         + (f": pids {holders}" if holders else '') + "): the run was not lost")
    except OSError as e:
        os.close(fd)
        raise Refuse(12, f"the liveness lock {path} of run {token} cannot be read ({e}): that its launcher ({who}) "
                         f"finished cannot be proven")
    return fd


def verify_launch(state, start, prior, token, host_here, event_exit):
    live_fd = take_live(state, token, start, host_here)
    # keep every acquired descriptor open while collecting
    for earlier in prior:
        earlier_token = earlier.get('run')
        if not run_token(earlier_token):
            raise Refuse(11, f"an earlier gate.start of this commit ({earlier.get('at')}) has no valid run token")
        take_live(state, earlier_token, earlier, host_here)
    try:
        launches, exit_rc = receipts(live_fd)
    except (OSError, ValueError) as e:
        raise Refuse(11, f"run {token}: cannot read its launcher receipts ({e})") from e
    if exit_rc is not None and exit_rc < 3:
        raise Refuse(12, f"the gate command of run {token} exited {exit_rc} (launcher receipt): "
                         f"its result cannot be collected")
    if event_exit is not None and event_exit != exit_rc:
        raise Refuse(11, f"run {token}: gate.exit and the launcher receipt disagree")
    if launches == 0:
        raise Refuse(13, f"run {token} has no receipt for a wrapped launch ({CONTRACT})")
    if launches != 1:
        raise Refuse(11, f"run {token} made {launches} wrapped launch attempts; one job log cannot represent them")


def sha256(b):
    return hashlib.sha256(b).hexdigest()


def envelope(kind, ctx, body):
    now = int(time.time())
    e = {'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now)), 'ts': now,
         'id': f"{now}-{os.urandom(4).hex()}", 'kind': kind, 'rotationId': ctx['rid'] or None, 'head': ctx['head'] or None}
    if ctx['lane']:
        e['lane'] = ctx['lane']
    e.update(body)
    e['run'] = ctx['token']
    return json.dumps(e, ensure_ascii=False, separators=(',', ':'))


def append(path, data_snapshot, lines):
    payload = ''.join(l + '\n' for l in lines).encode()
    fd = os.open(path, os.O_RDWR | os.O_APPEND)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        size = len(data_snapshot)
        if os.fstat(fd).st_size != size:
            raise Refuse(11, "the events log changed during the collect: run it again")
        digest = hashlib.sha256()
        while chunk := os.read(fd, 1 << 20):
            digest.update(chunk)
        if digest.hexdigest() != sha256(data_snapshot):
            raise Refuse(11, "the events log changed during the collect: run it again")
        try:
            n = os.write(fd, payload)
        except OSError as e:
            raise Refuse(2, f"appending to {path} failed ({e}); nothing was written past byte {size}") from e
        if n == 0:
            raise Refuse(2, f"appending to {path} wrote no bytes")
        if n < len(payload):
            # if the short write stopped between records, remove that newline so this incomplete append is visible
            if payload[n - 1:n] == b'\n':
                os.ftruncate(fd, size + n - 1)
            raise Refuse(2, f"appending to {path} wrote only {n} of {len(payload)} bytes; the append after byte "
                            f"{size} is incomplete. Restore that length if no further records were appended")
    finally:
        os.close(fd)


def collect(argv):
    events_log, state, proj, vcs, want, host_here, rid, head, lane = argv
    timeout = int(os.environ.get('ROTATION_GATE_COLLECT_TIMEOUT') or 600)
    lock = lock_collect(state)  # noqa: F841  held until exit
    data, events, ends_nl = snapshot(events_log)
    sha = resolve(events, want, vcs, proj)
    pos, start, token, prior = select(events, sha, ends_nl)
    row, pending, event_exit = decide(events, sha, pos, token)
    verify_launch(state, start, prior, token, host_here, event_exit)
    r = obj(row, 'remote')
    copy = fetch(state, sha, token, r, timeout)
    slice_bytes, end_rc, copy_sha = verify(copy, sha, token, r['kind'])
    slice_path = copy[:-len('.log')] + '.slice'
    with open(slice_path, 'xb') as f:
        f.write(slice_bytes)
    line_sha, p, f_, s = parse(sha, slice_bytes, timeout)
    if not sha.startswith(line_sha):
        raise Refuse(10, f"the parse command reports sha {line_sha}, the run is {sha}")
    if p + f_ + s == 0:
        raise Refuse(10, f"the slice of run {token} counts no test (0 pass / 0 fail / 0 skip): an empty run is not a result")
    if end_rc != 0 and f_ == 0:
        raise Refuse(10, f"the job of run {token} exited {end_rc} and no test failed: its verdict is unknown (it died or "
                         f"failed outside the counted tests); run the gate again")
    ctx = {'rid': rid, 'head': head, 'lane': lane, 'token': token}
    out = []
    if pending:
        out.append(envelope('remote.end', ctx, {'remote': {'kind': r['kind'], 'sha': sha, 'log': r['log'], 'host': r['host'],
                                                          'status': 'ok' if f_ == 0 else 'fail', 'rc': end_rc, 'via': 'collect'}}))
    out.append(envelope('gate.end', ctx, {
        'gate': {'sha': sha, 'pass': p, 'fail': f_, 'skip': s, 'log': r['log'], 'host': r['host'], 'via': 'collect'},
        'collect': {'run': token, 'jobs': [{'platform': None, 'remoteStart': row.get('id') or row.get('at'), 'rc': end_rc,
                                           'copy': copy, 'sha256': copy_sha, 'slice': slice_path,
                                           'sliceSha256': sha256(slice_bytes)}]}}))
    append(events_log, data, out)
    print(f"{p} pass / {f_} fail / {s} skip")
    print(f"gate --collect: collected {sha} run={token}", file=sys.stderr)
    return 0 if f_ == 0 else 1


def main(argv):
    if len(argv) != 9:
        print(__doc__.strip().split('\n')[-1], file=sys.stderr)
        return 2
    try:
        return collect(argv)
    except Refuse as r:
        print(f"gate --collect: {r}", file=sys.stderr)
        return r.code


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as e:  # an internal error is never "collected" (0 or 1): nothing appended, exit 2
        print(f"gate --collect: internal error: {type(e).__name__}: {e}", file=sys.stderr)
        sys.exit(2)
