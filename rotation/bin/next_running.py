"""Whether something of a round runs, or is waited for with an end, for `hardev next`."""
import os

import recover_lib
from proc_lib import same_process

WATCHDOG = {"stale": 1800, "wake": 300, "dirty": 600, "stopped": 300}  # watchdog.sh's defaults
UNSEEN = 3600  # seconds a remote job with no launcher on record counts as running
UNMARKED = 14400  # the same when its log can be read and has no end marker
LONGEST = 43200  # seconds a remote job or a registered shell counts as running at most: a hung one is somebody's move


def remote_running(events, stale, now):
    """whether a remote job of the log still runs as far as this machine can tell: its launcher is alive and is the
    process that was registered, and its log, read under STALE, has no end marker; with none on record, for an hour
    after its start, and under STALE for four hours while its log is read and lacks the end marker"""
    for o in recover_lib.open_remotes(events, probe=stale):
        if o.get("abandoned") or o["terminal"] == "seen":
            continue
        pid, at = o.get("launcher"), o.get("startedTs") or 0
        if isinstance(pid, int) and not isinstance(pid, bool) and pid > 1:
            if now - at < LONGEST and same_process(pid, at):
                return True
        elif now - at < (UNMARKED if o["terminal"] == "not-seen" else UNSEEN):
            return True
    return False


def writes(agent, now):
    """whether the agent's transcript was written lately: it works, however long it records no event"""
    path = recover_lib.find_transcript(agent["id"], agent["managerSession"])
    return path is not None and now - os.path.getmtime(path) < WATCHDOG["stale"]


def in_progress(events, rnd, stale, now, left_out=()):
    """why nobody has to move: what of the round runs or is waited for with an end, else None. Under STALE an executor
    registered as running is no sign by itself, its transcript is. The agents with an id in `left_out` are no sign"""
    current = [e for e in events if (e.get("ts") or 0) >= rnd["ts"]]
    if remote_running(current, stale, now):
        return "remote"
    wins, waiting = recover_lib.window_states(now), recover_lib.waiting_state(events, probe=False)
    awaited = waiting.get("window") if waiting and waiting["pending"] else None
    if any(w["open"] and w["until"] is not None and w["until"] > now and (w.get("own") or n == awaited) for n, w in wins.items()):
        return "window"
    quota = recover_lib.quota_state(events, now)
    if quota and quota["pending"] and not quota["due"] and quota["resetsTs"] is not None:
        return "quota"
    if any(now - p["ts"] < LONGEST for p in recover_lib.live_processes(current)):
        return "process"
    agents = [a for a in recover_lib.agents_of(events, rnd["ts"]) if a["status"] == "running" and a["inRound"] and a["role"] != "manager"]
    if any(a["id"] not in left_out and (not stale or writes(a, now)) for a in agents):
        return "agent"
    return None
