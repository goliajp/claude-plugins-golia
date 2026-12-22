"""Whether an agent's Claude Code process is gone, or the agent was stopped inside it.

A session's agents run inside its process. Claude Code registers each running session in <config>/sessions/<pid>.json
(pid, sessionId, startedAt in ms). One session may be open in several processes. /clear, /branch and /resume change
the session of a process while its agents run on; such an agent writes its transcript under the later session from
then on (<project>/<session>/subagents/agent-<id>.*). After /resume nothing of it is there before its next write, and
that session may belong to another project.

Only evidence that an agent has stopped counts: what cannot be told is read as still running.
"""
import datetime
import glob
import json
import os
import re

from proc_lib import process_started, session_process
from transcript_lib import config_dirs

SESSION_SINCE = (2, 1, 340)  # the first Claude Code that registers when a process last changed session


def newest_copy(path):
    """the copy of the agent's transcript last written, among the sessions of its project"""
    return max(glob.glob(os.path.join(_project(path), '*', 'subagents', os.path.basename(path))), key=os.path.getmtime)


def process_gone(path, written):
    """True when no running process can still hold the agent of this transcript, last written at `written`: one that
    can started before that, and is in a session the agent has files under or may have changed session since. False also
    when the registry cannot tell, which is when it lacks the process this runs under or an entry cannot be read"""
    try:
        entries = _registered()
    except (OSError, ValueError):
        return False
    own = session_process()
    me = next((e for e in entries if e['pid'] == own and _started(e) is not None), None)
    if me is None:
        return False
    files = glob.glob(os.path.join(_project(path), '*', 'subagents', os.path.splitext(os.path.basename(path))[0] + '.*'))
    sessions = {os.path.basename(os.path.dirname(os.path.dirname(f))) for f in files}
    for e in entries:
        inside = e.get('sessionId') in sessions
        if not inside and not _may_have_changed(e, written):
            continue
        # registered from another pid namespace (a container on the same home): its pid says nothing here
        if e.get('pidDomain') != me.get('pidDomain'):
            if inside or e['startedAt'] / 1000 <= written:
                return False
            continue
        started = _started(e)
        if started is not None and started <= written:
            return False
    return True


def task_stopped(path, written):
    """whether TaskStop stopped the agent of this transcript after its last write, at `written`. Stopping one that
    paused on its own task leaves nothing in its transcript and runs no stop hook; only the result of the call says so,
    in the transcript of the session or of the agent of it that made the call"""
    aid = os.path.splitext(os.path.basename(path))[0].removeprefix('agent-')
    agents = os.path.dirname(path)
    for p in [os.path.dirname(agents) + '.jsonl', *glob.glob(os.path.join(agents, 'agent-*.jsonl'))]:
        if p == path or not os.path.isfile(p) or os.path.getmtime(p) < written:
            continue
        with open(p, encoding='utf-8', errors='replace') as f:
            if any(_stopped_at(line, aid) >= written for line in f if aid in line and 'Successfully stopped' in line):
                return True
    return False


def _stopped_at(line, aid):
    """the epoch time of the transcript entry when it is the result of a TaskStop that stopped agent `aid`, else 0"""
    try:
        e = json.loads(line)
    except ValueError:  # the entry being written
        return 0
    result = e.get('toolUseResult')
    if not isinstance(result, dict) or result.get('task_id') != aid \
            or not str(result.get('message')).startswith('Successfully stopped'):
        return 0
    return datetime.datetime.fromisoformat(e['timestamp'].replace('Z', '+00:00')).timestamp()


def _may_have_changed(entry, written):
    """whether the registered process may have changed session after `written`: its sessionSince (ms) says when it last
    did and is absent when it never did, or when its Claude Code is too old to say"""
    if entry.get('marspotAgent') not in (None, 'claude'):  # another CLI, which marspot registers: it runs no such agent
        return False
    if entry.get('sessionSince') is not None:
        return entry['sessionSince'] / 1000 >= written
    version = re.match(r'(\d+)\.(\d+)\.(\d+)', str(entry.get('version')))
    return version is None or tuple(map(int, version.groups())) < SESSION_SINCE


def _project(path):
    return os.path.dirname(os.path.dirname(os.path.dirname(path)))


def _registered():
    """the entries of every config directory's registry, one per real file; ValueError for one that is not an entry"""
    paths = {os.path.realpath(p) for d in config_dirs() for p in glob.glob(os.path.join(d, 'sessions', '*.json'))}
    out = []
    for p in sorted(paths):
        try:
            with open(p, encoding='utf-8') as f:
                e = json.load(f)
        except FileNotFoundError:  # it ended since the listing
            continue
        if not isinstance(e, dict) or not isinstance(e.get('pid'), int) or not isinstance(e.get('startedAt'), int) \
                or not isinstance(e.get('sessionSince', 0), int):
            raise ValueError(p)
        out.append(e)
    return out


def _started(entry):
    """when the registered process started, None when it is gone. An entry outlives a crash and its pid may be handed
    on: that process started after the entry's startedAt. The minute is for a clock set since"""
    started = process_started(entry['pid'])
    return started if started is not None and started <= entry['startedAt'] / 1000 + 60 else None
