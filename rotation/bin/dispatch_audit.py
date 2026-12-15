#!/usr/bin/env python3
"""The dispatch records once the agents are gone: which allowed dispatches no check event answers.

  unverified <events log> <rotation id>
      The round's dispatches that were allowed, have no check event (agent.verified / agent.deviation /
      agent.unverified), and whose caller has ended (an agent with an agent.end after the call, the round's executor, or a
      manager session followed by a manager.stop or another manager session): one agent.unverified line each, reason "no stop
      matched", in dispatch_lib.py's line format. trigger.sh records them as the round closes; recover.sh lists the
      same dispatches before that.
"""
import json
import os
import sys

CHECK_KINDS = ("agent.verified", "agent.deviation", "agent.unverified")


def read_events(path):
    out = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except ValueError:
                    continue
    except OSError:
        pass
    return out


def line(kind, **fields):
    return "\t".join([kind] + [f"{k}=raw:{json.dumps(v, ensure_ascii=False, separators=(',', ':'))}" for k, v in fields.items()])


def compare(dispatch, act):
    expected, subagent_type = dispatch.get("expected"), dispatch.get("subagentType")
    if dispatch.get("projectType"):
        return "agent.unverified", [], "project type"
    if expected is None:
        return ("agent.deviation", ["type"], f"{subagent_type} is not a rotation agent type") if subagent_type == "general-purpose" else (None, [], None)
    diff = []
    for k in ("model", "effort"):
        v = act.get(k)
        if v is not None and v != expected[k]:
            diff.append(k)
    if diff:
        return "agent.deviation", diff, None
    if act.get("missing"):
        return "agent.unverified", [], act["missing"]
    return "agent.verified", [], None


def checked_ids(events):
    return {(e.get("check") or {}).get("dispatch") for e in events if e.get("kind") in CHECK_KINDS and isinstance(e.get("check"), dict)}


def open_dispatches(events, since):
    """allowed dispatches recorded at or after `since` that no check event answers yet"""
    done = checked_ids(events)
    return [dict(e["dispatch"], ts=e.get("ts")) for e in events
            if e.get("kind") == "agent.dispatch" and isinstance(e.get("dispatch"), dict) and (e.get("ts") or 0) >= since
            and e["dispatch"].get("decision") == "allow" and e["dispatch"].get("id") not in done]


def checkable(d):
    """whether the SubagentStop hook will ever answer this dispatch: a type of roles.tsv (the kernel's or the
    project's) or general-purpose; any other type (Explore, Plan, …) gets no check event"""
    return d.get("type") is not None or d.get("subagentType") == "general-purpose"


def caller_ended(d, events):
    """the agent that made the call has an agent.end after it, or the manager session that made it was followed by a
    manager.stop or by another manager session"""
    caller = d.get("caller") or {}
    ts = d.get("ts") or 0
    later = [e for e in events if (e.get("ts") or 0) >= ts]
    aid = caller.get("agentId")
    if aid:
        names = {(e.get("agent") or {}).get("name") for e in events
                 if e.get("kind") == "agent.start" and isinstance(e.get("agent"), dict) and e["agent"].get("id") == aid}
        return any(e.get("kind") == "agent.end" and isinstance(e.get("agent"), dict)
                   and (e["agent"].get("id") == aid or (not e["agent"].get("id") and e["agent"].get("name") in names))
                   for e in later)
    sid = caller.get("session")
    return any(e.get("kind") == "manager.stop" or (e.get("kind") in ("manager.start", "manager.spawn")
                                                   and e.get("managerSession") != sid) for e in later)


def round_start(events, rotation_id):
    ts = [e.get("ts") or 0 for e in events if rotation_id and e.get("rotationId") == rotation_id]
    return min(ts) if ts else 0


def unmatched(events, since, closing=False):
    """the dispatches allowed at or after `since`, with no check event, whose caller has ended. closing: the round
    is being closed, so its executors count as ended whether or not they recorded an agent.end"""
    executors = {(e.get("agent") or {}).get("id") for e in events if e.get("kind") == "agent.start"
                 and isinstance(e.get("agent"), dict) and e["agent"].get("role") == "rotation" and (e.get("ts") or 0) >= since} if closing else set()
    return [d for d in open_dispatches(events, since)
            if (closing and (d.get("caller") or {}).get("agentId") in executors - {None}) or caller_ended(d, events)]


def unverified_lines(log, rotation_id):
    events = read_events(log)
    return [line("agent.unverified", check={
        "dispatch": d.get("id"), "toolUseId": d.get("toolUseId"), "step": d.get("step"), "attempt": d.get("attempt"),
        "agentId": None, "subagentType": d.get("subagentType"), "type": d.get("type"), "expected": d.get("expected"),
        "actual": None, "diff": [], "reason": "no stop matched", "transcript": None})
        for d in unmatched(events, round_start(events, rotation_id), closing=True)]

def main(argv):
    if len(argv) == 3 and argv[0] == "unverified":
        out = unverified_lines(argv[1], argv[2])
        if out:
            print("\n".join(out))
        return 0
    print("usage: dispatch_audit.py unverified <events log> <rotation id>", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
