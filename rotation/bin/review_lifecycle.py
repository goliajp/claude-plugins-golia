"""Review lifecycle evidence from the live SubagentStop payload."""

from dispatch_audit import line
from review_accounting import fields, reviewer_type
from transcript_lib import own_running_tasks


def originating_round(events, ident):
    if not ident:
        return None
    for event in reversed(events):
        d = fields(event.get("dispatch"))
        a = fields(fields(event.get("agent")).get("review"))
        if (event.get("kind") == "agent.dispatch" and d.get("id") == ident
                and d.get("decision") == "allow" and reviewer_type(d)):
            return event.get("rotationId")
        if event.get("kind") == "agent.start" and a.get("family") == "codex" and a.get("dispatch") == ident:
            return event.get("rotationId")
    return None


def late_stop(events, rid, aid, tool_id, linked, registration):
    ref = (linked or {}).get("dispatch") or fields((registration or {}).get("review")).get("dispatch")
    if tool_id:
        ref = next((e["dispatch"]["id"] for e in reversed(events) if e.get("kind") == "agent.dispatch"
                    and fields(e.get("dispatch")).get("toolUseId") == tool_id
                    and e["dispatch"].get("decision") == "allow" and reviewer_type(e["dispatch"])), ref)
    origin = originating_round(events, ref)
    if rid and origin and origin != rid:
        return line("review.rejected", rotationId=origin, reviewRejection={
            "class": "late-end", "requestedKind": "SubagentStop", "dispatch": ref, "reviewer": aid,
            "observedRound": rid, "reason": "reviewer stopped after the dispatch's rotation closed"})
    return None


def lifecycle(events, ref, payload, actual, start, origin):
    ident = ref.get("id") or ref.get("dispatch")
    aid = payload["agent_id"]
    round_events = [event for event in events if event.get("rotationId") == origin]
    name = (start or {}).get("name")
    owners = {a["id"] for event in round_events if event.get("kind") == "agent.start"
              for a in [fields(event.get("agent"))] if a.get("id") and a.get("name") == name}
    previous = next((event for event in reversed(round_events) for a in [fields(event.get("agent"))]
                     if event.get("kind") in ("agent.stop", "agent.end")
                     and (a.get("id") == aid or (not a.get("id") and name and a.get("name") == name and owners == {aid}))
                     and (fields(event.get("dispatch")).get("id") == ident
                          or fields(a.get("review")).get("dispatch") == ident
                          or (event["kind"] == "agent.end" and not event.get("dispatch")
                              and not fields(a.get("review")).get("dispatch")))), {})
    if previous.get("kind") == "agent.end":
        return None
    path = payload.get("agent_transcript_path")
    bg = payload.get("background_tasks")
    paused = own_running_tasks(path, bg)
    if prior := fields(previous.get("agent")).get("paused"):
        paused = sorted(set(paused) | {t["id"] for t in bg or [] if isinstance(t, dict)
                                       and t.get("status") == "running" and t.get("id") in prior})
    if not (start or paused or previous):
        return None  # a first terminal check already suffices for an unregistered reviewer
    agent = {"name": name or aid, "role": "reviewer", "id": aid}
    if paused:
        agent["paused"] = paused
    else:
        agent["status"] = "ok"
    bound = {"reviewHookRound": origin} if origin else {}
    return line("agent.stop" if paused else "agent.end", agent=agent,
                dispatch={"id": ident, "toolUseId": ref.get("toolUseId")},
                hook={"event": "SubagentStop", "agentType": payload.get("agent_type"), "transcript": path},
                actual=actual, backgroundTasks=bg if isinstance(bg, list) else None, **bound)
