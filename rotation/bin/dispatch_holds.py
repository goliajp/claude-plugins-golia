#!/usr/bin/env python3
"""Holds on a new dispatch of the round beyond its type, model and effort, read from the round's events.

  committers  a committing worker (kernel type worker, worker-mech or worker-sonnet) while ROTATION_MAX_COMMITTERS (default 3; 0 =
              no cap) committing workers of the round are still running. A dispatch runs from its allowed
              agent.dispatch until an agent.end names it, or a check event answers it and the agent of that check
              has an agent.end after its registration (a worker paused on its own task runs on) or is not registered
              and was not paused on a task of its own then (unregistered_runs),
              or its worker was recorded as abandoned (an end with the agent's id or name only: no stop hook ran for a
              worker its session took down). An abandoned end frees the slot only on evidence that the worker has
              stopped (silent_since); a worker that cannot be told to have stopped keeps it, until whoever knows that
              it has records the end of its dispatch (RELEASE).
  redesign    two effective review failures with a finding of code return a step to design. Only a pass that releases a hold starts a
              new failure batch. The second redesign needs a manager ruling.

The dispatch hook records the holds in agent.dispatch (`held`) in every mode and refuses the call in enforce mode.
"""
import os

from review_accounting import Reviews
from rework_lib import calculate
from session_lib import newest_copy, process_gone, task_stopped
from transcript_lib import final_text, find_transcript, interrupted, own_running_tasks, tool_use_id

SONNET_WORKER = "worker-sonnet"
COMMITTING = ("worker", "worker-mech", SONNET_WORKER)
CHECK_KINDS = ("agent.verified", "agent.deviation", "agent.unverified")
RELEASE = "event.sh agent.end dispatch.id=<the id in brackets> agent.name=<its name> agent.status=fail"


def max_committers():
    v = os.environ.get("ROTATION_MAX_COMMITTERS") or "3"
    return int(v) if v.isdigit() else 3


def abandoned_agents(events, rid):
    """agent id → (start time, end time, whether its last stop was a pause, the transcript its check names) of the
    round's agents whose abandoned end names no dispatch, unless registered again since. A check after that end is the
    stop hook seeing the agent finish a reply later, maybe in a session of another project: it is the end then"""
    ids, starts, paused, gone, seen = {}, {}, {}, {}, {}  # ids: agent name → the id it was last started with
    for e in events:
        if e.get("rotationId") != rid:
            continue
        k, a = e.get("kind"), e.get("agent") if isinstance(e.get("agent"), dict) else {}
        aid = a.get("id") or ids.get(a.get("name"))
        if k == "agent.start":
            ids[a.get("name")] = a.get("id")
            starts[a.get("id")] = e.get("ts") or 0
            for known in (gone, paused, seen):
                known.pop(a.get("id"), None)
        elif k == "agent.stop":
            paused[aid] = bool(a.get("paused"))
        elif k == "agent.end" and aid and a.get("status") == "abandoned" and not e.get("dispatch"):
            gone[aid] = (starts.get(aid, e.get("ts") or 0), e.get("ts") or 0)
        elif k in CHECK_KINDS and isinstance(e.get("check"), dict) and e["check"].get("agentId") in gone:
            aid, path = e["check"]["agentId"], e["check"].get("transcript")
            if path and os.path.isfile(path):
                gone[aid] = (gone[aid][0], max(gone[aid][1], e.get("ts") or 0))
                paused[aid], seen[aid] = bool(own_running_tasks(path, e.get("backgroundTasks"))), path
    return {aid: (*times, paused.get(aid, False), seen.get(aid)) for aid, times in gone.items()}


def silent_since(path, ended, paused, seen):
    """whether the agent of this transcript wrote nothing after its abandoned end and has stopped: its reply is
    finished, it was stopped by hand, or its process is gone. An agent inside a long call or a long reply writes
    nothing either, so silence alone, however long, says nothing; nor does the finished reply of one that paused on
    its own task, which wakes it unless TaskStop stopped the agent meanwhile. seen: a transcript of it in what may be
    another project"""
    path = max((newest_copy(p) for p in (path, seen) if p), key=os.path.getmtime)
    written = os.path.getmtime(path)
    if written > ended + 5:
        return False
    replied = not paused and bool((final_text(path) or "").strip())
    return replied or interrupted(path) or (paused and task_stopped(path, written)) or process_gone(path, written)


def given_up(dispatch, at, gone):
    """whether the agent that answered the dispatch, made at `at`, is one of `gone` and has stopped. Only the agent's
    .meta.json ties its id to the call; without it the dispatch counts as running"""
    session = (dispatch.get("caller") or {}).get("session")
    for aid, (started, *end) in gone.items() if session else ():
        # registration follows the call; the hook runs before every dispatch, so only possible matches are looked up
        path = find_transcript(aid, session, anywhere=False) if started >= at else None
        if path and tool_use_id(path) == dispatch["id"]:
            return silent_since(path, *end)
    return False


def woken(dispatch, aid, gone):
    """whether a checked agent whose only end is an abandoned one still runs: a paused agent is checked at the pause
    and goes on when its task wakes it. Without a transcript that end stands"""
    session = (dispatch.get("caller") or {}).get("session") or ""
    path = find_transcript(aid, session, anywhere=False) if session and not session.startswith("codex:") else None
    return bool(path) and not silent_since(path, *gone[aid][1:])


def unregistered_runs(check):
    """whether the never registered agent of this check event still runs: the check is made at its first stop, which
    may be a pause on its own task. No later stop of it is on record, so its transcript says the rest: it has stopped
    when it wrote a finished reply after the check, was stopped by hand or with TaskStop, or its process is gone"""
    path = check["check"].get("transcript")
    if not path or not os.path.isfile(path) or not own_running_tasks(path, check.get("backgroundTasks")):
        return False
    path = newest_copy(path)
    written = os.path.getmtime(path)
    replied = written > (check.get("ts") or 0) + 5 and bool((final_text(path) or "").strip())
    return not (replied or interrupted(path) or task_stopped(path, written) or process_gone(path, written))


def running_committers(events, rid):
    ended = set()      # dispatch ids an agent.end names
    checked = {}       # dispatch id → its first check event
    started = {}       # agent id → (index, name) of its last agent.start
    ends = []          # (index, agent id, agent name, abandoned) of every agent.end
    for i, e in enumerate(events):
        k, a = e.get("kind"), e.get("agent") if isinstance(e.get("agent"), dict) else {}
        if k == "agent.end":
            ends.append((i, a.get("id"), a.get("name"), a.get("status") == "abandoned"))
            if isinstance(e.get("dispatch"), dict) and e["dispatch"].get("id"):
                ended.add(e["dispatch"]["id"])
        elif k == "agent.start" and a.get("id"):
            started[a["id"]] = (i, a.get("name"))
        elif k in CHECK_KINDS and isinstance(e.get("check"), dict) and e["check"].get("dispatch"):
            checked.setdefault(e["check"]["dispatch"], e)

    gone = abandoned_agents(events, rid)

    def done(d, called):
        did = d["id"]
        if did in ended:
            return True
        if did not in checked:
            return given_up(d, called, gone)
        aid = checked[did]["check"].get("agentId")
        if aid not in started:
            return not unregistered_runs(checked[did])
        at, name = started[aid]
        since = [abandoned for i, eid, ename, abandoned in ends if i > at and (eid == aid or ename == name)]
        return bool(since) and not (all(since) and aid in gone and woken(d, aid, gone))

    return [{"id": d["id"], "description": d.get("description"), "step": d.get("step")}
            for d, at in ((e.get("dispatch"), e.get("ts") or 0) for e in events
                          if e.get("kind") == "agent.dispatch" and rid and e.get("rotationId") == rid)
            if isinstance(d, dict) and d.get("decision") == "allow" and d.get("type") in COMMITTING and d.get("id")
            and not done(d, at)]


def holds(events, rid, ty, step=None):
    """the holds on a new dispatch of kernel type `ty` in round `rid`, each {"hold": <name>, "why": <text>, …}"""
    out = []
    cap = max_committers()
    if ty in COMMITTING and cap > 0:
        run = running_committers(events, rid)
        if len(run) >= cap:
            names = ", ".join(f"{(r['description'] or '(no description)')[:60]} [{r['id']}]" for r in run)
            out.append({"hold": "committers", "running": run,
                        "why": f"{len(run)} committing workers of this round are running (ROTATION_MAX_COMMITTERS={cap}): "
                               f"{names}; dispatch this one when one of them has ended. One you know has stopped, but that still "
                               f"counts here, frees its slot once its dispatch is ended: `{RELEASE}`"})
    if ty in COMMITTING and step:
        state = calculate(Reviews(events, rid), step)
        fails = state.failures
        if state.status == "manager-hold":
            out.append({"hold": "manager-hold", "step": step, "reviews": fails,
                        "why": f"step {step} reached redesign {state.count}; the manager must rule"})
        elif state.status == "closed":
            out.append({"hold": "closed", "step": step, "why": f"step {step} was closed by a manager ruling"})
        elif state.status == "design-required":
            out.append({"hold": "redesign", "step": step, "why": f"step {step} requires design review after a manager ruling"})
        elif state.status == "redesign":
            out.append({"hold": "redesign", "step": step, "reviews": fails,
                        "why": f"step {step} failed review {len(fails)} times in this round and is back to design: no worker "
                               f"for it until its revised design passes review (`event.sh design.review design.step={step} "
                               "design.try=int:<try> design.verdict=pass design.reviewer=<agent-id> "
                               "design.dispatch=<reviewer-plan dispatch-id>`)"})
    return out
