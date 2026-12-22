"""Whether an agent's Claude Code process is gone.

A session's agents run inside its process. Claude Code registers each running session in <config>/sessions/<pid>.json
(pid, sessionId, startedAt in ms). One session may be open in several processes. /clear, /branch and /resume change
the session of a process while its agents run on; such an agent leaves files under the later session too
(<project>/<session>/subagents/agent-<id>.*) and writes its transcript there from then on.
"""
import glob
import json
import os

from proc_lib import process_started, session_process
from transcript_lib import config_dirs


def newest_copy(path):
    """the copy of the agent's transcript last written, among the sessions of its project"""
    return max(glob.glob(os.path.join(_project(path), '*', 'subagents', os.path.basename(path))), key=os.path.getmtime)


def process_gone(path, written):
    """True when no running process can still hold the agent of this transcript, last written at `written`: one that
    can started before that and is in a session the agent has files under. False also when the registry cannot tell,
    which is when it lacks the process this runs under or an entry cannot be read"""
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
        if e.get('sessionId') not in sessions:
            continue
        # registered from another pid namespace (a container on the same home): its pid says nothing here
        if e.get('pidDomain') != me.get('pidDomain'):
            return False
        started = _started(e)
        if started is not None and started <= written:
            return False
    return True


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
        if not isinstance(e, dict) or not isinstance(e.get('pid'), int) or not isinstance(e.get('startedAt'), int):
            raise ValueError(p)
        out.append(e)
    return out


def _started(entry):
    """when the registered process started, None when it is gone. An entry outlives a crash and its pid may be handed
    on: that process started after the entry's startedAt. The minute is for a clock set since"""
    started = process_started(entry['pid'])
    return started if started is not None and started <= entry['startedAt'] / 1000 + 60 else None
