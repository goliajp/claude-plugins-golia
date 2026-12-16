"""Apply manager round writes under the lane event log's append lock."""

import os
import secrets
import sys
from pathlib import Path

from review_append import ancillary, current_round, observed_round
from round_context import state_for_log
from step_lib import read_events


def refuse(reason):
    print(f"round: {reason}", file=sys.stderr)
    return [], 3


def annotate(record, events, state):
    body = record["round"]
    target = body["rid"]
    if body["bundle"] not in state.bundles:
        return refuse(f"no bundle {body['bundle']} in this lane")
    if target not in state.starts and target not in state.ends:
        return refuse(f"no recorded round {target} in this lane")
    previous = [e["round"] for e in events if e["kind"] == "round.attributed"
                and (e.get("round") or {}).get("rid") == target]
    if previous:
        return ([], 0) if previous[-1] == body else refuse(f"{target} already has an attribution")
    return [record], 0


def checked_round(record, path):
    events = read_events(path)
    state = state_for_log(path, events)
    active = current_round()
    if (record.get("rotationId") or "") != active or observed_round(events, active) != active:
        return refuse("the current round changed; run round next before retrying")
    if record["kind"] == "round.attributed":
        return annotate(record, events, state)
    if active in state.starts or active in state.ends or active in state.bound or active in state.unbundled:
        return refuse("the round already started or has a bundle decision")
    decision = state.next_action(active)
    if decision.startswith("DECIDE "):
        return refuse(decision)
    if record["kind"] == "rplan.start":
        plan = record["rplan"]
        bundle = state.bundles.get(plan["bundle"])
        if not bundle or (bundle.status != "open" and not bundle.returned) or bundle.version != plan["bundleVersion"]:
            return refuse("the accepted bundle changed; run round next before retrying")
        intent = f"BIND {bundle.id} r{plan['n']}"
        valid = decision == intent or (bundle.returned and decision == f"{intent} (returned {bundle.returned})")
        if not valid or plan["head"] != record["head"]:
            return refuse("the binding plan or lane HEAD changed; run round next before retrying")
    else:
        body = record["round"]
        if body["kind"] == "repair" and body.get("for") not in state.bundles:
            return refuse("repair requires a recorded bundle from this lane")
    if not active:
        active = f"r-{record['ts']}-{secrets.token_hex(2)}"
        marker = Path(os.environ["AUTORUN_EVENT_INITIAL"])
        marker.write_text(active + "\n", encoding="utf-8")
    record["rotationId"] = active
    if record["kind"] == "rplan.start":
        return [ancillary(record, "rplan.accept", "rplan", record["rplan"]), record], 0
    return [record], 0


def admission_problem(record, path):
    kind = record["kind"]
    if kind == "agent.start" and (record.get("agent") or {}).get("role") != "rotation":
        return None
    if kind not in ("agent.start", "rotation.start", "step.add"):
        return None
    events = read_events(path)
    state = state_for_log(path, events)
    rid = current_round()
    if (record.get("rotationId") or "") != rid or observed_round(events, rid) != rid:
        return "the round changed; run hardev round next before retrying"
    bound = state.bound.get(rid)
    if not bound and rid not in state.unbundled:
        return f"bind the round before registration or step add; run hardev round next ({state.next_action(rid)})"
    plan = (record.get("step") or {}).get("plan")
    if bound and plan:
        project = Path(os.environ["AUTORUN_EVENT_PROJECT"])
        lane = os.environ["AUTORUN_EVENT_LANE"]
        allowed = [(project / ".claude" / "bundles" / lane / bundle).resolve() for bundle in bound]
        plan_path = (project / plan.partition("#")[0]).resolve()
        if not any(root in plan_path.parents for root in allowed):
            return "step plan is outside this round's bound bundle"
    return None
