#!/usr/bin/env python3
"""Pieces of the watchdog's reading kept out of recover_lib.py: the local processes a round registered, and whether
a lane is idle by the manager's choice."""
import os
import subprocess
import time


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


def idle_lane(agents, events):
    """a lane the manager left idle: no executor running, and a manager.verify after the last executor's agent.end
    with no executor started since (the manager took its report and started none); '<name> at <verify time>', else None"""
    if any(a['role'] == 'rotation' and a['status'] == 'running' and a['inRound'] for a in agents):
        return None
    marks = [(e.get('ts') or 0, e['kind'], (e.get('agent') or {}).get('name')) for e in events
             if e.get('kind') in ('agent.start', 'agent.end') and isinstance(e.get('agent'), dict) and e['agent'].get('role') == 'rotation']
    if not marks or marks[-1][1] != 'agent.end':
        return None
    v = [e for e in events if e.get('kind') == 'manager.verify' and (e.get('ts') or 0) >= marks[-1][0]]
    return f"{marks[-1][2]} at {v[-1].get('at')}" if v else None


def worker_remote(o, now, bound):
    """a remote job a worker started and left to the executor (remote.by=<worker>): no local process of the round
    holds it, so it counts as the round's running job until its remote.end, for at most `bound` seconds"""
    return bool(o.get('by')) and now - (o.get('startedTs') or 0) < bound
