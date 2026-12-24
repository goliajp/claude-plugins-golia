#!/usr/bin/env python3
"""Pieces of the watchdog's reading kept out of recover_lib.py: the local processes a round registered, whether a
lane is idle by the manager's choice, and how long ago an agent or a marspot helper last did something."""
import os
import sys

import kinds_lib
from proc_lib import process_started, same_process, session_process
from helper_lib import MarspotError, listed
from manager_auth import current_manager
from marker_lib import job_target
from review_identity import fields
from session_lib import process_gone
from transcript_lib import find_transcript, open_tool_call


HELPER_IDLE = 600  # seconds after which a stopped helper nobody collected no longer counts as running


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
    return [p for p in reg.values() if same_process(p['pid'], p['ts'])]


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


def idle_max():
    return int(os.environ.get('ROTATION_IDLE_LANE_MAX') or 14400)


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
    return {'name': marks[-1][2], 'at': v[-1].get('at'), 'for': now - vts, 'over': now - vts >= idle_max()}


def stale_told(records, events, now):
    """when `watchdog.sh --all` last reported a lane without an executor as STALE (stale.reported), if no event
    but a record followed in it, for up to ROTATION_IDLE_LANE_MAX; else None: the manager was told, and one lane nobody
    works on must not keep ending the watch over the others. A commit is no sign here: another lane's counts as well"""
    told = next((e for e in reversed(records) if e.get('kind') == 'stale.reported'), None)
    if not told or (events and (events[-1].get('ts') or 0) > (told.get('ts') or 0)) or now - (told.get('ts') or 0) >= idle_max():
        return None
    return told.get('at')


def awaited_process(state, pid, events):
    """waiting.process=<pid>: `state` (recover_lib.waiting_state) not satisfied while the registered shell runs; its end
    satisfies it, together with the other conditions, and the --wake clock runs from its process.end when there is one"""
    own = [e for e in events if isinstance(e.get('process'), dict) and e['process'].get('pid') == pid]
    start = next((e.get('ts') or 0 for e in reversed(own) if e['kind'] == 'process.start'), 0)
    ended = next((e.get('ts') for e in own if e['kind'] == 'process.end' and (e.get('ts') or 0) >= start), None)
    alive = ended is None and bool(same_process(pid, start))
    state.update(process=pid, processAlive=alive)
    if alive:
        state['satisfied'] = False
    else:
        state['refTs'] = max(state['refTs'] or 0, ended or 0)
        if not (state['workers'] or state['remote'] or state['window']):
            state['satisfied'] = True
    return state


LONGEST = 43200  # seconds a job whose local launcher lives is a sign of life at most: a hung one is somebody's move


def waited_job(waiting, events):
    """the last remote.start of the log a declared wait names, {} when none is on record; None when the job is over
    without its marker: its launcher is gone, or its end was recorded after the declaration"""
    root = os.environ['ROTATION_REPO']
    target, job = job_target(root, waiting['remote']), {}
    for e in events:
        if e.get('kind') not in ('remote.start', 'remote.end', 'gate.end'):
            continue
        body = fields(e.get('gate') if e['kind'] == 'gate.end' else e.get('remote'))
        if not body.get('log') or job_target(root, body) != target:
            continue
        if e['kind'] == 'remote.start':
            job = dict(body, ts=e.get('ts') or 0)
        elif (e.get('ts') or 0) >= (waiting['ts'] or 0):
            job = None
    if job and launcher_state(job.get('launcher')) != 'unrecorded' and not same_process(job['launcher'], job['ts']):
        return None
    return job


def running_jobs(remotes, over, waiting, shells, events, now, bound):
    """(what, until when it is a sign of life) for what the round runs or waits for without writing an event: a remote
    job whose launcher is the process registered, also while it queues for a lock, until its marker is seen (`over`);
    the last write to a job's log on this machine; the log a declared wait names, for `bound` seconds, unless its job
    is over (waited_job): nothing here can tell a silent job from one that died; a registered shell for `bound`"""
    marks = [(f"remote {o['log']} runs", min(now, o['startedTs'] + LONGEST)) for o in remotes
             if o['local'] == 'alive' and o['startedTs'] and same_process(o['launcher'], o['startedTs']) and not over(o)]
    logs = [(o, o['startedTs'] or 0) for o in remotes if o['log']]
    w = waiting or {}
    if w.get('remote') and w['remote'].get('log') and w['pending']:
        logs.append((w['remote'], w['ts'] or 0))
        if w['satisfied'] is not True and waited_job(w, events) is not None:
            marks.append((f"remote {w['remote']['log']} waited for", min(now, (w['ts'] or 0) + bound)))
    for job, since in logs:
        host, path = job_target(os.environ['ROTATION_REPO'], job)
        if not host and os.path.isfile(path):
            marks.append((f"log {job['log']} written", min(now, since + LONGEST, int(os.path.getmtime(path)))))
    return marks + [(f"process {p['pid']} runs", min(now, p['ts'] + bound)) for p in shells]


def worker_names(named, events):
    """the workers an executor.waiting names, a helper named by its dispatch id under its agent's name"""
    if not isinstance(named, list):
        return named
    known = {fields(e.get('dispatch')).get('id'): fields(e.get('agent')).get('name') for e in events if e.get('kind') == 'agent.start'}
    return [known.get(n) or n for n in named]


def awaited_helpers(agents, waiting, shells, now):
    """the running helpers registered under `manager` (a designer) that the executor waits for: its last
    executor.waiting names one, or the `hardev agent wait` of one runs. One the manager launched for itself is none"""
    named = (waiting or {}).get('workers') or [] if (waiting or {}).get('pending') else []
    whats = [p['what'] for p in shells]
    out = []
    for a in agents:
        if a['role'] != 'manager' or a['status'] != 'running' or not a['inRound'] or not (a.get('id') or '').startswith('marspot-'):
            continue
        ident = 'h-' + a['name'].rpartition('-h-')[2]
        if a['name'] in named or any(what.split()[-1:] == [ident] for what in whats):
            state = helper_state(a['id'], now, HELPER_IDLE)
            if state['state'] == 'alive':
                out.append(dict(a, transcript=state))
    return out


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


_helpers = {}


def helper_state(aid, now, stale):
    """the same reading for a marspot helper, from marspot's list: alive while it runs, then by how long ago it
    stopped; unknown when marspot does not answer, has closed it or no longer lists it"""
    blank = {'state': 'unknown', 'why': None, 'path': None, 'mtime': None, 'age': None, 'session': None, 'openTool': None,
             'openCommand': None, 'helper': aid}
    if now not in _helpers:
        try:
            _helpers[now] = listed(), None
        except MarspotError as e:
            _helpers[now] = {}, f'marspot: {e}'
    rows, why = _helpers[now]
    row = rows.get(aid.removeprefix('marspot-'))
    if row is None:
        return dict(blank, why=why or 'marspot closed the helper or no longer lists it')
    quiet = row.get('quiet_s')
    age = quiet if row.get('state') == 'stopped' and isinstance(quiet, int) else 0
    return dict(blank, state='dead?' if age >= stale else 'alive', mtime=now - age, age=age)


def transcript_state(agent, session, now, stale):
    """how long ago the agent's transcript was last written: alive / dead? (`stale` seconds or more) /
    unknown (no id on record, or no transcript under any config directory; without a session, found by the id)"""
    aid = agent.get('id')
    if not aid:
        return {'state': 'unknown', 'why': 'no agent id on record', 'path': None, 'mtime': None, 'age': None, 'session': session}
    if aid.startswith('marspot-'):
        return helper_state(aid, now, stale)
    path = find_transcript(aid, session)
    if not path:
        return {'state': 'unknown', 'why': 'no transcript found', 'path': None, 'mtime': None, 'age': None, 'session': session}
    mtime = int(os.path.getmtime(path))
    age = now - mtime
    call = open_tool_call(path) if age >= stale else None
    cmd = (call or {}).get('input', {}).get('command') if isinstance((call or {}).get('input'), dict) else None
    return {'state': 'dead?' if age >= stale else 'alive', 'why': None, 'path': path, 'mtime': mtime, 'age': age,
            'session': session, 'openTool': call['name'] if call else None,
            'openCommand': cmd if isinstance(cmd, str) else None}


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


def restarted_since(state, session):
    """the start of this session's process when the agent ran under this session, last wrote its transcript before it
    and no earlier process can still hold it, else None: a session's agents run in its process, so a restart ends
    them without a SubagentStop. One continued since then has written again"""
    path = state.get('path')
    if not path or not session or os.path.basename(os.path.dirname(os.path.dirname(path))) != session:
        return None
    own = session_process()
    started = process_started(own) if own else None
    return started if started and state['mtime'] < started and process_gone(path, state['mtime']) else None


def restart_reading(state, session, resumes, now, stale):
    """what a restart since the agent's last write (`restarted`) makes of its transcript state, else None. The
    manager.resume every restart asks for relays it for `stale` seconds only: it may precede the first look at the
    worker, and its end may still be missing after it"""
    restarted = restarted_since(state, session)
    if not restarted:
        return None
    return {'state': 'dead?', 'restarted': restarted, 'quiet': f'for {stale // 60} min after it',
            'relayedTs': max((r for r in resumes if r >= restarted and now - r < stale), default=None)}


def print_helpers(scene, now):
    """the helper dispatches with no end on record, and the command that collects each"""
    helpers = scene.get('helpers') or []
    if helpers:
        print(f"helpers launched and not collected: {len(helpers)} (a wait still running for one will collect it)")
    lane = os.environ.get('ROTATION_LANE')
    for d in helpers:
        name = fields(fields(d['agent']).get('helper')).get('name') or 'not registered'
        print(f"  {d['id']} {d.get('type')} step={d.get('step') or '-'}#{d.get('attempt') or '-'} helper={name} "
              f"launched {(now - (d.get('ts') or now)) // 60} min ago: hardev{' --lane ' + lane if lane else ''} agent wait {d['id']}")
