"""Validate step mutations against the locked review ledger."""

import hashlib
import os
import re
import sys
from pathlib import Path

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


def split_children(events, rid):
    previous = next((e for e in reversed(events) if e.get("kind") == "rotation.end" and e.get("next") == rid), {})
    children = dict(previous.get("splitCarry", {}))
    for e in events:
        if e.get("rotationId") == rid and e.get("kind") == "step.ruling" and e["step"].get("action") == "split":
            children.update((child, e["step"]["id"]) for child in e["step"]["into"])
    return children


def bound_plan_problem(events, ledger, plan):
    bundles = {(e.get("rplan") or {}).get("bundle") for e in ledger.events if e.get("kind") == "rplan.start"}
    bundles.discard(None)
    if not bundles:
        return None
    project = Path(os.environ["AUTORUN_EVENT_PROJECT"])
    path = (project / plan.partition("#")[0]).resolve()
    root = (project / ".claude" / "bundles").resolve()
    outside = "change-plan requires a plan under a bundle this round is bound to"
    try:
        lane, bundle, *_ = path.relative_to(root).parts
    except ValueError:
        return outside
    if bundle not in bundles:
        return outside
    not_accepted = "change-plan requires an accepted round plan (rplan accept)"
    try:
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return not_accepted
    for e in reversed(events):
        accepted = fields(e.get("rplan"))
        if (e.get("kind") != "rplan.accept" or accepted.get("stage") != "final" or accepted.get("bundle") != bundle
                or not accepted.get("file") or accepted.get("sha256") != digest):
            continue
        frozen = (project / accepted["file"]).resolve()
        editable = root / lane / bundle / f'r{accepted.get("n")}.plan.md'
        if frozen == editable.with_name(f"{editable.stem}.{digest[:8]}.md") and path in (frozen, editable):
            return None
    return not_accepted


def ruled_records(record, events, ledger, state):
    body = record["step"]
    action = body.get("action")
    session = record.get("managerSession")
    if state.status != "manager-hold":
        return reject(record, state, "the step is not waiting for a manager ruling")
    if not record.get("managerStart") and (
        not session or session != manager_session(events)
        or (os.environ.get("CLAUDE_CODE_SESSION_ID") and record.get("managerAgent"))
    ):
        return reject(record, state, "a ruling requires the current manager session")
    if not isinstance(body.get("reason"), str) or not body["reason"].strip():
        return reject(record, state, "the ruling needs a reason")
    ident = body["id"]
    current = steps(ledger.events, ledger.rid)
    plan = current.get((ledger.rid, ident), {})
    if action == "change-plan":
        if not isinstance(body.get("plan"), str) or not body["plan"] or not body.get("to") or body["to"] == plan.get("planVersion"):
            return reject(record, state, "change-plan requires a different plan version")
        if problem := bound_plan_problem(events, ledger, body["plan"]):
            return reject(record, state, problem)
        change = {"id": ident, "from": plan.get("planVersion"), "to": body["to"], "plan": body["plan"]}
        extension = ancillary(record, "step.replan", "step", change)
    elif action in ("split", "abandon"):
        if action == "split":
            into = body.get("into")
            reserved = split_children(events, ledger.rid)
            if (not isinstance(into, list) or len(into) < 2 or any(
                not isinstance(child, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", child)
                or child == ident or child in reserved or (ledger.rid, child) in current for child in into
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
    on_disk = record.pop("reviewedFiles", {})
    state = calculate(ledger, step["id"])
    active = current_round()
    closed = round_end(events, rid) if rid else {}
    if (kind == "step.add" and rid == active and closed.get("next")
            and os.environ.get("ROTATION_BUNDLE_MODE") != "enforce"):
        print(f"step add: advance the round marker from {rid} to {closed['next']}; run hardev recover",
              file=sys.stderr)
    elif rid != active or closed:
        return reject(record, state, "the step's rotation closed or changed")
    if kind == "step.ruling":
        return ruled_records(record, events, ledger, state)
    if kind == "step.add":
        parent = split_children(events, rid).get(step["id"])
        if parent and not step.get("from"):
            return reject(record, state, f"this split child requires --from {parent}")
        if step.get("from") != parent:
            return reject(record, state, "no manager split authorizes this step")
        if parent and (rid, step["id"]) in steps(ledger.events, rid):
            return reject(record, state, "this split child has already been added")
    if kind == "step.done":
        if state.status != "clear":
            return reject(record, state, f"the step is held for {state.status}")
        if state.released >= 0:
            reviewed = state.content_passes.get(step.get("sha"), {})
            if not reviewed and step.get("sha") not in state.passes:
                return reject(record, state,
                              "completion requires a fresh code review pass on this commit after redesign")
            problems = [on_disk.get(ident, "a code review pass was recorded meanwhile; run step done again")
                        for ident in reviewed]
            if problems and all(problems):
                return reject(record, state, problems[-1])
    if kind in ("step.drop", "step.replan") and state.status in ("manager-hold", "closed"):
        return reject(record, state, "the step requires a manager ruling")
    return [record], 0


def close_with_carry(record, path):
    from rework_lib import manager_holds

    rid = record.get("rotationId")
    next_rid = record.get("next")
    if not rid or not next_rid:
        return [record], next_rid
    events = read_events(path)
    prior = round_end(events, rid)
    if prior.get("next"):
        return [], prior["next"]
    children = split_children(events, rid)
    for e in events:
        if e.get("rotationId") == rid and e.get("kind") == "step.add":
            children.pop(fields(e.get("step")).get("id"), None)
    if children:
        record["splitCarry"] = children
    items = manager_holds(events, rid)
    if items:
        record["reworkCarry"] = items
    rows = [record]
    for item in items:
        body = dict(item, originRound=rid)
        queued = ancillary(record, "step.carry", "step", body)
        queued["rotationId"] = next_rid
        rows.append(queued)
    return rows, next_rid


if __name__ == "__main__":
    log, next_rid = sys.argv[1:]
    carry = [e["step"] for e in read_events(log) if e.get("kind") == "step.carry" and e.get("rotationId") == next_rid]
    if carry:
        print("\n## Steps awaiting a manager ruling\n")
        for step in carry:
            print(f"- `{step['id']}` · redesign {step['ordinal']} · origin `{step['originRound']}`")
