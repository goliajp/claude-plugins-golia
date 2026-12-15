"""Validate step mutations against the locked review ledger."""

import os
import re
import sys

from dispatch_audit import read_events
from dispatch_lib import manager_session
from review_accounting import Reviews
from review_append import ancillary, current_round, round_end
from review_identity import fields
from rework_lib import calculate
from step_lib import steps


def reject(record, state, message):
    body = {"id": record["step"]["id"], "requestedKind": record["kind"],
            "class": state.status, "ordinal": state.count, "reason": message}
    print(f"step {body['id']}: {message}", file=sys.stderr)
    return [ancillary(record, "step.rejected", "step", body)], 3


def ruled_records(record, events, ledger, state):
    body = record["step"]
    action = body.get("action")
    session = record.get("managerSession")
    if state.status != "manager-hold":
        return reject(record, state, "the step is not waiting for a manager ruling")
    if not session or session != manager_session(events) or (
        os.environ.get("CLAUDE_CODE_SESSION_ID") and record.get("managerAgent")
    ):
        return reject(record, state, "a ruling requires the current manager session")
    if not isinstance(body.get("reason"), str) or not body["reason"].strip():
        return reject(record, state, "the ruling needs a reason")
    ident = body["id"]
    current = steps(ledger.events, ledger.rid)
    plan = current.get((ledger.rid, ident), {})
    if action == "change-plan":
        if not body.get("plan") or not body.get("to") or body["to"] == plan.get("planVersion"):
            return reject(record, state, "change-plan requires a different plan version")
        change = {"id": ident, "from": plan.get("planVersion"), "to": body["to"], "plan": body["plan"]}
        extension = ancillary(record, "step.replan", "step", change)
    elif action in ("split", "abandon"):
        if action == "split":
            into = body.get("into")
            if (not isinstance(into, list) or len(into) < 2 or any(
                not isinstance(child, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", child)
                or child == ident or (ledger.rid, child) in current for child in into
            ) or len(set(into)) != len(into)):
                return reject(record, state, "split needs distinct new step ids")
        extension = ancillary(record, "step.drop", "step", {"id": ident, "reason": body["reason"]})
    else:
        return reject(record, state, "the ruling must be split, abandon or change-plan")
    body.update(ordinal=state.count, reviews=state.failures)
    return [record, extension], 0


def checked_step(record, path, rid):
    events = read_events(path)
    ledger = Reviews(events, rid)
    kind = record["kind"]
    step = record["step"]
    state = calculate(ledger, step["id"])
    if rid != current_round() or (rid and round_end(events, rid)):
        return reject(record, state, "the step's rotation closed or changed")
    if kind == "step.ruling":
        return ruled_records(record, events, ledger, state)
    if kind == "step.add":
        declared = any(
            e["kind"] == "step.ruling" and fields(e.get("step")).get("id") == step["from"]
            and e["step"].get("action") == "split" and step["id"] in e["step"].get("into", [])
            for e in ledger.events
        )
        return ([record], 0) if declared else reject(record, state, "no manager split authorizes this step")
    if kind == "step.done":
        if state.status != "clear":
            return reject(record, state, f"the step is held for {state.status}")
        if state.released >= 0 and step.get("sha") not in state.passes:
            return reject(record, state, "completion requires a fresh code review pass on this commit after redesign")
    if kind in ("step.drop", "step.replan") and state.status in ("manager-hold", "closed"):
        return reject(record, state, "the step requires a manager ruling")
    return [record], 0


def close_with_carry(record, path):
    from rework_lib import manager_holds

    rid = record.get("rotationId")
    items = manager_holds(read_events(path), rid) if rid else []
    if not items or not record.get("next"):
        return [record]
    record["reworkCarry"] = items
    rows = [record]
    for item in items:
        body = dict(item, originRound=rid)
        queued = ancillary(record, "step.carry", "step", body)
        queued["rotationId"] = record["next"]
        rows.append(queued)
    return rows


if __name__ == "__main__":
    log, next_rid = sys.argv[1:]
    carry = [e["step"] for e in read_events(log) if e.get("kind") == "step.carry" and e.get("rotationId") == next_rid]
    if carry:
        print("\n## Steps awaiting a manager ruling\n")
        for step in carry:
            print(f"- `{step['id']}` · redesign {step['ordinal']} · origin `{step['originRound']}`")
