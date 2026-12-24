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
from review_wording import earlier_note, reword_problem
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


def accept_revised(record, start, path, editable):
    """(problem, rplan.accept record): under bundle protocol 2 nobody accepts a round plan by hand, so the ruling
    checks and freezes the revised plan file of the round and accepts it in the same write"""
    import plan_check
    from bundle_page import freeze_bytes

    if path != editable:
        return f"change-plan takes the round's own plan file, {editable.name}, revised in place", None
    try:
        data = path.read_bytes()
        plan_check.VCS_BIN = os.environ.get("AUTORUN_EVENT_VCS") or "git"
        findings = plan_check.check(data.decode("utf-8"), os.environ["AUTORUN_EVENT_PROJECT"], record.get("head"), bundle_v2=True)
        if findings:
            return "the revised plan fails the mechanical check: " + "; ".join(findings), None
        digest, frozen = freeze_bytes(path, data)
    except (OSError, ValueError) as error:
        return f"the revised plan cannot be frozen: {error}", None
    bound = start["rplan"]
    body = {"bundle": bound["bundle"], "n": bound["n"], "sha256": digest, "version": digest[:8],
            "file": str(Path(bound["file"]).with_name(frozen.name)), "stage": "final", "head": record.get("head"),
            "bundleVersion": bound.get("bundleVersion"), "revises": bound["sha256"]}
    return None, ancillary(record, "rplan.accept", "rplan", body)


def bound_plan(record, events, ledger, plan):
    """(problem, the rplan.accept this ruling makes, if any) for the plan a change-plan ruling names"""
    starts = {e["rplan"]["bundle"]: e for e in ledger.events
              if e.get("kind") == "rplan.start" and fields(e.get("rplan")).get("bundle")}
    if not starts:
        return None, None
    project = Path(os.environ["AUTORUN_EVENT_PROJECT"])
    path = (project / plan.partition("#")[0]).resolve()
    root = (project / ".claude" / "bundles").resolve()
    outside = "change-plan requires a plan under a bundle this round is bound to"
    try:
        lane, bundle, *_ = path.relative_to(root).parts
    except ValueError:
        return outside, None
    if bundle not in starts:
        return outside, None
    not_accepted = "change-plan requires an accepted round plan (rplan accept)"
    try:
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return not_accepted, None
    revised = starts[bundle].get("bundleProtocol") == 2
    for e in reversed(events):
        accepted = fields(e.get("rplan"))
        if e.get("kind") != "rplan.accept" or accepted.get("stage") != "final" or accepted.get("bundle") != bundle:
            continue
        if not accepted.get("file") or accepted.get("sha256") != digest:
            if revised:
                break  # the round is judged by its last acceptance
            continue
        frozen = (project / accepted["file"]).resolve()
        editable = root / lane / bundle / f'r{accepted.get("n")}.plan.md'
        if frozen == editable.with_name(f"{editable.stem}.{digest[:8]}.md") and path in (frozen, editable):
            return None, None
    if revised:
        return accept_revised(record, starts[bundle], path, root / lane / bundle / f'r{starts[bundle]["rplan"]["n"]}.plan.md')
    return not_accepted, None


def source_problem(ledger, source):
    """why a new step cannot take the place of step `source` of this round, or None"""
    row = steps(ledger.events, ledger.rid).get((ledger.rid, source))
    if row is None:
        return f"no manager split authorizes this step, and the round has no step {source}"
    ruling = next((e["step"].get("action") for e in reversed(ledger.events) if e.get("kind") == "step.ruling"
                   and fields(e.get("step")).get("id") == source), None)
    if ruling == "split":
        return "no manager split authorizes this step"
    if row["state"] == "dropped":
        return None
    way = ("the manager rules it (step rule … abandon)" if calculate(ledger, source).status == "manager-hold"
           else "drop it (step drop)")
    return f"step {source} is still {row['state']}: {way} before a step takes its place"


def replaced_step(ledger, step):
    """the step of this round a new one does again: returned to design, not cleared since, with an id the new one extends
    (s27 → s27b or s27-redo; not s2 → s27, and s2 → s2-docs only once s2 has ended), or the same plan section, or the
    same text when one of them names no plan: steps that each have a plan may all be called `see plan`, and those of one file may share its version"""
    text = " ".join((step.get("text") or "").split())
    split = {e["step"]["id"] for e in ledger.events if e.get("kind") == "step.ruling" and e["step"].get("action") == "split"}
    for (_, ident), row in steps(ledger.events, ledger.rid).items():
        if step.get("plan") and row.get("plan"):
            alike = "#" in step["plan"] and (step["plan"], step.get("planVersion")) == (row["plan"], row.get("planVersion"))
        else:
            alike = text and text == " ".join((row.get("text") or "").split())
        suffix = r"\D.*" if row["state"] == "dropped" else r"[a-z]|[-._](v|r|try)?\d+|(v|r|try)\d+|[-._]?(redo|again|retry|bis)"
        same = alike or re.fullmatch(re.escape(ident) + f"(?:{suffix})", step["id"])
        if same and ident not in split and calculate(ledger, ident).status != "clear":
            return ident
    return None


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
    accepted = None
    if action == "change-plan":
        if not isinstance(body.get("plan"), str) or not body["plan"] or not body.get("to") or body["to"] == plan.get("planVersion"):
            return reject(record, state, "change-plan requires a different plan version")
        problem, accepted = bound_plan(record, events, ledger, body["plan"])
        if problem:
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
    return [row for row in (record, accepted, extension) if row], 0


def checked_step(record, path, rid):
    events = read_events(path)
    ledger = Reviews(events, rid)
    kind = record["kind"]
    step = record["step"]
    on_disk = record.pop("reviewedFiles", {})
    compared = record.pop("wordingCheck", None)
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
        source = step.get("from")
        if source and source != parent and (problem := parent and "no manager split authorizes this step" or source_problem(ledger, source)):
            return reject(record, state, problem)
        if not source and (held := replaced_step(ledger, step)):
            return reject(record, state, f"it does step {held} again, which was returned to design and has no passing design review since: "
                                         f"end {held} (step drop, or the manager's step rule {held} abandon) and add this one with --from {held}")
        if parent and (rid, step["id"]) in steps(ledger.events, rid):
            return reject(record, state, "this split child has already been added")
    if kind == "step.reword":
        note = earlier_note(state)
        if problem := reword_problem(step, state, compared):
            return reject(record, state, "\n".join(filter(None, (problem, note))))
        if note:
            print(f"step {step['id']}: {note}", file=sys.stderr)
        step.update(review=state.wording["id"], reviewed=state.wording["sha"])
    if kind == "step.done":
        if state.status != "clear":
            return reject(record, state, f"the step is held for {state.status}")
        if state.wording and (not state.reworded or step.get("sha") != state.reworded):
            return reject(record, state, f"the last code review ({state.wording['id']}) asks for wording changes: record them with "
                                         "step reword <id> <commit> --changes <file> and close the step on that commit; "
                                         "after a change of code have the commit reviewed again")
        if state.released >= 0:
            reviewed = state.content_passes.get(step.get("sha"), {})
            answered = state.reworded and step.get("sha") == state.reworded
            if not reviewed and not answered and step.get("sha") not in state.passes:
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
