#!/usr/bin/env python3
# CARVE-OUT: pre-existing god file (1424 lines at 2.4.1), shrinks on every touch
"""What the events, git and the remote probe say about an interrupted rotation.

Two entry points, both read-only:
  recover [--json] [--no-probe]   one page of the scene, last line = the suggested action
  watch --stale S --wake S --dirty S --floor TS
                                  one watchdog pass: prints `OK` (exit 0) or one reason line
                                  WAKE (10) / STALE (11) / QUOTA (12) / DIRTY (13) / FOREIGN-COMMIT (14) /
                                  MULTI-EXECUTOR (15) / WINDOW-OVERDUE (16) / DEVIATION (17, a second line holds the ids it counts) /
                                  CLOSE-OVERDUE (18, a second line holds what watchdog.sh records). --wake is the one wait for both WAKEs on a silent executor:
                                  after a satisfied executor.waiting, and after a remote.end of this round with no
                                  executor event since (a manager.resume after it restarts that clock), the
                                  latter only while no executor.waiting is in force and still unmet and no other
                                  remote job of this round is still open. --stopped (default
                                  --wake) is the wait after the executor's reply ended with nothing of the round running
  windows [NAME] [--json]         the open windows (window.open / extend / close of every lane's log): `OPEN name=…
                                  host=… until=… overdue=yes|no` per open window, or `CLOSED`; exit 0 one is open, 1 none

Environment (set by recover.sh / watchdog.sh from lib.sh and the project adapter):
  CLAUDE_CODE_SESSION_ID     the session running this check; RESUME is offered only when it is the session
                             that registered the executor (a subagent transcript lives under the session that
                             spawned it, so SendMessage reaches it from there and its --resume, nowhere else)
  ROTATION_REPO              the main working tree
  ROTATION_EVENTS_LOG        events.jsonl
  ROTATION_WINDOW_LOGS       `:`-separated events logs the window.* events are read from (every lane's: a window is a
                             host's, and a lane waits on one Channel 1 opened); ROTATION_EVENTS_LOG is always read
  ROTATION_ROTATIONS_LOG     rotations.jsonl
  ROTATION_MANAGER_ACTIVE    the manager marker file; FOREIGN-COMMIT is checked only while it exists
  ROTATION_AGENT_ORIGIN_PATTERN  the commit-message pattern of agent-landed commits
  ROTATION_BASE_BRANCH       the branch worktrees are compared against (default: the main tree's branch)
  ROTATION_DISPATCH_MODE     observe | enforce | off (rotation.conf, default observe); DEVIATION is read only in enforce
  ROTATION_REMOTE_PROBE_CMD  shell command whose output is shown verbatim (processes, lock queue)
  ROTATION_REMOTE_GREP_CMD   command called as `<cmd> <log> <marker> [host]` for a job recorded with a host:
                             exit 0 = marker seen in the remote log, 1 = not seen, anything else = unknown.
                             A job recorded without a host (remote.host absent or null) ran on this machine:
                             its log is a local file and is read here; neither command is called for it, so a
                             project with no runner configures neither.
  ROTATION_REMOTE_COLLECT_CMD
                             command called as `<cmd> <kind> <sha> <log> <host> <rotationId>` for a job whose terminal
                             marker is already in its log and whose end was never recorded: it prints, one per line,
                             the commands that take the results and record the end (the project knows where each
                             kind leaves its files). Prints nothing for a kind it does not know, and the page then
                             offers recording the end alone. Unset: the same fallback for every kind.
  ROTATION_GATE_COLLECT_PARSE_CMD  registered (project.sh): a gate job started through the kernel wrapper gets
                             `adapter_run.sh gate --collect <sha>` as its first collect command
  ROTATION_WORKER_STALE      seconds (rotation.conf, default 1200): a non-executor agent of this round still registered
                             as running whose transcript has not been written for that long is `dead?` on the page
                             and a WAKE for the watchdog, until a manager.resume of this round records the manager
                             relaying it to the executor: from then the page marks it relayed and the watchdog stays
                             quiet about it, until its transcript is written again and then stops for that long once
                             more. The transcript is <config>/projects/<project>/<session>/
                             subagents/agent-<id>.jsonl, <session> being the managerSession on the agent's start event,
                             else on the round's executor's (agents are nested under the session that started the
                             executor); with no session or id on record, or no such file, the state is unknown.
  ROTATION_OPEN_WORKER_STALE seconds (rotation.conf, default 7200): while a worker, reviewer or research agent of this
                             round has an agent.start and no agent.end, the executor is taken as busy in a foreground
                             Agent call (which records no event and returns the agent's id only when it ends); the
                             watchdog's STALE waits until the oldest such agent has been open this long, and then
                             names it. The executor's transcript ending on an unanswered Agent call counts the same,
                             from that call (an agent so waited for is registered only when the call returns)
  ROTATION_WAIT_COMMANDS     Python regexp (rotation.conf, default `bench-lock (bench|heavy)|mini_slot\\.sh wait|
                             mini_heavy\\.sh|firefly_slot\\.sh wait`; empty = none): a worker past ROTATION_WORKER_STALE whose
                             transcript ends on an unanswered call whose command matches is `waiting` (the page shows the
                             matched part), no WAKE; from 3 × ROTATION_WORKER_STALE it is `dead?` again
  ROTATION_NOW               epoch seconds taken as the current time instead of the clock (the self-tests pin it, so
                             an age is the same however slowly the test runs); unset in normal use
  ROTATION_CLAUDE_CONFIG_DIRS
                             `:`-separated Claude Code config directories searched for that transcript; default
                             $CLAUDE_CONFIG_DIR, ~/.claude and every ~/.claude-* directory (several accounts may run
                             side by side, and the agent may live under any of them)
"""
import datetime
import glob
import json
import os
import re
import shlex
import subprocess
import sys
import time

sys.dont_write_bytecode = True  # the kernel directory is the installed plugin; leave no __pycache__ in it
from remote_kill import kill_command  # noqa: E402
from transcript_lib import config_dirs, final_text, find_transcript, last_turn, open_tool_call  # noqa: E402,F401
import dispatch_audit  # noqa: E402
import kinds_lib  # noqa: E402
from collect_lib import collect_commands, gate_collect_line, gate_collectable  # noqa: E402
from manager_auth import caller_session  # noqa: E402
from watch_lib import idle_lane, launcher_state, live_processes, manager_change, pending_round_marker, worker_remote  # noqa: E402,F401

REPO = os.environ['ROTATION_REPO']
# git, or alt taking git's arguments (vcs.sh); the list of parallel trees is the one subcommand that differs
VCS_BIN = os.environ.get('ROTATION_VCS_BIN') or 'git'
TREES = 'workspace' if os.environ.get('ROTATION_VCS_KIND') == 'alt' else 'worktree'
EVENTS = os.environ['ROTATION_EVENTS_LOG']
ROTATIONS = os.environ['ROTATION_ROTATIONS_LOG']
PROBE_CMD = os.environ.get('ROTATION_REMOTE_PROBE_CMD', '')
GREP_CMD = os.environ.get('ROTATION_REMOTE_GREP_CMD', '')
WORKER_STALE = int(os.environ.get('ROTATION_WORKER_STALE') or 1200)
CLOSE_LIMIT = int(os.environ.get('ROTATION_CLOSE_LIMIT_SEC') or 3600)


def clock():
    return int(os.environ.get('ROTATION_NOW') or time.time())

# a dead? worker that may only be waiting (its last tool call is still open, or the executor recorded it is waiting
# on it) makes the watchdog WAKE only after this long, and the WAKE asks rather than prescribes a re-dispatch
WORKER_WAIT_STALE = 3 * WORKER_STALE
OPEN_WORKER_STALE = int(os.environ.get('ROTATION_OPEN_WORKER_STALE') or 7200)
# a worker whose open call is one of these (a queue for a shared host) is waiting, not dead?, until WORKER_WAIT_STALE.
# set but empty in the conf = no command counts
_wait = os.environ.get('ROTATION_WAIT_COMMANDS')
WAIT_COMMANDS = re.compile(r'bench-lock (bench|heavy)|mini_slot\.sh wait|mini_heavy\.sh|firefly_slot\.sh wait' if _wait is None else _wait) if _wait != '' else None
KERNEL_DIR = os.path.dirname(os.path.abspath(__file__))
ORIGIN = os.environ.get('ROTATION_AGENT_ORIGIN_PATTERN') or os.environ.get('HARDEV_AGENT_ORIGIN_PATTERN') or '^Agent-Origin:'
# the manager marker: while it exists a rotation is being managed, and every commit on the main tree must come
# from a registered, running executor (FOREIGN-COMMIT checks only then)
MANAGER_ACTIVE = os.environ.get('ROTATION_MANAGER_ACTIVE', '')
CURRENT_SESSION = caller_session()
WINDOW_LOGS = [p for p in (os.environ.get('ROTATION_WINDOW_LOGS') or '').split(':') if p]
EXIT = {'WAKE': 10, 'STALE': 11, 'QUOTA': 12, 'DIRTY': 13, 'FOREIGN-COMMIT': 14, 'MULTI-EXECUTOR': 15, 'WINDOW-OVERDUE': 16, 'DEVIATION': 17,
        'CLOSE-OVERDUE': 18, 'MANAGER-CHANGED': 20}


def read_jsonl(path):
    out = []
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
    except FileNotFoundError:
        pass
    return out


def git(*args, cwd=None):
    r = subprocess.run([VCS_BIN, '-C', cwd or REPO, *args], capture_output=True, text=True)
    return r.stdout.rstrip('\n') if r.returncode == 0 else None


def lines(text):
    return [l for l in (text or '').split('\n') if l]


def iso(ts):
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def is_manager(e):
    a = e.get('agent')
    return isinstance(a, dict) and a.get('role') == 'manager'


def is_manager_event(e):
    """an event the manager session wrote about itself: a manager-role agent segment, or a manager.* kind other
    than manager.resume, which records the executor being continued and so counts as the executor's activity"""
    k = e.get('kind') or ''
    return is_manager(e) or (k.startswith('manager.') and k != 'manager.resume')


# records: the kinds kinds.tsv says are no sign of the executor's activity (what the dispatch hooks record, the
# plan / bundle / rplan / account events the manager writes, the step-14 records) and kinds with no row. Every reader
# here drops them first, so WAKE, STALE and the page read the same as without them; DEVIATION and the dispatch audit
# read the records. manager.* kinds stay with the events (the readers need them) and is_manager_event keeps them
# out of the executor's activity
def is_record(e):
    k = e.get('kind') or ''
    return not k.startswith('manager.') and not kinds_lib.is_activity(k)


def split_records(events):
    """(events without the records, the records)"""
    return [e for e in events if not is_record(e)], [e for e in events if is_record(e)]


def executor_events(events):
    return [e for e in events if e.get('kind') not in ('gate.exit', 'remote.lost') and not is_manager_event(e)]


def dirty_files():
    out = []
    for line in lines(git('status', '--porcelain')):
        path = line[3:].split(' -> ')[-1].strip('"')
        try:
            mtime = int(os.lstat(os.path.join(REPO, path)).st_mtime)
        except OSError:
            mtime = None
        out.append({'status': line[:2], 'path': path, 'mtime': mtime})
    return out


def base_branch():
    return os.environ.get('ROTATION_BASE_BRANCH') or git('rev-parse', '--abbrev-ref', 'HEAD') or 'HEAD'


def tip():
    """the commit the round is judged at: HEAD of this checkout; for a lane (ROTATION_LANE) whose tools run from
    the main tree, the lane's branch (ROTATION_BASE_BRANCH), so the main lane's commits never read as the lane's"""
    if os.environ.get('ROTATION_LANE') and os.environ.get('ROTATION_BASE_BRANCH'):
        return os.environ['ROTATION_BASE_BRANCH']
    return 'HEAD'


def worktrees(base):
    out, cur = [], {}
    for line in (git(TREES, 'list', '--porcelain') or '').split('\n') + ['']:
        if not line:
            if cur:
                out.append(cur)
            cur = {}
            continue
        key, _, val = line.partition(' ')
        if key == 'worktree':
            cur['path'] = val
        elif key == 'HEAD':
            cur['head'] = val[:9]
        elif key == 'branch':
            cur['branch'] = val.replace('refs/heads/', '', 1)
        elif key == 'detached':
            cur['branch'] = None
    main = os.path.realpath(REPO)
    rows = []
    for w in out:
        if os.path.realpath(w['path']) == main:
            continue
        ref = w.get('branch') or w.get('head')
        ahead = lines(git('log', '--format=%h %s', f'{base}..{ref}'))
        ct = git('log', '-1', '--format=%ct', ref)
        status = git('status', '--porcelain', cwd=w['path']) if os.path.isdir(w['path']) else None
        rows.append({'path': w['path'], 'name': os.path.basename(w['path']), 'branch': w.get('branch'), 'head': w.get('head'),
                     'ahead': ahead, 'dirty': len(lines(status)) if status is not None else None,
                     'commitTs': int(ct) if ct else None})
    return rows


def activity(events, trees):
    """the latest sign of life: the last event, the main tree's HEAD commit, or the newest commit on any worktree"""
    ct = git('log', '-1', '--format=%ct', tip())
    marks = [('event ' + str(events[-1].get('kind')), events[-1].get('ts')) if events else ('event', None),
             ('commit on the main tree', int(ct) if ct else None)]
    marks += [('commit in worktree ' + w['name'], w['commitTs']) for w in trees]
    what, ts = max(marks, key=lambda m: m[1] or 0)
    return {'ts': ts, 'at': iso(ts), 'what': what if ts else None}


def current_round(rows):
    last = rows[-1] if rows else None
    if not last:
        return {'rotationId': None, 'ts': 0, 'at': None, 'prevHead': None, 'commits': None}
    prev = last.get('prevHead')
    count = None
    if prev:
        every = git('rev-list', f'{prev}..{tip()}')
        main = git('rev-list', '--first-parent', '--invert-grep', '-E', f'--grep={ORIGIN}', f'{prev}..{tip()}')
        if every is not None and main is not None:
            count = {'all': len(lines(every)), 'main': len(lines(main)), 'agent': len(lines(every)) - len(lines(main))}
    return {'rotationId': last.get('rotationId'), 'ts': last.get('ts') or 0, 'at': last.get('at'), 'prevHead': prev, 'commits': count}


def supersede_reopened(open_by_name, done, e):
    """a registration trigger.sh reopened after a block is the kernel's, not the manager's, so the manager never ends
    it: once the manager starts another executor (manager.spawn of another id, or the new executor's agent.start or
    rotation.start under another name) it ends here, as superseded"""
    k = e.get('kind')
    a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
    if k == 'manager.spawn':
        m = (e.get('manager') or {}).get('agent') if isinstance(e.get('manager'), dict) else None
        new_id, new_name = (m or {}).get('id'), None
    elif k == 'rotation.start':
        new_id, new_name = a.get('id'), e.get('rotationAgent') or a.get('name')
    elif k == 'agent.start' and a.get('role') == 'rotation' and not a.get('reopened'):
        new_id, new_name = a.get('id'), a.get('name')
    else:
        return
    if not new_id and not new_name:
        return
    for name, r in list(open_by_name.items()):
        if r['role'] != 'rotation' or not r.get('reopened') or name == new_name or (new_id and r.get('id') == new_id):
            continue
        done.append(dict(open_by_name.pop(name), status='superseded', lastTs=e.get('ts')))


def reopened_report(r):
    """the transcript's last entry, when it is a finished reply whose first line is ROTATION-OPEN: (mtime, line);
    else None"""
    path = find_transcript(r.get('id'), r.get('managerSession'))
    if not path:
        return None
    text = final_text(path)
    first = text.lstrip().split('\n', 1)[0] if text else ''
    return (int(os.path.getmtime(path)), first) if first.startswith('ROTATION-OPEN') else None


def agents_of(events, round_ts):
    """agent.start paired with the next agent.end of the same name; an unpaired start is running. listed: every
    agent of the current round, plus older ones still open (their end was never recorded). an executor trigger.sh
    reopened after a block (it had recorded its agent.end before the trigger) ends again when another executor
    supersedes it, or when its transcript, written after the reopening, ends on its ROTATION-OPEN report"""
    open_by_name, done = {}, []
    for e in events:
        k = e.get('kind')
        supersede_reopened(open_by_name, done, e)
        if k not in ('agent.start', 'agent.end'):
            continue
        a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
        name = a.get('name')
        if k == 'agent.start':
            if name in open_by_name:
                done.append(dict(open_by_name.pop(name), status='superseded'))
            # managerSession: the session that registered the agent; absent on events older than the field
            open_by_name[name] = {'name': name, 'role': a.get('role'), 'model': a.get('model'), 'id': a.get('id'),
                                  'worktree': a.get('worktree'), 'scratch': a.get('scratch'), 'gateLog': a.get('gateLog'),
                                  'task': a.get('task'), 'rotationId': e.get('rotationId'), 'status': 'running',
                                  'startedTs': e.get('ts'), 'lastTs': e.get('ts'),
                                  'managerSession': e.get('managerSession'), 'sessionRecorded': 'managerSession' in e}
            if a.get('reopened'):
                open_by_name[name]['reopened'] = a['reopened']
        else:
            rec = open_by_name.pop(name, None) or {'name': name, 'role': a.get('role'), 'model': a.get('model'), 'id': a.get('id'),
                                                    'worktree': None, 'scratch': None, 'gateLog': None, 'task': a.get('task'),
                                                    'rotationId': e.get('rotationId'), 'startedTs': None,
                                                    'managerSession': None, 'sessionRecorded': False}
            rec['id'] = rec.get('id') or a.get('id')
            rec['status'] = a.get('status') or 'ok'
            rec['lastTs'] = e.get('ts')
            done.append(rec)
    for name, r in list(open_by_name.items()):
        if r['role'] != 'rotation' or not r.get('reopened'):
            continue
        rep = reopened_report(r)
        if rep and rep[0] > (r.get('startedTs') or 0):
            done.append(dict(open_by_name.pop(name), status='ok', lastTs=rep[0], report=rep[1]))
    rows = [r for r in done if (r.get('lastTs') or 0) >= round_ts and r['status'] != 'superseded'] + list(open_by_name.values())
    for r in rows:
        r['inRound'] = (r.get('startedTs') or r.get('lastTs') or 0) >= round_ts
        r['lastAt'] = iso(r.get('lastTs'))
    rows.sort(key=lambda r: r.get('lastTs') or 0)
    return rows


def remote_target(log, host):
    """(host, path) of a recorded log: `host:path` with no host recorded is a log on that host, unless a local file
    of that name exists (a relative local log may hold a colon)"""
    scp = re.fullmatch(r'([A-Za-z0-9._@-]+):(.+)', log or '') if not host else None
    if scp and not os.path.exists(os.path.join(REPO, log)):
        return scp.group(1), scp.group(2)
    return host or None, log


def marker_seen(log, marker, host):
    """True / False / None (no probe configured, nothing to look for, or the probe itself failed); a job without
    a host is local, and its log is read here (no log file yet = not seen). a relative local log is the project
    root's, not the working directory's: the watchdog runs wherever the manager started it"""
    if not log or not marker:
        return None
    host, log = remote_target(log, host)
    if not host:
        log = os.path.join(REPO, log)
        try:
            with open(log) as f:
                return any(re.search(marker, line) for line in f)
        except OSError:
            return False
    if not GREP_CMD:
        return None
    try:
        r = subprocess.run(['bash', '-c', GREP_CMD + ' "$@"', 'remote-grep', log, marker, host or ''],
                           capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return None
    return True if r.returncode == 0 else False if r.returncode == 1 else None


def open_remotes(events, probe):
    """remote.start rows with no later remote.end (or gate.end) for the same log; a job whose marker is already in
    its log carries the commands that collect it (`collect`). a remote.lost (the adapter did not obtain the job's
    end) leaves the job open. A wrapped single-platform job offers `gate --collect` when its marker is seen or
    unavailable. No `end it` command is offered until
    a remote.abandon gives it up (`abandoned`), when the next close ends its pid"""
    opened = []
    for e in events:
        k = e.get('kind')
        if k == 'remote.lost':
            r = e.get('remote') or {}
            for o in opened:
                if o['log'] == r.get('log'):
                    o['lost'] = {'reason': r.get('reason'), 'at': iso(e.get('ts'))}
                    o.pop('abandoned', None)
        elif k == 'remote.abandon':
            r = e.get('remote') or {}
            for o in opened:
                if o.get('lost') and (o['log'] == r['log'] if r.get('log') else (o['kind'], o['sha']) == (r.get('kind'), r.get('sha'))):
                    o['abandoned'] = {'reason': r.get('reason'), 'at': iso(e.get('ts'))}
        elif k == 'remote.start':
            r = e.get('remote') or {}
            opened.append({'kind': r.get('kind'), 'sha': r.get('sha'), 'log': r.get('log'), 'marker': r.get('marker'),
                           'host': r.get('host'), 'startedTs': e.get('ts'), 'startedAt': iso(e.get('ts')), 'rotationId': e.get('rotationId'),
                           'pid': r.get('pid'), 'pidStart': r.get('pidStart'), 'launcher': r.get('launcher'), 'by': r.get('by'),
                           'run': e.get('run'), 'wrapped': r.get('wrapped')})
        elif k in ('remote.end', 'gate.end'):
            r = e.get('remote') or e.get('gate') or {}
            if r.get('log'):
                opened = [o for o in opened if o['log'] != r['log']]
            else:
                opened = [o for o in opened if (o['kind'], o['sha']) != (r.get('kind'), r.get('sha'))]
    opened = opened[-10:]
    for o in opened:
        seen = marker_seen(o['log'], o['marker'], o['host']) if probe else None
        o['terminal'] = {True: 'seen', False: 'not-seen', None: 'unknown'}[seen]
        o['collect'] = collect_commands(KERNEL_DIR, o) if seen else []
        if o.get('lost') and seen is None and gate_collectable(o):
            o['collect'] = [gate_collect_line(KERNEL_DIR, o['sha'])]
        o['local'] = launcher_state(o['launcher'])
        o['orphan'] = o['local'] == 'gone'
        # a lost job's result is still collectable: no command ends it until it is given up
        spared = o.get('lost') and not o.get('abandoned')
        o['cleanup'], o['cleanupNote'] = cleanup_hint(o) if o['orphan'] and not spared else (None, None)
    return opened


def cleanup_hint(job):
    """(command, None) ending an orphaned job by the pid it registered, or (None, why there is none). Never a
    command-line pattern: on a shared runner a pattern also matches other sessions' jobs and their launchers"""
    cmd, why = kill_command(job['host'], job['pid'], job['pidStart'])
    if cmd:
        return cmd, None
    return None, f"{why}: do not look for it by command-line pattern; confirm by hand whose process it is first"


def remote_end_state(events, round_ts):
    """the round's last remote.end and whether the executor moved after it. any executor event after it answers it;
    a manager.resume after it restarts the clock (the executor was continued then); the manager's own events do not
    count either way. `open` counts the round's other remote jobs still without an end (open_remotes): a job split
    into sub-jobs is waited for as a whole, so one sub-job's end is not yet what the executor waits for.
    None when the round has no remote.end"""
    acts = [e for e in executor_events(events) if (e.get('ts') or 0) >= round_ts]
    i = last_index(acts, 'remote.end')
    if i is None:
        return None
    end = acts[i]
    after = acts[i + 1:]
    moved = [e for e in after if e.get('kind') != 'manager.resume']
    resumes = [e for e in after if e.get('kind') == 'manager.resume']
    ref = resumes[-1].get('ts') if resumes else end.get('ts')
    moved_by = 'event ' + str(moved[-1].get('kind')) if moved else None
    # a commit on the main tree after the end is the executor at work as surely as an event is
    ct = git('log', '-1', '--format=%ct')
    if not moved and ct and int(ct) >= (ref or 0):
        moved_by = 'commit on the main tree'
    r = end.get('remote') or {}
    return {'at': iso(end.get('ts')), 'ts': end.get('ts'), 'kind': r.get('kind'), 'sha': r.get('sha'), 'log': r.get('log'),
            'pending': moved_by is None, 'movedBy': moved_by, 'resumed': bool(resumes), 'refTs': ref,
            'open': sum(1 for o in open_remotes(events, False) if (o['startedTs'] or 0) >= round_ts)}


def parse_resets(value, event_ts):
    """epoch seconds for a quota reset written as an epoch, an ISO time, or HH:MM local (the next one after the event)"""
    if isinstance(value, (int, float)):
        return int(value)
    if not isinstance(value, str) or not value.strip():
        return None
    v = value.strip()
    if v.isdigit():
        return int(v)
    m = re.fullmatch(r'(\d{1,2}):(\d{2})', v)
    if m:
        base = datetime.datetime.fromtimestamp(event_ts or clock())
        t = base.replace(hour=int(m.group(1)), minute=int(m.group(2)), second=0, microsecond=0)
        if t < base:
            t += datetime.timedelta(days=1)
        return int(t.timestamp())
    try:
        t = datetime.datetime.fromisoformat(v.replace('Z', '+00:00'))
    except ValueError:
        return None
    return int(t.timestamp())


def last_index(events, kind):
    for i in range(len(events) - 1, -1, -1):
        if events[i].get('kind') == kind:
            return i
    return None


def transcript_state(agent, session, now):
    """how long ago the agent's transcript was last written: alive / dead? (ROTATION_WORKER_STALE or more) /
    unknown (no id on record, or no transcript under any config directory; without a session, found by the id)"""
    aid = agent.get('id')
    if not aid:
        return {'state': 'unknown', 'why': 'no agent id on record', 'path': None, 'mtime': None, 'age': None, 'session': session}
    path = find_transcript(aid, session)
    if not path:
        return {'state': 'unknown', 'why': 'no transcript found', 'path': None, 'mtime': None, 'age': None, 'session': session}
    mtime = int(os.path.getmtime(path))
    age = now - mtime
    call = open_tool_call(path) if age >= WORKER_STALE else None
    cmd = (call or {}).get('input', {}).get('command') if isinstance((call or {}).get('input'), dict) else None
    return {'state': 'dead?' if age >= WORKER_STALE else 'alive', 'why': None, 'path': path, 'mtime': mtime, 'age': age,
            'session': session, 'openTool': call['name'] if call else None,
            'openCommand': cmd if isinstance(cmd, str) else None}


def executor_turn(ex, events):
    """whether the round's executor is inside a reply, and since when. from its transcript when one is found under
    its id and managerSession: `busy` (its last entry is a tool call nothing has answered: a foreground wait),
    `stopped` (anything else: a reply that ended, or one cut off mid-turn), at the transcript's last write; else
    from the last agent.stop the SubagentStop hook recorded for it since its start (`stopped` at that event); else
    `unknown` (registered without its real agent id, or no transcript under any config directory)"""
    if not ex:
        return None
    path = find_transcript(ex.get('id'), ex.get('managerSession'))
    if path:
        kind, call = last_turn(path)
        return {'how': 'transcript', 'state': 'busy' if call else 'stopped', 'ts': int(os.path.getmtime(path)),
                'openTool': call['name'] if call else None, 'last': kind, 'path': path}
    stops = [e for e in events if e.get('kind') == 'agent.stop' and (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('name') == ex['name']
             and (e.get('ts') or 0) >= (ex.get('startedTs') or 0)]
    if stops:
        return {'how': 'agent.stop', 'state': 'stopped', 'ts': stops[-1].get('ts'), 'openTool': None, 'last': None, 'path': None}
    return {'how': 'unknown', 'state': 'unknown', 'ts': None, 'openTool': None, 'last': None, 'path': None}


def hook_ended_resumed(agents, events, now):
    """agents of this round whose last end is one the SubagentStop hook wrote (it fires at every stop of a
    subagent, also when the agent only ended a reply to wait on its own background job) and whose transcript was
    written after it: the agent is at work again, as {agent, age, mtime, openTool}"""
    ex = executor_of(agents)
    fallback = (ex or {}).get('managerSession')
    last_end = {}
    for e in events:
        if e.get('kind') == 'agent.end':
            last_end[(e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('name')] = e
    out = []
    for a in agents:
        e = last_end.get(a['name'])
        if a['status'] == 'running' or not a['inRound'] or a['role'] in ('rotation', 'manager') or not e:
            continue
        if (e.get('hook') or {}).get('event') != 'SubagentStop':
            continue
        path = find_transcript(a.get('id'), a.get('managerSession') or fallback)
        if not path:
            hook = (e.get('hook') or {}).get('transcript')
            path = hook if hook and os.path.isfile(hook) else None
        if not path:
            continue
        mtime = int(os.path.getmtime(path))
        # the hook runs a moment after the agent's last write; only a write clearly after the end is new work
        if mtime > (e.get('ts') or 0) + 5:
            out.append({'agent': a, 'mtime': mtime, 'age': now - mtime, 'openTool': (last_turn(path)[1] or {}).get('name')})
    return out


def window_states(now):
    """every window named by a window.* event of any lane's log, by name: open / host / until (epoch) / reason, the
    last event on it, and `own` when its last open is in this lane's log (that lane answers for it running over).
    a second open of an open window moves it like an extend; an extend or close of a window not open is ignored"""
    evs, seen = [], set()
    own_path = os.path.realpath(EVENTS)
    for path in [EVENTS] + WINDOW_LOGS:
        rp = os.path.realpath(path)
        if rp in seen:
            continue
        seen.add(rp)
        evs += [dict(e, _own=rp == own_path) for e in read_jsonl(path)
                if (e.get('kind') or '').startswith('window.') and isinstance(e.get('window'), dict)]
    evs.sort(key=lambda e: e.get('ts') or 0)
    states = {}
    for e in evs:
        w, k = e['window'], e['kind']
        name = w.get('name')
        if not name:
            continue
        cur = states.get(name)
        if k == 'window.open':
            if not (cur and cur['open']):
                cur = states[name] = {'name': name, 'open': True, 'host': None, 'reason': None, 'until': None,
                                      'openedTs': e.get('ts'), 'closedTs': None}
            cur['own'] = e['_own']
        elif k in ('window.extend', 'window.close') and cur and cur['open']:
            if k == 'window.close':
                cur.update(open=False, closedTs=e.get('ts'))
        else:
            continue
        for f in ('host', 'reason'):
            if w.get(f):
                cur[f] = w[f]
        if k != 'window.close' and isinstance(w.get('until'), int) and not isinstance(w.get('until'), bool):
            cur['until'] = w['until']
        cur['lastKind'], cur['lastTs'] = k, e.get('ts')
    for s in states.values():
        s['overdue'] = bool(s['open'] and s['until'] is not None and now > s['until'])
        s.update(untilAt=iso(s['until']), openedAt=iso(s['openedTs']), closedAt=iso(s['closedTs']), lastAt=iso(s['lastTs']))
    return states


def window_line(s):
    return (f"OPEN name={s['name']} host={s['host'] or '-'} until={s['untilAt'] or '-'} overdue={'yes' if s['overdue'] else 'no'}"
            if s['open'] else f"CLOSED name={s['name']}")


def worker_states(agents, now, events, round_ts):
    """every agent of this round still registered as running that is not the executor or the manager: the ones
    the executor is waiting on. each gets its transcript state; a dead? one also gets relayedTs, the last
    manager.resume of the round recorded once it was already dead? (transcript mtime + ROTATION_WORKER_STALE or
    later), else None. a write after that resume moves the mtime past it, which clears it"""
    resumes = [e.get('ts') or 0 for e in events if e.get('kind') == 'manager.resume' and (e.get('ts') or 0) >= round_ts]
    ex = executor_of(agents)
    rounds = [a for a in agents if a['role'] == 'rotation' and a['inRound'] and a.get('managerSession')]
    fallback = (ex or {}).get('managerSession') or (rounds[-1]['managerSession'] if rounds else None)
    acts = [e for e in executor_events(events) if (e.get('ts') or 0) >= round_ts]
    wi = last_index(acts, 'executor.waiting')
    waited = acts[wi] if wi is not None else {}
    waited_on = waited.get('workers') or (waited.get('waiting') or {}).get('workers') or []
    # the executor waits for a window that is still open: its workers wait with it, and a silent transcript is that wait
    ws = waiting_state(events, probe=False)
    held_by = ws['window'] if ws and ws['pending'] and ws.get('windowOpen') else None
    out = []
    for a in agents:
        if a['status'] != 'running' or not a['inRound'] or a['role'] in ('rotation', 'manager'):
            continue
        t = transcript_state(a, a.get('managerSession') or fallback, now)
        pause = paused_on(a, events)
        # it ended its reply to wait on a shell or monitor it started (the hook's agent.stop paused=…) and has not
        # written since: that task's notification wakes it, up to 3 × the threshold
        if pause and t['state'] == 'dead?' and t['mtime'] <= (pause['ts'] or 0) + 5:
            t['pausedOn'] = ','.join(pause['tasks'])
            if t['age'] < WORKER_WAIT_STALE:
                t['state'] = 'waiting'
        if t['state'] == 'dead?' and held_by and (not ws.get('workers') or a['name'] in ws['workers']):
            t['state'], t['window'] = 'waiting', held_by
        # its open call queues for a shared host (ROTATION_WAIT_COMMANDS): silence is that queue, up to 3 × the threshold
        hit = WAIT_COMMANDS.search(t['openCommand']) if t['state'] == 'dead?' and WAIT_COMMANDS and t.get('openCommand') else None
        if hit:
            t['waitingOn'] = hit.group(0)
            if t['age'] < WORKER_WAIT_STALE:
                t['state'] = 'waiting'
        if t['state'] == 'dead?':
            t['relayedTs'] = max((r for r in resumes if r >= t['mtime'] + WORKER_STALE), default=None)
            reasons = []
            if t.get('openTool'):
                reasons.append(f"its last {t['openTool']} call" + (f" (waiting on {t['waitingOn']})" if hit else '')
                               + " has no result yet")
            if t.get('pausedOn'):
                reasons.append(f"it paused to wait on its own background task(s) {t['pausedOn']}")
            if a['name'] in waited_on:
                reasons.append(f"the executor recorded at {waited.get('at')} that it is waiting on it")
            t['maybeWaiting'] = '; '.join(reasons) or None
        a['transcript'] = t
        out.append(a)
    return out


def paused_on(agent, events):
    """the agent's last agent.stop since its start when it names background tasks it paused on: {ts, tasks}, else None"""
    last = None
    for e in events:
        a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
        if a.get('name') != agent['name'] or (e.get('ts') or 0) < (agent.get('startedTs') or 0):
            continue
        if e.get('kind') == 'agent.stop':
            last = {'ts': e.get('ts'), 'tasks': a.get('paused')} if a.get('paused') else None
    return last


def waiting_state(events, probe=True):
    """the last executor.waiting, whether the executor has moved since, and whether what it waits for has happened.
    waiting.window=<name>: not satisfied while that window is open (any lane's log); its close (or no open window of
    that name) satisfies it, together with the remote / workers condition when one is given too, and the --wake
    clock then runs from the close"""
    acts = executor_events(events)
    i = last_index(acts, 'executor.waiting')
    if i is None:
        return None
    w = acts[i]
    spec = w.get('waiting') or {}
    remote = w.get('remote') or spec.get('remote')
    workers = w.get('workers') or spec.get('workers')
    # waiting.manager=true: the executor ended its reply to wait for the manager's answer; nothing else will answer it
    manager = bool(spec.get('manager') or w.get('manager') is True)
    # the SubagentStop hook's agent.stop is the executor ending the reply in which it declared the waiting,
    # not an answer to it. a shell the executor starts after the declaration is how it waits; its process.start
    # does not end the waiting and its process.end does. a process.end of a shell started before the declaration
    # belongs to an earlier wait (an older gate finishing), not to this one
    after, own = [], set()
    for e in acts[i + 1:]:
        k = e.get('kind')
        pid = (e.get('process') if isinstance(e.get('process'), dict) else {}).get('pid')
        if k == 'process.start':
            own.add(pid)
        elif k != 'agent.stop' and (k != 'process.end' or pid in own):
            after.append(e)
    window = spec.get('window') or (w.get('window') if isinstance(w.get('window'), str) else None)
    # job ends and window records leave the executor's waiting declaration in force
    ended_job = lambda e: e.get('kind') in ('remote.end', 'gate.end') or (e.get('kind') or '').startswith('window.')
    state = {'at': iso(w.get('ts')), 'ts': w.get('ts'), 'remote': remote, 'workers': workers, 'window': window,
             'manager': manager, 'refTs': w.get('ts')}
    if workers:
        ended = lambda e: e.get('kind') == 'agent.end' and (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('name') in workers
        state['pending'] = all(ended(e) or ended_job(e) for e in after)
        latest = {}
        for e in acts:
            if e.get('kind') in ('agent.start', 'agent.end') and (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('name') in workers:
                latest[e['agent']['name']] = e['kind']
        state['satisfied'] = all(latest.get(n) == 'agent.end' for n in workers)
        if after:
            state['refTs'] = after[-1].get('ts')
    elif remote:
        state['pending'] = all(ended_job(e) for e in after)
        seen = marker_seen(remote.get('log'), remote.get('marker'), remote.get('host')) if (probe and state['pending']) else None
        state['satisfied'] = seen
    else:
        state['pending'] = all(ended_job(e) for e in after) if (window or manager) else not after
        state['satisfied'] = True if manager else None
    if window:
        ws = window_states(clock()).get(window)
        state['windowOpen'] = bool(ws and ws['open'])
        if state['windowOpen']:
            state['satisfied'] = False
        else:
            closed = ws['closedTs'] if ws else None
            if closed and closed > (state['refTs'] or 0):
                state['refTs'] = closed
            if not (workers or remote):
                state['satisfied'] = True
    return state


def quota_state(events, now):
    """the last quota.hit; pending until the executor records anything or the manager records manager.resume
    (the manager's own segments and other manager.* events do not count as the executor having moved)"""
    acts = executor_events(events)
    i = last_index(acts, 'quota.hit')
    if i is None:
        return None
    q = acts[i]
    body = q.get('quota') if isinstance(q.get('quota'), dict) else q
    resets = parse_resets(body.get('resets'), q.get('ts'))
    return {'at': iso(q.get('ts')), 'agent': body.get('agent') if isinstance(body.get('agent'), str) else None,
            'resets': body.get('resets'), 'resetsTs': resets, 'resetsAt': iso(resets),
            'pending': i == len(acts) - 1, 'due': resets is not None and resets <= now}


def running_executors(agents):
    return [a for a in agents if a['role'] == 'rotation' and a['status'] == 'running' and a['inRound']]


def executor_of(agents):
    live = running_executors(agents)
    return live[-1] if live else None


# an executor that records its end this soon after a blocked trigger ended its turn on the block (it reported the
# round as still open), with its scene intact: it is continued, not replaced
OPEN_AFTER_BLOCKED = 600


def open_after_blocked(events, agents, round_ts):
    """the round's executor whose agent.end came within OPEN_AFTER_BLOCKED seconds after the round's last
    trigger.result, when that result was a block; None while an executor is still running, or when the last
    trigger of the round passed"""
    if running_executors(agents):
        return None
    i = last_index(events, 'trigger.result')
    if i is None:
        return None
    t = events[i]
    tts = t.get('ts') or 0
    if tts < round_ts or (t.get('trig') or {}).get('result') != 'FAIL':
        return None
    ended = [a for a in agents if a['role'] == 'rotation' and a['inRound'] and a['status'] not in ('running', 'superseded')
             and a.get('id') and tts <= (a.get('lastTs') or 0) <= tts + OPEN_AFTER_BLOCKED]
    return dict(ended[-1], blockedAt=iso(tts)) if ended else None


def session_state(ex):
    """whether this session can reach the executor by SendMessage. match: it was registered from this session;
    unknown: registered before the session was recorded (an older event), taken as reachable; no-session: the
    registration or this check has no session id; mismatch: another session registered it, only a respawn can go on"""
    cur = CURRENT_SESSION
    if ex is None:
        return {'registered': None, 'current': cur, 'recorded': None, 'verdict': None}
    if not ex.get('sessionRecorded'):
        return {'registered': None, 'current': cur, 'recorded': False, 'verdict': 'unknown'}
    reg = ex.get('managerSession')
    verdict = 'no-session' if (reg is None or cur is None) else 'match' if reg == cur else 'mismatch'
    return {'registered': reg, 'current': cur, 'recorded': True, 'verdict': verdict}


def foreign_commits(rnd, agents, events):
    """commits on the main tree that no running executor accounts for, while a rotation is being managed:
    HEAD moved past the round's prevHead and no rotation executor is registered as running, or the HEAD
    commit is later than the last rotation-executor event and that executor is not running. None when the
    manager marker is absent (a plain session commits to the main tree itself)"""
    if not MANAGER_ACTIVE or not os.path.isfile(MANAGER_ACTIVE):
        return None
    prev = rnd.get('prevHead')
    head = git('rev-parse', tip())
    if not prev or not head or head.startswith(prev):
        return {'count': 0, 'reason': None}
    ct = git('log', '-1', '--format=%ct', tip())
    head_ts = int(ct) if ct else 0
    ex = executor_of(agents)
    execs = [e for e in events if e.get('kind') in ('agent.start', 'agent.end')
             and (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('role') == 'rotation' and (e.get('ts') or 0) >= rnd.get('ts', 0)]
    last_exec_ts = execs[-1].get('ts') if execs else None
    ahead = lines(git('rev-list', '--first-parent', f'{prev}..{tip()}'))
    if ex is None:
        if last_exec_ts is None:
            return {'count': len(ahead), 'reason': 'no rotation executor was ever registered for this round'}
        if head_ts > last_exec_ts:
            return {'count': len(ahead), 'reason': f'HEAD committed at {iso(head_ts)}, after the last executor event {iso(last_exec_ts)}, and no executor is running'}
    return {'count': 0, 'reason': None}


def run_probe():
    if not PROBE_CMD:
        return None
    try:
        r = subprocess.run(['bash', '-c', PROBE_CMD], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=45)
        return {'cmd': PROBE_CMD, 'rc': r.returncode, 'output': r.stdout}
    except subprocess.TimeoutExpired as e:
        return {'cmd': PROBE_CMD, 'rc': None, 'output': (e.stdout or '') + '\n(probe timed out after 45 s)'}


def summary(e):
    rest = {k: v for k, v in e.items() if k not in ('at', 'ts', 'kind', 'rotationId', 'head')}
    text = json.dumps(rest, ensure_ascii=False, separators=(',', ':'))
    return text if len(text) <= 150 else text[:147] + '...'


def decide(scene):
    """RESUME when an executor of this round is still registered as running with an id, from the session that
    registered it (or from before sessions were recorded); an executor registered without an id, or from another
    session, cannot be reached and is a leftover; otherwise the main tree has to be clean before anything new
    starts; otherwise a new executor takes over whatever is left; otherwise nothing to do"""
    ex = scene['executor']
    verdict = scene['session']['verdict']
    if ex and ex.get('id') and verdict in ('match', 'unknown'):
        return f"RESUME {ex['id']}"
    ob = scene.get('openAfterBlocked')
    if ob and session_state(ob)['verdict'] in ('match', 'unknown'):
        return f"RESUME {ob['id']}"
    if scene['dirty']:
        return 'CLEAN main tree first'
    left = []
    if ex:
        left.append(f"executor:{ex['name']}(no-id)" if not ex.get('id') else f"executor:{ex['name']}({ex['id']},{verdict})")
    fc = scene.get('foreign') or {}
    if fc.get('count'):
        left.append(f"foreign-commits:{fc['count']}")
    for w in scene['worktrees']:
        if w['ahead'] or w['dirty']:
            left.append(f"worktree:{w['name']}(+{len(w['ahead'])}" + (f",dirty={w['dirty']}" if w['dirty'] else '') + ')')
    for r in scene['remotes']:
        left.append(f"remote:{r['kind']}@{r['sha']}({r['terminal']}" + (',orphan?' if r.get('orphan') else '') + (',abandoned' if r.get('abandoned') else ',lost' if r.get('lost') else '') + ')')
    for a in scene['agents']:
        if a is ex:
            continue
        if a['status'] == 'running' and a['inRound'] and a['role'] != 'manager':
            left.append(f"{a['role']}:{a['name']}" + (f"({a['id']})" if a.get('id') else ''))
        elif a['role'] == 'rotation' and a['inRound'] and a['status'] not in ('ok', 'running'):
            left.append(f"executor:{a['name']}({a['status']})")
    return 'RESPAWN executor leftover=' + ';'.join(left) if left else 'IDLE'


def build_scene(probe):
    now = clock()
    logged = read_jsonl(EVENTS)
    events, records = split_records(logged)
    rnd = current_round(read_jsonl(ROTATIONS))
    base = base_branch()
    head = git('log', '-1', '--format=%h %s', tip())
    agents = agents_of(events, rnd['ts'])
    trees = worktrees(base)
    # an agent's last sign of life includes the newest commit in the worktree it was registered with
    by_path = {os.path.realpath(w['path']): w for w in trees}
    for a in agents:
        w = by_path.get(os.path.realpath(a['worktree'])) if a.get('worktree') else None
        if w and a['status'] == 'running' and (w['commitTs'] or 0) > (a.get('lastTs') or 0):
            a['lastTs'] = w['commitTs']
            a['lastAt'] = iso(w['commitTs'])
    scene = {
        'now': iso(now), 'repo': REPO, 'head': head, 'branch': git('rev-parse', '--abbrev-ref', 'HEAD'), 'base': base,
        'round': rnd, 'dirty': dirty_files(), 'worktrees': trees,
        'activity': activity(events, trees),
        'events': {'count': len(events), 'last': events[-5:]},
        'agents': agents, 'executor': executor_of(agents), 'executors': running_executors(agents),
        'session': session_state(executor_of(agents)),
        'foreign': foreign_commits(rnd, agents, events),
        # a remote.abandon is a record (the manager's), and it is what moves a lost job on
        'remotes': open_remotes(logged, probe),
        'remoteEnd': remote_end_state(events, rnd['ts']),
        'waiting': waiting_state(events, probe), 'quota': quota_state(events, now),
        'windows': sorted(window_states(now).values(), key=lambda x: x['name']),
        'workers': worker_states(agents, now, events, rnd['ts']), 'workerStale': WORKER_STALE,
        'probe': run_probe() if probe else None,
    }
    scene['openAfterBlocked'] = open_after_blocked(events, agents, rnd['ts'])
    # allowed dispatches of the round that no check answers and whose caller has ended: missing evidence (only when any)
    unv = dispatch_audit.unmatched(records + events, rnd['ts'])
    if unv:
        scene['unverifiedDispatches'] = [{k: d.get(k) for k in ('id', 'toolUseId', 'subagentType', 'step', 'attempt', 'ts')}
                                         | {'caller': (d.get('caller') or {}).get('agentId') or 'manager'} for d in unv]
    if marker := pending_round_marker(events, os.environ.get('ROTATION_RECOVER_MARKER')):
        scene['pendingRoundMarker'] = marker
    scene['action'] = decide(scene)
    return scene


def ago(ts, now):
    return '—' if ts is None else f'{(now - ts) // 60} min ago'


def print_scene(s):
    now = clock()
    p = print
    p(f"== rotation recover · {os.path.basename(os.path.realpath(s['repo']))} · {s['now']} ==")
    p(f"head: {s['head']}  (branch {s['branch']})")
    r = s['round']
    if marker := s.get('pendingRoundMarker'):
        p(f"round marker: advance {marker['from']} to {marker['to']} before restarting the round")
    c = r['commits']
    p(f"round: {r['rotationId'] or '—'} opened {r['at'] or '—'} prevHead={r['prevHead'] or '—'} · commits "
      + (f"{c['all']} (main {c['main']} · agent {c['agent']})" if c else '— (range unknown)'))
    p(f"dirty files in the main tree: {len(s['dirty'])}")
    for d in s['dirty'][:40]:
        p(f"  {d['status']} {d['path']}  mtime={iso(d['mtime']) or '—'}")
    if len(s['dirty']) > 40:
        p(f"  ... {len(s['dirty']) - 40} more")
    p(f"worktrees: {len(s['worktrees'])}  ({s['base']}..<branch>)")
    for w in s['worktrees']:
        p(f"  {w['path']}  [{w['branch'] or 'detached'}] {w['head']} ahead={len(w['ahead'])} dirty={'—' if w['dirty'] is None else w['dirty']}")
        for line in w['ahead'][:10]:
            p(f"    {line}")
        if len(w['ahead']) > 10:
            p(f"    ... {len(w['ahead']) - 10} more")
    p(f"events: last {len(s['events']['last'])} of {s['events']['count']}")
    for e in s['events']['last']:
        p(f"  {e.get('at')} {e.get('kind')} {summary(e)}")
    act = s['activity']
    p(f"last activity: {act['at'] or '—'} ({ago(act['ts'], now)}) · {act['what'] or '—'}")
    p(f"agents: {len(s['agents'])}")
    for a in s['agents']:
        extra = ''.join(f" {k}={a[k]}" for k in ('worktree', 'scratch', 'gateLog') if a.get(k))
        t = a.get('transcript')
        if t:
            extra += (f" transcript={t['state']} ({t['age'] // 60} min since written)" if t['age'] is not None
                      else f" transcript=unknown ({t['why']})")
        p(f"  {a['name']} role={a['role']} status={a['status']}{'' if a['inRound'] else ' (earlier round)'} id={a.get('id') or '—'}"
          f" last={a['lastAt']} ({ago(a.get('lastTs'), now)}){extra}")
    for a in s['workers']:
        t = a['transcript']
        if t['state'] == 'waiting' and t.get('window'):
            p(f"  waiting {a['name']}: its transcript has not been written for {t['age'] // 60} min, and the executor waits "
              f"for window {t['window']}, still open: not dead?")
            continue
        if t['state'] == 'waiting' and not t.get('waitingOn'):
            p(f"  waiting {a['name']}: its transcript has not been written for {t['age'] // 60} min; it paused to wait on its "
              f"own background task(s) {t.get('pausedOn')}: not dead? until {WORKER_WAIT_STALE // 60} min")
            continue
        if t['state'] == 'waiting':
            cmd = t['openCommand'] if len(t['openCommand']) <= 160 else t['openCommand'][:157] + '...'
            p(f"  waiting {a['name']}: its transcript has not been written for {t['age'] // 60} min, and its open "
              f"{t['openTool']} call waits on {t['waitingOn']} (ROTATION_WAIT_COMMANDS): not dead? until "
              f"{WORKER_WAIT_STALE // 60} min · {cmd}")
            continue
        if t['state'] != 'dead?':
            continue
        if t.get('maybeWaiting'):
            p(f"  dead? {a['name']}: its transcript {t['path']} has not been written for {t['age'] // 60} min "
              f"(ROTATION_WORKER_STALE={s['workerStale']} s), but {t['maybeWaiting']}: it may be waiting on a remote job. "
              f"Do not re-dispatch it on the transcript alone; ask the executor what it is waiting on"
              + f": {a.get('task') or '—'}" + (f" · worktree {a['worktree']}" if a.get('worktree') else ''))
            continue
        p(f"  dead? {a['name']}: its transcript {t['path']} has not been written for {t['age'] // 60} min "
          f"(ROTATION_WORKER_STALE={s['workerStale']} s) while it is still registered as running. Tell the executor: "
          + (f"record its end (ROTATION_AGENT_STATUS=abandoned agent_log.sh end {a['name']} {a['role']} {a.get('model') or '-'}) "
             f"and dispatch a fresh isolated worker that first cherry-picks the commits of branch {os.path.basename(a['worktree'])} "
             f"(do not SendMessage a worktree agent: the sender's working directory becomes that worktree)"
             if a.get('worktree') else
             f"continue it (SendMessage to {a['id']}, from session {t['session']}), or record its end "
             f"(ROTATION_AGENT_STATUS=abandoned agent_log.sh end {a['name']} {a['role']} {a.get('model') or '-'}) and dispatch "
             f"its task again")
          + f": {a.get('task') or '—'}" + (f" · worktree {a['worktree']}" if a.get('worktree') else '')
          + (f" · relayed {iso(t['relayedTs'])} (manager.resume; no WAKE until it is written again and stops again)"
             if t['relayedTs'] else ''))
    ex_names = ', '.join(f"{a['name']}({a.get('id') or 'no-id'})" for a in s['executors'])
    p(f"running rotation executors: {len(s['executors'])}" + (f" — {ex_names}" if ex_names else '')
      + (' · MORE THAN ONE: the protocol runs one executor at a time, end the stale one first' if len(s['executors']) > 1 else ''))
    ss = s['session']
    if ss['verdict']:
        reg = ss['registered'] or 'null'
        if not ss['recorded']:
            reg = 'not recorded (registered before the field existed; taken as this session)'
        p(f"executor session: registered={reg} current={ss['current'] or 'null'} → {ss['verdict']}")
    fc = s.get('foreign')
    if fc is None:
        p('foreign commits: not checked (no manager marker)')
    elif fc.get('count'):
        p(f"foreign commits: {fc['count']} on the main tree with no running executor — {fc['reason']}")
    else:
        p('foreign commits: 0')
    p(f"remote jobs with no recorded end: {len(s['remotes'])}")
    for o in s['remotes']:
        p(f"  kind={o['kind']} sha={o['sha']} log={o['log']} host={o['host'] or '—'} started={o['startedAt']} terminal={o['terminal']}"
          + (f" · a worker's job ({o['by']}), the executor waits for it" if o['by'] else '')
          + (f" · end unknown{', collectable' if gate_collectable(o) else ''} "
             f"(remote.lost {o['lost']['reason']} {o['lost']['at']})" if o.get('lost') and not o.get('abandoned') else '')
          + (f" · lost, given up (remote.abandon {o['abandoned']['at']}: {o['abandoned']['reason']}): the next close ends its registered pid"
             if o.get('abandoned') else ''))
        if o.get('pid') is not None or o['local'] != 'unrecorded':
            p(f"    registered pid={o['pid'] if o.get('pid') is not None else '—'} · local launcher {o['launcher'] or '—'} {o['local']}"
              + (' · orphan?' if o['orphan'] else ''))
        for cmd in o.get('collect') or []:
            p(f"    collect: {cmd}")
        if o['cleanup']:
            p(f"    end it (its registered pid and descendants only): {o['cleanup']}")
        elif o['cleanupNote']:
            p(f"    end it: {o['cleanupNote']}")
    re_ = s.get('remoteEnd')
    if re_:
        p(f"last remote.end: {re_['at']} kind={re_['kind']} sha={re_['sha']} · executor moved since={'no' if re_['pending'] else 'yes (' + re_['movedBy'] + ')'}"
          + (f" · clock restarted by manager.resume {iso(re_['refTs'])}" if re_['resumed'] else '')
          + (f" · {re_['open']} other job{'s' if re_['open'] > 1 else ''} of this round still running" if re_.get('open') else ''))
    else:
        p('last remote.end: none this round')
    w = s['waiting']
    if w:
        what = f"workers {','.join(w['workers'])}" if w.get('workers') else f"remote {json.dumps(w.get('remote'), ensure_ascii=False)}" if w.get('remote') else ''
        if w.get('window'):
            what = (what + ' and ' if what else '') + f"window {w['window']} ({'open' if w.get('windowOpen') else 'closed'})"
        sat = {True: 'yes', False: 'no', None: 'unknown'}[w['satisfied']]
        p(f"executor.waiting: {w['at']} for {what} · still waiting={'yes' if w['pending'] else 'no'} · satisfied={sat}")
    else:
        p('executor.waiting: none')
    opened = [x for x in s['windows'] if x['open']]
    p(f"open windows: {len(opened)}")
    for x in opened:
        p(f"  {window_line(x)} reason={x['reason'] or '-'} opened={x['openedAt']} last={x['lastKind']}@{x['lastAt']}")
    q = s['quota']
    if q:
        p(f"quota.hit: {q['at']} agent={q['agent'] or '—'} resets={q['resetsAt'] or q['resets']} · due={'yes' if q['due'] else 'no'}"
          f" · events since={'no' if q['pending'] else 'yes'}")
    else:
        p('quota.hit: none')
    pr = s['probe']
    if pr:
        p(f"remote probe (rc={pr['rc']}): {pr['cmd']}")
        for line in pr['output'].rstrip('\n').split('\n'):
            p(f"  {line}")
    else:
        p('remote probe: not run' if PROBE_CMD else 'remote probe: ROTATION_REMOTE_PROBE_CMD not set')
    unv = s.get('unverifiedDispatches') or []
    if unv:
        p(f"dispatches allowed, not verified, caller ended: {len(unv)} (no stop matched them; trigger.sh records them as "
          f"agent.unverified at the close)")
        for d in unv[-10:]:
            p(f"  {iso(d['ts'])} {d['subagentType']} step={d['step'] or '-'}#{d['attempt'] or '-'} id={d['id']} caller={d['caller']}")
    ob = s.get('openAfterBlocked')
    if ob:
        p(f"resumable: executor ended right after a blocked trigger; re-register with agent_log.sh start · {ob['name']}({ob['id']}) "
          f"trigger.result FAIL {ob['blockedAt']}, agent.end {ob['lastAt']} · session {session_state(ob)['verdict']}")
    p(s['action'])


def held_remote(w, events, rnd, now):
    """the remote log the last executor.waiting names, when its marker cannot be checked here (a job on a host, its
    log written `host:path` or with remote.host, and no ROTATION_REMOTE_GREP_CMD, or the command failed) and no
    remote.end / gate.end of that log followed: whether the job still runs is unknown, so the stop is not taken as
    one. Only a waiting of this round the executor has not moved on from, for up to 3 × ROTATION_WORKER_STALE"""
    remote = (w or {}).get('remote') if isinstance((w or {}).get('remote'), dict) else None
    if not remote or not remote.get('log') or not w.get('pending') or w.get('satisfied') is not None:
        return None
    if (w.get('ts') or 0) < rnd['ts'] or now - (w.get('ts') or 0) >= WORKER_WAIT_STALE:
        return None
    target = remote_target(remote['log'], remote.get('host'))
    for e in events:
        job = e.get('remote') or e.get('gate') if e.get('kind') in ('remote.end', 'gate.end') else None
        if isinstance(job, dict) and job.get('log') and (e.get('ts') or 0) >= (w.get('ts') or 0) \
                and remote_target(job['log'], job.get('host')) == target:
            return None
    return f"remote marker {remote.get('marker')} in {remote['log']} (cannot be checked here)"


def stop_state(ex, agents, workers, events, rnd, w, wins, now, stopped, records=()):
    """the executor's reply ended (or cannot be seen and it recorded nothing) and nothing of this round that could
    still answer it is running: no registered agent writing its transcript within `stopped` seconds or sitting in an
    unanswered tool call, none the hook ended that writes again, no remote job of the round whose local launcher is
    alive or unrecorded (a worker's job, remote.by: alive, for less than 3 × ROTATION_WORKER_STALE), no window it
    waits for still open, and, while the last executor.waiting is not seen to hold,
    no shell it registered with process.start still running as that process, no remote marker the last executor.waiting
    names still unseen (held_remote), no registered worker whose transcript cannot be found for less than
    3 × ROTATION_WORKER_STALE since its start (running and stopped cannot be told apart), and, when only the hook's
    agent.stop shows the reply's end, no allowed dispatch of this round that a check will answer and has not yet,
    by a caller still running, for less than that (an agent waited for in a foreground call is registered only
    when the call returns). returns None, or the WAKE facts once `stopped` seconds passed since the later of the end
    of its reply and the round's last executor event"""
    turn = executor_turn(ex, events)
    # an executor whose reply cannot be seen keeps the older rules alone: a silence of its own proves nothing
    if not turn or turn['state'] == 'unknown':
        return None
    if turn['state'] == 'busy':
        # a foreground call: polling a job, or a session that died inside the call; the latter only shows by length
        if now - turn['ts'] < WORKER_WAIT_STALE:
            return None
    running = []
    for a in workers:
        t = a['transcript']
        if t['state'] == 'unknown' and now - (a.get('startedTs') or 0) < WORKER_WAIT_STALE:
            running.append(f"{a['name']}(transcript unseen: {t['why']})")
        elif t['state'] == 'waiting' or (t['age'] is not None and t['age'] < stopped):
            running.append(f"{a['name']}(transcript {t['age']} s)" if t['age'] is not None else a['name'])
        elif t['path'] and t['age'] < WORKER_WAIT_STALE:
            call = last_turn(t['path'])[1]
            if call:
                running.append(f"{a['name']}(open {call['name']} call)")
    for r in hook_ended_resumed(agents, events, now):
        if r['age'] < stopped or (r['openTool'] and r['age'] < WORKER_WAIT_STALE):
            running.append(f"{r['agent']['name']}(written {r['age']} s ago after its hook end)")
    for o in open_remotes([e for e in events if (e.get('ts') or 0) >= rnd['ts']], probe=False):
        if (o['local'] != 'gone' and not o['by']) or worker_remote(o, now, WORKER_WAIT_STALE):
            running.append(f"remote {o['kind']}(" + (f"worker {o['by']}, launcher alive)" if o['by'] else f"launcher {o['local']})"))
    if w and w['pending'] and w.get('windowOpen'):
        running.append(f"window {w['window']}")
    held = held_remote(w, events, rnd, now)
    if held:
        running.append(held)
    # an executor whose transcript is found and ends its reply has no foreground call open; without that
    # transcript (seen only by the hook's agent.stop) its dispatch with no check yet may be one, unless no check
    # will ever come (a type the kernel does not know), its caller has ended, or an agent was registered after it
    # (registration follows the call's return)
    if turn['how'] == 'agent.stop':
        starts = [e.get('ts') or 0 for e in events if e.get('kind') == 'agent.start'
                  and (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('role') not in ('rotation', 'manager')]
        for d in dispatch_audit.open_dispatches(list(records), rnd['ts']):
            if d.get('role') in ('rotation', 'manager') or now - (d.get('ts') or 0) >= WORKER_WAIT_STALE \
                    or not dispatch_audit.checkable(d) or dispatch_audit.caller_ended(d, events) \
                    or any(t >= (d.get('ts') or 0) for t in starts):
                continue
            running.append(f"dispatch {d.get('subagentType')} {d.get('toolUseId') or d.get('id')} (no check yet)")
    # a registered shell still running while the waiting it serves is not seen to hold: the executor's bounded
    # local poll (a CI wait), whose end will notify it
    if w and w.get('satisfied') is not True:
        for p in live_processes([e for e in events if (e.get('ts') or 0) >= rnd['ts']]):
            running.append(f"process {p['pid']}({p['what']})")
    if running:
        return None
    acts = [e for e in executor_events(events) if (e.get('ts') or 0) >= rnd['ts']]
    last_ev = acts[-1].get('ts') if acts else rnd['ts']
    ref = max(turn['ts'] or 0, last_ev or 0)
    if now - ref < stopped:
        return None
    unknown = [f"{a['name']}({a['transcript']['why']})" for a in workers if a['transcript']['state'] == 'unknown']
    return {'turn': turn, 'ref': ref, 'lastEvent': acts[-1] if acts else None, 'unknownWorkers': unknown}


def unreported_deviations(records, round_ts):
    reported = set()
    for e in records:
        if e.get('kind') == 'deviation.reported' and isinstance(e.get('reported'), dict):
            reported.update(x for x in (e['reported'].get('dispatches') or []) if isinstance(x, str))
    return [e for e in records if e.get('kind') == 'agent.deviation' and (e.get('ts') or 0) >= (round_ts or 0)
            and ((e.get('check') or {}).get('dispatch') if isinstance(e.get('check'), dict) else None) not in reported]


def gate_past(plan, events):
    """a gate started or ended after this close.plan on a commit past the head it was planned at: the round landed
    another batch (its trigger refused the close), so that close is no longer pending"""
    head = plan.get('head')
    after = events[events.index(plan) + 1:]
    for e in after:
        if e.get('kind') == 'gate.end':
            sha = (e.get('gate') or {}).get('sha') if isinstance(e.get('gate'), dict) else None
        elif e.get('kind') == 'remote.start' and isinstance(e.get('remote'), dict) and e['remote'].get('kind') == 'gate':
            sha = e['remote'].get('sha')
        else:
            continue
        if sha and head and not (sha.startswith(head) or head.startswith(sha)) \
                and git('merge-base', '--is-ancestor', head, sha) is not None:
            return True
    return False


def close_overdue(events, records, rnd, now):
    """the round's close has run past ROTATION_CLOSE_LIMIT_SEC since its latest close.plan, and as long again since
    each close.overdue watchdog.sh recorded for it after that plan; None when not (or the limit is 0), and while a
    gate past the planned head followed that plan (gate_past) until the next close.plan"""
    rid = rnd.get('rotationId')
    if CLOSE_LIMIT <= 0 or not rid:
        return None
    rid_of = lambda e, key: (e.get(key) or {}).get('rid') if isinstance(e.get(key), dict) else None  # noqa: E731
    plans = [e for e in events if e.get('kind') == 'close.plan' and (rid_of(e, 'plan') or e.get('rotationId')) == rid]
    if not plans or gate_past(plans[-1], events):
        return None
    plan_ts = plans[-1].get('ts') or 0
    reports = [e for e in records if e.get('kind') == 'close.overdue' and rid_of(e, 'close') == rid and (e.get('ts') or 0) >= plan_ts]
    if now - max([plan_ts] + [e.get('ts') or 0 for e in reports]) < CLOSE_LIMIT:
        return None
    results = [e.get('result') for e in events if e.get('kind') == 'close.result' and rid_of(e, 'result') == rid]
    return {'rid': rid, 'planAt': plans[-1].get('at'), 'openSec': now - plan_ts,
            'report': len(reports) + 1, 'result': results[-1] if results else None}


def watch(stale, wake, dirty_age, floor, stopped=None):
    stopped = wake if stopped is None else stopped
    now = clock()
    events, records = split_records(read_jsonl(EVENTS))
    if changed := manager_change(events, CURRENT_SESSION):
        return 'MANAGER-CHANGED', changed
    rnd = current_round(read_jsonl(ROTATIONS))
    agents = agents_of(events, rnd['ts'])
    ex = executor_of(agents)
    who = (ex.get('id') or f"name:{ex['name']}") if ex else '—'

    multi = running_executors(agents)
    if len(multi) > 1:
        names = ','.join(f"{a['name']}({a.get('id') or 'no-id'})" for a in multi)
        return 'MULTI-EXECUTOR', f"MULTI-EXECUTOR n={len(multi)} executors={names} · one rotation executor at a time, end the stale one"

    # an agent of this round ran on another model or effort than its dispatch expected (the SubagentStop hook's
    # agent.deviation), recorded since the round started and not reported yet (watchdog.sh records deviation.reported
    # once it printed the line): the manager passes the line on to the operator as is.
    # Only in enforce mode: observe records the deviation and nothing more
    if os.environ.get('ROTATION_DISPATCH_MODE') == 'enforce':
        devs = unreported_deviations(records, rnd['ts'])
        if devs:
            c = devs[-1].get('check') if isinstance(devs[-1].get('check'), dict) else {}
            exp, act = c.get('expected') or {}, c.get('actual') or {}
            return 'DEVIATION', (f"DEVIATION n={len(devs)} last={c.get('agentId')} type={c.get('subagentType')} diff={','.join(c.get('diff') or []) or '-'} "
                                 f"expected={exp.get('model') or '-'}/{exp.get('effort') or '-'} actual={act.get('model') or '-'}/{act.get('effort') or '-'} "
                                 f"at {devs[-1].get('at')} · report this line to the operator as is · agent={who}"
                                 # second line: the dispatches this line counts, for watchdog.sh's deviation.reported
                                 + '\n' + json.dumps({'dispatches': [(e.get('check') or {}).get('dispatch') for e in devs]}, separators=(',', ':')))

    q = quota_state(events, now)
    if q and q['pending'] and q['due']:
        return 'QUOTA', f"QUOTA resets={q['resetsAt']} passed, no event since {q['at']} · agent={q['agent'] or who}"

    # a window this lane opened whose end passed --wake seconds ago with no extend or close: whoever holds it has
    # stopped saying how long, and every lane waiting on it waits blind
    wins = window_states(now)
    late = [x for x in wins.values() if x['open'] and x.get('own') and x['until'] is not None and now - x['until'] >= wake]
    if late:
        x = min(late, key=lambda x: x['until'])
        return 'WINDOW-OVERDUE', (f"WINDOW-OVERDUE name={x['name']} host={x['host'] or '-'} until={x['untilAt']} passed {now - x['until']} s ago, "
                                  f"no extend or close since {x['lastKind']} {x['lastAt']} · close it or extend it (window.sh) · agent={who}")

    # the close is the round's last stretch and has a limit: past it the manager hears it once per limit, and the
    # operator gets the line (a close waiting on a red cell can otherwise run for days on WAKEs alone)
    c = close_overdue(events, records, rnd, now)
    if c:
        r = c['result'] or {}
        last = f"red={r.get('red')} amber={r.get('amber')}" if c['result'] else 'none'
        return 'CLOSE-OVERDUE', (f"CLOSE-OVERDUE rid={c['rid']} close.plan at {c['planAt']}, open {c['openSec'] // 60} min "
                                 f"(limit {CLOSE_LIMIT // 60} min), report {c['report']}, last close.result {last} · "
                                 f"report this line to the operator as is, with what the close waits on · agent={who}"
                                 + '\n' + json.dumps({'rid': c['rid'], 'openSec': c['openSec'], 'limitSec': CLOSE_LIMIT,
                                                      'report': c['report']}, separators=(',', ':')))

    # a worker / reviewer / research agent of this round still registered as running whose transcript was written
    # within --wake seconds: the executor is waiting on it in a foreground call, which records no event and leaves
    # the executor's own transcript untouched, so its silence is no stop
    workers = worker_states(agents, now, events, rnd['ts'])
    live = [a for a in workers if a['transcript']['age'] is not None and a['transcript']['age'] < wake]

    w = waiting_state(events)
    if w and w['pending'] and w['satisfied'] and not live and now - (w['refTs'] or 0) >= wake:
        what = ' '.join(x for x in (f"workers={','.join(w['workers'])}" if w.get('workers') else '',
                                    f"remote={w['remote'].get('log')}" if w.get('remote') else '',
                                    f"window={w['window']}" if w.get('window') else '') if x)
        if w.get('manager') and not what:
            return 'WAKE', (f"WAKE the executor is waiting for the manager's answer since {w['at']}, silent {now - w['refTs']} s "
                            f"· answer it (SendMessage) · agent={who}")
        return 'WAKE', f"WAKE {what} is done, executor silent {now - w['refTs']} s since {iso(w['refTs'])} · agent={who}"

    # the same without an executor.waiting on record: a remote job of this round ended and nothing followed.
    # an executor.waiting still in force whose condition has not been seen to hold (False, or None when it cannot
    # be checked) says what the executor waits for, and a remote.end of some other job is not it. another remote
    # job of this round still open (the other sub-jobs of a split gate or sweep) is still being waited for; if it is
    # lost, the open remote / orphan readings deal with it, not this one
    held = bool(w and w['pending'] and w.get('satisfied') is not True)
    re_ = remote_end_state(events, rnd['ts'])
    if re_ and re_['pending'] and not re_['open'] and not held and not live and now - (re_['refTs'] or 0) >= wake:
        since = f"manager.resume {iso(re_['refTs'])}" if re_['resumed'] else f"remote.end {re_['at']}"
        return 'WAKE', (f"WAKE remote.end kind={re_['kind']} sha={re_['sha']} log={re_['log']} is on record and no executor event followed "
                        f"for {now - re_['refTs']} s since {since} · agent={who}")

    # a worker the executor is waiting on whose transcript stopped: the executor would wait for it forever
    # once relayed (a manager.resume after it went dead?) it stays quiet until its transcript moves and stops again
    dead = [a for a in workers if a['transcript']['state'] == 'dead?' and not a['transcript']['relayedTs']]
    waiting = [a for a in dead if a['transcript'].get('maybeWaiting')]
    dead = [a for a in dead if not a['transcript'].get('maybeWaiting')]
    long_waiting = [a for a in waiting if a['transcript']['age'] >= WORKER_WAIT_STALE]
    if long_waiting and not dead:
        names = ','.join(f"{a['name']}({a.get('id')},{a['transcript']['age']}s)" for a in long_waiting)
        return 'WAKE', (f"WAKE silent worker(s) {names}: transcript not written for ≥ {WORKER_WAIT_STALE} s, but "
                        + '; '.join(a['transcript']['maybeWaiting'] for a in long_waiting)
                        + f" · it may still be waiting on a remote job: ask the executor before re-dispatching · agent={who}")
    if dead:
        names = ','.join(f"{a['name']}({a.get('id')},{a['transcript']['age']}s)" for a in dead)
        return 'WAKE', (f"WAKE dead? worker(s) {names}: transcript not written for ≥ {WORKER_STALE} s while still registered "
                        f"as running · continue or end and re-dispatch (recover.sh) · agent={who}")

    # the executor's reply ended and nothing of the round that could answer it is running: only the manager can
    # move it now. needs no executor.waiting, and no event after its reply counts as it having moved
    st = stop_state(ex, agents, workers, events, rnd, w, wins, now, stopped, records) if ex else None
    if st:
        t = st['turn']
        last = st['lastEvent']
        how = {'transcript': f"its transcript ends on {'an unanswered ' + t['openTool'] + ' call' if t['openTool'] else 'a finished reply' if t['last'] == 'assistant' else 'an unanswered message'} written {iso(t['ts'])}",
               'agent.stop': f"agent.stop {iso(t['ts'])}"}[t['how']]
        return 'WAKE', (f"WAKE executor stopped: {how}; no agent, remote job or window of this round is running; "
                        f"last executor event {last.get('kind') + ' ' + iso(last.get('ts')) if last else 'none'}; silent {now - st['ref']} s"
                        + (f" · registered as running for ≥ {WORKER_WAIT_STALE} s with no transcript to tell running from stopped: "
                           f"{','.join(st['unknownWorkers'])}" if st['unknownWorkers'] else '')
                        + f" · ask it or continue it (recover.sh) · agent={who}")

    fc = foreign_commits(rnd, agents, events)
    if fc and fc.get('count'):
        head = git('log', '-1', '--format=%h %s', tip()) or '?'
        return 'FOREIGN-COMMIT', f"FOREIGN-COMMIT n={fc['count']} head={head} · {fc['reason']} · agent={who}"

    acts = executor_events(events)
    if acts:
        last_act = acts[-1].get('ts') or 0
        late = [d for d in dirty_files()
                if d['mtime'] is not None and d['mtime'] - last_act >= dirty_age and now - d['mtime'] >= dirty_age]
        if late:
            names = ','.join(d['path'] for d in late[:5]) + (f",+{len(late) - 5}" if len(late) > 5 else '')
            return 'DIRTY', f"DIRTY n={len(late)} files={names} · last executor event {iso(last_act)} · agent={who}"

    act = activity(events, worktrees(base_branch()))
    # a running worker's transcript write is a sign of life as much as an event or a commit
    marks = [(act['what'], act['ts'] or 0)] + [(f"transcript of {a['name']}", a['transcript']['mtime'])
                                               for a in workers if a['transcript']['mtime'] is not None]
    # the executor waiting on an open window is waiting as declared, up to the window's end; past it WINDOW-OVERDUE is
    # its holder's to answer
    ws = wins.get(w['window']) if w and w['pending'] and w.get('windowOpen') else None
    if ws:
        marks.append((f"window {ws['name']} open until {ws['untilAt']}", min(now, ws['until'] if ws['until'] is not None else now)))
    what, last = max(marks, key=lambda m: m[1])
    ref = max(last, floor)
    idle = None if ex else idle_lane(agents, events, now)
    if idle and not idle['over']:
        return None, f"OK {iso(now)} idle: no executor; the manager verified {idle['name']} at {idle['at']} · agent=—"
    if ref and now - ref >= stale:
        # an agent of this round started and not ended: the executor is waiting on it in a foreground call, silent by
        # design; quiet up to OPEN_WORKER_STALE after the oldest one's start, then that one is the line
        opened = sorted((a for a in workers if a.get('startedTs')), key=lambda a: a['startedTs'])
        # an agent is registered only once its foreground call returns: the executor's transcript ending on an
        # unanswered Agent call is that wait, from the call's write
        turn = executor_turn(ex, events) if ex else None
        if turn and turn['state'] == 'busy' and turn['openTool'] in ('Agent', 'Task'):
            opened = sorted(opened + [{'name': f"{ex['name']}'s {turn['openTool']} call", 'role': 'call', 'startedTs': turn['ts']}],
                            key=lambda a: a['startedTs'])
        if opened:
            a = opened[0]
            if now - a['startedTs'] < OPEN_WORKER_STALE:
                return None, (f"OK {iso(now)} last_activity={iso(last) if last else None} "
                              f"open_workers={','.join(x['name'] for x in opened)} (oldest {a['name']} open {now - a['startedTs']} s)")
            return 'STALE', (f"STALE {a['role']} {a['name']} open for {now - a['startedTs']} s (over {OPEN_WORKER_STALE} s) since "
                             f"{iso(a['startedTs'])} with no agent.end; no event and no commit for {now - ref} s "
                             f"(last: {what if last >= floor else 'watchdog start'} at {iso(ref)}) · agent={who}")
        what = what if last >= floor else 'watchdog start'
        return 'STALE', (f"STALE no event and no commit for {now - ref} s (last: {what} at {iso(ref)})"
                         + (f" · idle since the manager verified {idle['name']} at {idle['at']}, {idle['for']} s ago (over "
                            f"ROTATION_IDLE_LANE_MAX)" if idle else '') + f" · agent={who}")
    turn = executor_turn(ex, events) if ex else None
    return None, (f"OK {iso(now)} last_activity={iso(last) if last else None}" + (f" live_workers={','.join(a['name'] for a in live)}" if live else '')
                  + (f" executor_reply=unseen(id {ex.get('id')})" if turn and turn['state'] == 'unknown' else ''))


def main(argv):
    if argv[:1] == ['recover']:
        scene = build_scene(probe='--no-probe' not in argv)
        if '--json' in argv:
            print(json.dumps(scene, ensure_ascii=False, indent=1))
        else:
            print_scene(scene)
        return 0
    if argv[:1] == ['watch']:
        opt = dict(zip(argv[1::2], argv[2::2]))
        reason, line = watch(int(opt['--stale']), int(opt['--wake']), int(opt['--dirty']), int(opt.get('--floor', 0)),
                             int(opt['--stopped']) if '--stopped' in opt else None)
        print(line)
        return EXIT[reason] if reason else 0
    if argv[:1] == ['windows']:
        rest = [a for a in argv[1:] if a != '--json']
        if len(rest) > 1:
            print('usage: recover_lib.py windows [NAME] [--json]', file=sys.stderr)
            return 2
        st = window_states(clock())
        if rest:
            s = st.get(rest[0]) or {'name': rest[0], 'open': False}
            rows, is_open = [s], s['open']
        else:
            rows = sorted((s for s in st.values() if s['open']), key=lambda s: s['name'])
            is_open = bool(rows)
        if '--json' in argv:
            print(json.dumps(rows[0] if rest else rows, ensure_ascii=False))
        else:
            print('\n'.join(window_line(s) for s in rows) if rows else 'CLOSED')
        return 0 if is_open else 1
    print('usage: recover_lib.py recover [--json] [--no-probe] | watch --stale S --wake S --dirty S [--floor TS] [--stopped S] | windows [NAME] [--json]', file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
