#!/usr/bin/env python3
"""Holds on a new dispatch of the round beyond its type, model and effort, read from the round's events.

  committers  a committing worker (kernel type worker, worker-mech or worker-sonnet) while ROTATION_MAX_COMMITTERS (default 3; 0 =
              no cap) committing workers of the round are still running. A dispatch runs from its allowed
              agent.dispatch until an agent.end names it, or a check event answers it and the agent of that check
              is not registered or has an agent.end after its registration (a worker paused on its own task runs on),
              or its worker was recorded as abandoned (an end with the agent's id or name only: no stop hook ran for a
              worker its session took down) and its transcript shows it stopped (given_up).
  redesign    two effective review failures return a step to design. Only a pass that releases a hold starts a
              new failure batch. The second redesign needs a manager ruling.

The dispatch hook records the holds in agent.dispatch (`held`) in every mode and refuses the call in enforce mode.
"""
import os
import time

from proc_lib import session_started
from review_accounting import Reviews
from rework_lib import calculate
from transcript_lib import final_text, find_transcript, tool_use_id

SONNET_WORKER = "worker-sonnet"
COMMITTING = ("worker", "worker-mech", SONNET_WORKER)
CHECK_KINDS = ("agent.verified", "agent.deviation", "agent.unverified")


def max_committers():
    v = os.environ.get("ROTATION_MAX_COMMITTERS") or "3"
    return int(v) if v.isdigit() else 3


def abandoned_agents(events, rid):
    """agent id → (start, end) times of the round's agents whose abandoned end names no dispatch, unless registered
    again since"""
    ids, starts, gone = {}, {}, {}  # ids: agent name → the id it was last started with
    for e in events:
        if e.get("rotationId") != rid:
            continue
        k, a = e.get("kind"), e.get("agent") if isinstance(e.get("agent"), dict) else {}
        aid = a.get("id") or ids.get(a.get("name"))
        if k == "agent.start":
            ids[a.get("name")] = a.get("id")
            starts[a.get("id")] = e.get("ts") or 0
            gone.pop(a.get("id"), None)
        elif k == "agent.end" and aid and a.get("status") == "abandoned" and not e.get("dispatch"):
            gone[aid] = (starts.get(aid, e.get("ts") or 0), e.get("ts") or 0)
    return gone


def stopped(path, own_session):
    """whether the agent of this transcript has stopped: its reply is finished, or its session's process is gone. An
    agent inside a long call or a long reply writes nothing either, so silence alone says nothing. An agent of this
    session went with a restart when it last wrote before the session's process started. Another session's process is
    not known here: its agent counts as stopped after 3 × ROTATION_WORKER_STALE of silence, as in recover_lib"""
    if (final_text(path) or "").strip():
        return True
    written = os.path.getmtime(path)
    if own_session:
        return written < (session_started() or 0)
    return time.time() - written >= 3 * int(os.environ.get("ROTATION_WORKER_STALE") or 1200)


def given_up(dispatch, at, gone, current):
    """whether the agent that answered the dispatch, made at `at`, is one of `gone`, wrote nothing after that end and
    has stopped; `current` is the session asking. Only the agent's .meta.json ties its id to the call; without it the
    dispatch counts as running"""
    session = (dispatch.get("caller") or {}).get("session")
    for aid, (started, ended) in gone.items() if session else ():
        # registration follows the call; the hook runs before every dispatch, so only possible matches are looked up
        path = find_transcript(aid, session, anywhere=False) if started >= at else None
        if path and tool_use_id(path) == dispatch["id"]:
            return os.path.getmtime(path) <= ended + 5 and stopped(path, session == current)
    return False


def running_committers(events, rid, session=None):
    ended = set()      # dispatch ids an agent.end names
    checked = {}       # dispatch id → the agent id of its first check
    started = {}       # agent id → (index, name) of its last agent.start
    ends = []          # (index, agent id, agent name) of every agent.end
    for i, e in enumerate(events):
        k, a = e.get("kind"), e.get("agent") if isinstance(e.get("agent"), dict) else {}
        if k == "agent.end":
            ends.append((i, a.get("id"), a.get("name")))
            if isinstance(e.get("dispatch"), dict) and e["dispatch"].get("id"):
                ended.add(e["dispatch"]["id"])
        elif k == "agent.start" and a.get("id"):
            started[a["id"]] = (i, a.get("name"))
        elif k in CHECK_KINDS and isinstance(e.get("check"), dict) and e["check"].get("dispatch"):
            checked.setdefault(e["check"]["dispatch"], e["check"].get("agentId"))

    gone = abandoned_agents(events, rid)

    def done(d, called):
        did = d["id"]
        if did in ended:
            return True
        if did not in checked:
            return given_up(d, called, gone, session)
        aid = checked[did]
        if aid not in started:
            return True
        at, name = started[aid]
        return any(i > at and (eid == aid or ename == name) for i, eid, ename in ends)

    return [{"id": d["id"], "description": d.get("description"), "step": d.get("step")}
            for d, at in ((e.get("dispatch"), e.get("ts") or 0) for e in events
                          if e.get("kind") == "agent.dispatch" and rid and e.get("rotationId") == rid)
            if isinstance(d, dict) and d.get("decision") == "allow" and d.get("type") in COMMITTING and d.get("id")
            and not done(d, at)]


def holds(events, rid, ty, step=None, session=None):
    """the holds on a new dispatch of kernel type `ty` in round `rid` by `session`, each {"hold": <name>, "why": <text>, …}"""
    out = []
    cap = max_committers()
    if ty in COMMITTING and cap > 0:
        run = running_committers(events, rid, session)
        if len(run) >= cap:
            names = ", ".join(f"{(r['description'] or '(no description)')[:60]} [{r['id']}]" for r in run)
            out.append({"hold": "committers", "running": run,
                        "why": f"{len(run)} committing workers of this round are running (ROTATION_MAX_COMMITTERS={cap}): "
                               f"{names}; dispatch this one when one of them has ended"})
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
