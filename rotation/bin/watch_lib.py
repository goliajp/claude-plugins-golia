#!/usr/bin/env python3
"""Pieces of the watchdog's reading kept out of recover_lib.py: the local processes a round registered, and whether
a lane is idle by the manager's choice."""
import os
import subprocess
import sys
import time

import kinds_lib
from manager_auth import current_manager


def launcher_state(pid):
    """the local process that held the job's ssh (remote.launcher): alive / gone / unrecorded; a pid this machine
    has since given to another process reads as alive, which only ever withholds the orphan mark"""
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
        return 'unrecorded'
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return 'gone'
    except PermissionError:
        return 'alive'
    return 'alive'


def process_started(pid):
    """the epoch second a local process started, or None when it is gone or not ours to see"""
    r = subprocess.run(['ps', '-o', 'lstart=', '-p', str(pid)], capture_output=True, text=True,
                       env={**os.environ, 'LC_ALL': 'C'})
    text = ' '.join(r.stdout.split())
    if r.returncode != 0 or not text:
        return None
    return int(time.mktime(time.strptime(text, '%a %b %d %H:%M:%S %Y')))


def live_processes(events):
    """registered shells (process.start without a later process.end) that are still the process registered: alive,
    and started no later than their registration, so a pid the system has since handed to another process does not
    count. The manager's own watchdog registers itself too and is never the executor's"""
    reg = {}
    for e in events:
        proc = e.get('process') if isinstance(e.get('process'), dict) else {}
        pid = proc.get('pid')
        if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
            continue
        if e.get('kind') == 'process.start' and not (proc.get('what') or '').startswith('watchdog'):
            reg[pid] = {'pid': pid, 'what': proc.get('what') or '', 'ts': e.get('ts') or 0}
        elif e.get('kind') == 'process.end':
            reg.pop(pid, None)
    out = []
    for p in reg.values():
        started = process_started(p['pid'])
        # the shell registers itself after it starts; a second of slack for the clock's rounding
        if started is not None and started <= p['ts'] + 1:
            out.append(p)
    return out


def worked_since(e):
    """an event after the manager's verify that says someone works on the lane: a spawn or a resume by the manager,
    any agent.start, or an event kinds.tsv counts as the executor's activity (the manager's own and its watchdog's aside)"""
    k = e.get('kind') or ''
    if k in ('manager.spawn', 'manager.resume', 'agent.start'):
        return True
    a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
    p = e.get('process') if isinstance(e.get('process'), dict) else {}
    if k.startswith('manager.') or a.get('role') == 'manager' or (p.get('what') or '').startswith('watchdog'):
        return False
    return kinds_lib.is_activity(k)


def idle_lane(agents, events, now):
    """a lane the manager left idle: no executor running; after the last executor's agent.end a manager.verify with
    result pass, and since that verify nobody working on it (worked_since); no agent of the round still registered as
    running, no remote job and no registered shell of that executor's still open. {'name', 'at', 'for' (seconds since the verify), 'over' (past ROTATION_IDLE_LANE_MAX,
    default 4 h)} or None"""
    if any(a['role'] != 'manager' and a['status'] == 'running' and a['inRound'] for a in agents):
        return None
    marks = [(e.get('ts') or 0, e['kind'], (e.get('agent') or {}).get('name')) for e in events
             if e.get('kind') in ('agent.start', 'agent.end') and isinstance(e.get('agent'), dict) and e['agent'].get('role') == 'rotation']
    if not marks or marks[-1][1] != 'agent.end':
        return None
    v = [e for e in events if e.get('kind') == 'manager.verify' and (e.get('ts') or 0) >= marks[-1][0]]
    if not v or ((v[-1].get('manager') if isinstance(v[-1].get('manager'), dict) else {}).get('result')) != 'pass':
        return None
    vts = v[-1].get('ts') or 0
    if any(worked_since(e) for e in events if (e.get('ts') or 0) > vts):
        return None
    began = max((m[0] for m in marks if m[1] == 'agent.start'), default=0)
    since = [e for e in events if (e.get('ts') or 0) >= began]
    logs = []
    for e in since:
        r = (e.get('remote') or e.get('gate') or {}) if isinstance(e.get('remote') or e.get('gate') or {}, dict) else {}
        if e.get('kind') == 'remote.start':
            logs.append(r.get('log'))
        elif e.get('kind') in ('remote.end', 'gate.end') and r.get('log') in logs:
            logs.remove(r.get('log'))
    if logs or live_processes(since):
        return None
    cap = int(os.environ.get('ROTATION_IDLE_LANE_MAX') or 14400)
    return {'name': marks[-1][2], 'at': v[-1].get('at'), 'for': now - vts, 'over': now - vts >= cap}


def worker_remote(o, now, bound):
    """a remote job a worker started and the executor recorded for it (remote.by=<worker>, remote.launcher=<the
    executor's waiting script>): the round's running job while that script is alive, for at most `bound` seconds"""
    return bool(o.get('by')) and o.get('local') == 'alive' and now - (o.get('startedTs') or 0) < bound


def manager_change(events, session):
    mode = os.environ.get("ROTATION_BUNDLE_MODE")
    if mode not in ("observe", "enforce") or not session:
        return None
    current = current_manager(events)
    if current.get("managerSession") not in (None, session):
        message = f"MANAGER-CHANGED session={current['managerSession']} at {current.get('at')}"
        if mode == "enforce":
            return f"{message} · restart the watchdog from the current manager"
        lane = os.environ.get("ROTATION_LANE_LABEL", "main")
        print(f"MANAGER OBSERVE: {message} lane={lane}", file=sys.stderr)
    return None


def pending_round_marker(events, marker):
    if marker:
        from review_append import round_end

        if next_round := round_end(events, marker).get("next"):
            return {"from": marker, "to": next_round}
    return None


def print_scene_header(s):
    print(f"== rotation recover · {os.path.basename(os.path.realpath(s['repo']))} · {s['now']} ==")
    print(f"head: {s['head']}  (branch {s['branch']})")
    r = s['round']
    if marker := s.get('pendingRoundMarker'):
        print(f"round marker: advance {marker['from']} to {marker['to']} before restarting the round")
    c = r['commits']
    print(f"round: {r['rotationId'] or '—'} opened {r['at'] or '—'} prevHead={r['prevHead'] or '—'} · commits "
      + (f"{c['all']} (main {c['main']} · agent {c['agent']})" if c else '— (range unknown)'))
