"""Apply manager round writes under the lane event log's append lock."""

import os
import re
import secrets
import sys
from pathlib import Path

from manager_auth import legacy_record_manager
from review_append import ancillary, current_round, observed_round
from round_context import state_for_log
from round_state import unavailable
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


def checked_round(record, path, defer_initial=False):
    events = read_events(path)
    if not record.get("managerStart") and (problem := legacy_record_manager(record, events)):
        return refuse(problem)
    state = state_for_log(path, events)
    active = current_round()
    if (record.get("rotationId") or "") != active or observed_round(events, active) != active:
        return refuse("the current round changed; run round next before retrying")
    if record["kind"] == "round.attributed":
        return annotate(record, events, state)
    if active in state.ends or active in state.bound or active in state.unbundled:
        return refuse("the round already ended or has a bundle decision")
    decision = state.next_action(active, show_unbound=False)
    if record["kind"] == "rplan.start" and decision.startswith("DECIDE "):
        return refuse(f"{decision}: {state.explain(active, show_unbound=False)}")
    if record["kind"] == "rplan.start":
        plan = record["rplan"]
        if problem := unavailable(state, plan["bundle"]):
            return refuse(problem)
        bundle = state.bundles[plan["bundle"]]
        if bundle.version != plan["bundleVersion"]:
            return refuse(f"{bundle.id} was revised after this plan was frozen (plan: {plan['bundleVersion'][:8]}, "
                          f"accepted: {bundle.version[:8]}); run hardev round bind again")
        intent = f"BIND {bundle.id} r{plan['n']}"
        valid = decision == intent or (bundle.returned and decision == f"{intent} (returned {bundle.returned})")
        from bundle_append import same_lane_head

        if not valid:
            return refuse(f'round next says "{decision}", not {intent}: {state.explain(active, show_unbound=False)}')
        if plan["head"] != record["head"]:
            return refuse(f"the plan was frozen at {plan['head'][:9]} but the lane HEAD is {(record['head'] or '?')[:9]}; "
                          "run hardev round bind again")
        if not same_lane_head(record):
            return refuse(f"{os.environ['AUTORUN_EVENT_REF']} moved while binding; run hardev round bind again")
    else:
        body = record["round"]
        if body["kind"] == "repair" and body.get("for") not in state.bundles:
            return refuse("repair requires a recorded bundle from this lane")
    try:
        record["rotationId"] = active or cold_round(record, write=not defer_initial)
        if not active and defer_initial:
            record["_managerInitial"] = record["rotationId"]
    except ValueError as error:
        return refuse(str(error))
    if active in state.starts:
        record["late"] = True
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


def cold_round(record, write=True):
    rid = os.environ.get("ROTATION_ROTATION_ID") or f"r-{record['ts']}-{secrets.token_hex(2)}"
    if not re.fullmatch(r"r-[0-9]+-[0-9a-f]{4}", rid):
        raise ValueError("ROTATION_ROTATION_ID must be r-<epoch>-<4 hex>")
    if write:
        write_initial(rid)
    return rid


def write_initial(rid):
    Path(os.environ["AUTORUN_EVENT_INITIAL"]).write_text(rid + "\n", encoding="utf-8")


def executor_start(record, path):
    active = current_round()
    events = read_events(path)
    moved = (record.get("rotationId") or "") != active or observed_round(events, active) != active
    # The common admission check already warns in observe mode. Keep legacy registration available.
    if moved and os.environ.get("ROTATION_BUNDLE_MODE") != "observe":
        return refuse("the current round changed before registration; run hardev recover")
    try:
        rid = active or cold_round(record)
    except ValueError as error:
        return refuse(str(error))
    record["rotationId"] = rid
    agent = record["agent"]
    public = {"name": agent["name"], "id": agent["id"]}
    start = ancillary(record, "rotation.start", "agent", public)
    start.update(mode="subagent", rotationAgent=agent["name"], managerSession=record.get("managerSession"))
    return [record, start], 0
