#!/usr/bin/env python3
"""Holds on a new dispatch of the round beyond its type, model and effort, read from the round's events.

  committers  a committing worker (kernel type worker, worker-mech or worker-sonnet) while ROTATION_MAX_COMMITTERS (default 3; 0 =
              no cap) committing workers of the round are still running. A dispatch runs from its allowed
              agent.dispatch until an agent.end names it, or a check event answers it and the agent of that check
              is not registered or has an agent.end after its registration (a worker paused on its own task runs on).
  redesign    two effective review failures return a step to design. Only a pass that releases a hold starts a
              new failure batch. The second redesign needs a manager ruling.

The dispatch hook records the holds in agent.dispatch (`held`) in every mode and refuses the call in enforce mode.
"""
import os

from review_accounting import Reviews
from rework_lib import calculate

SONNET_WORKER = "worker-sonnet"
COMMITTING = ("worker", "worker-mech", SONNET_WORKER)
CHECK_KINDS = ("agent.verified", "agent.deviation", "agent.unverified")


def max_committers():
    v = os.environ.get("ROTATION_MAX_COMMITTERS") or "3"
    return int(v) if v.isdigit() else 3


def running_committers(events, rid):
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

    def done(did):
        if did in ended:
            return True
        if did not in checked:
            return False
        aid = checked[did]
        if aid not in started:
            return True
        at, name = started[aid]
        return any(i > at and (eid == aid or ename == name) for i, eid, ename in ends)

    return [{"id": d["id"], "description": d.get("description"), "step": d.get("step")}
            for d in (e.get("dispatch") for e in events
                      if e.get("kind") == "agent.dispatch" and rid and e.get("rotationId") == rid)
            if isinstance(d, dict) and d.get("decision") == "allow" and d.get("type") in COMMITTING and d.get("id")
            and not done(d["id"])]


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
