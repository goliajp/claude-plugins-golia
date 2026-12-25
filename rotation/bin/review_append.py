"""Check and commit one review submission while the event log is locked."""

import json
import os
import secrets
import sys
from pathlib import Path

from dispatch_audit import CHECK_KINDS, read_events
from dispatch_step import tries
from review_accounting import Reviews
from review_files import UNUSED, ReviewedFiles, content_problem
from review_identity import KINDS, eligible_reviewers, fields, helper_verdict_problem
from review_lifecycle import originating_round
from review_request import wording_note
from review_results import result_problem
from rework_lib import calculate, design_review_limit
from step_lib import steps


UNSTATED = "review.design does not apply, leave it out"


def read_marker(name):
    path = Path(os.environ[name])
    if path.is_file():
        with path.open(encoding="utf-8") as source:
            return "".join(source.readline().split())
    return ""


def current_round():
    intent = read_marker("AUTORUN_EVENT_INTENT")
    if intent:
        return intent
    rotations = read_events(os.environ["AUTORUN_EVENT_ROTATIONS"])
    return next((e["rotationId"] for e in reversed(rotations) if isinstance(e, dict) and e.get("rotationId")), "") \
        or read_marker("AUTORUN_EVENT_INITIAL")


def round_end(events, rid):
    return next((e for e in reversed(events) if isinstance(e, dict) and e.get("kind") == "rotation.end"
                 and e.get("rotationId") == rid), {})


def observed_round(events, active):
    # The trigger publishes the next round in the append log before advancing its marker.
    return round_end(events, active).get("next") or active


def evidence_fields(record):
    key = {"review.result": "review", "design.review": "design"}.get(record["kind"])
    if key:
        return fields(record.get(key))
    agent = fields(record.get("agent"))
    return {**fields(agent.get("review")), "reviewer": agent.get("id")}


def ancillary(record, kind, key, value, reuse_id=False):
    row = {k: v for k, v in record.items() if k in ("at", "ts", "rotationId", "head", "lane")}
    row.update(id=record["id"] if reuse_id else f"{row['ts']}-{secrets.token_hex(4)}", kind=kind)
    row[key] = value
    return row


def stale_problem(ledger, state, verdict, row, release_proof):
    """why a pass may belong to the design before the clearance: its commit, or the content of review.files when the
    commit is an old one, must be new, and so must its dispatch"""
    if not release_proof or release_proof["release"] != state.release_event:
        return "the design clearance was recorded meanwhile; record the review again"
    if "design" in verdict and verdict["design"] != state.release_event:
        return (f"review.design names {verdict['design']}, which is not the clearance of this step's design in force "
                f"({state.release_event})")
    if not release_proof["ok"]:
        return release_proof["why"]
    if "design" in verdict and not release_proof.get("restated"):
        return f"{UNSTATED}: the reviewed commit was made after the design clearance"
    release = ledger.events[state.released]
    # a commit from before the clearance that the review judged against the cleared design is no old one
    old_commit = bool(release_proof.get("old")) or not release_proof.get("restated") and (
        verdict["sha"] in state.earlier_shas or bool(release.get("head")) and verdict["sha"].startswith(release["head"]))
    if old_commit and "files" not in verdict:
        return ("the reviewed commit was already recorded before design clearance "
                "(for files that are in no commit, name them in review.files)")
    if "files" in verdict:
        reader = ReviewedFiles(os.environ["AUTORUN_EVENT_PROJECT"], os.environ.get("ROTATION_VCS_BIN") or "git",
                               verdict["sha"])
        if problem := content_problem(reader, ledger, release, verdict, old_commit, bool(release_proof.get("old"))):
            return problem
    if old_commit:
        verdict["contentBasis"] = state.release_event
    if not any(event.get("id") == row["evidence"] for event in ledger.events[state.released + 1:]):
        return "dispatch predates the latest design clearance"
    if "line" in release_proof:
        verdict["line"] = release_proof["line"]
    return None


def check_submission(kind, doc, ledger, release_proof):
    if kind == "agent.start":
        return None, ledger.registration_problem(fields(doc.get("agent")))
    if kind == "agent.end":
        return None, ledger.end_problem(fields(doc.get("agent")))
    key, role = KINDS[kind]
    verdict = fields(doc.get(key))
    if "dispatch" not in verdict and isinstance(verdict.get("reviewer"), str):
        # A completion check or early registration can supply the one immutable identity for an old command.
        names = ledger.names.get(verdict["reviewer"], set())
        ids = ledger.candidate_ids(verdict["reviewer"]) if len(names) < 2 else set()
        candidates = [(ident, row, actor) for ident, row in ledger.dispatches.items()
                      for actors in [eligible_reviewers(row)] if len(actors) == 1
                      for actor in actors & ids if ledger.trusted.get(actor, ident) == ident
                      and row["subject"][0] == role and row["subject"][1] in (None, verdict.get("step"))
                      and (not row["linkable"] or verdict.get("try") is None or row["subject"][2] == verdict["try"])]
        if len(candidates) == 1:
            ident, row, actor = candidates[0]
            verdict.update(dispatch=ident, reviewer=actor)
            if verdict.get("try") is None and row["linkable"]:
                verdict["try"] = row["subject"][2]
    dispatch = verdict.get("dispatch")
    row = ledger.dispatches.get(dispatch) if isinstance(dispatch, str) else None
    if row:
        if row["linkable"]:
            verdict.setdefault("try", row["subject"][2])
    issue = helper_verdict_problem(row, doc)
    problem = ("conflict", issue) if issue else result_problem(ledger, kind, verdict)
    if problem is None and kind == "review.result" and verdict["verdict"] == "pass":
        state = calculate(ledger, verdict["step"])
        if state.status != "clear":
            problem = "redesign-open", f"step {verdict['step']} is held for {state.status}"
        elif state.released >= 0:
            stale = stale_problem(ledger, state, verdict, row, release_proof)
            problem = ("stale-design", stale) if stale else None
        elif "filesChanged" in verdict:
            problem = "conflict", f"{UNUSED}: the step has no design clearance"
        elif "design" in verdict:
            problem = "conflict", f"{UNSTATED}: the step has no design clearance"
    if problem is None:
        return None, None
    label, reason = problem
    rejection = {key: verdict.get(key) for key in ("dispatch", "step", "try", "reviewer", "verdict", "points")}
    rejection.update(requestedKind=kind, **{"class": label}, reason=reason)
    link = verdict.get("dispatch")
    if isinstance(link, str):
        if earlier := ledger.outcomes.get(link):
            rejection["priorResult"] = earlier[0]["event"]
        if source := ledger.dispatches.get(link):
            rejection["dispatchEvent"] = source["evidence"]
    return rejection, reason


def with_branch(records, record, events, rid, step):
    """the records, and where the step's own branch stands when `record` is the design clearance"""
    # every launch of a helper loads this file, and no bytecode is kept: only a clearance pays for these
    from step_branch import at_clearance
    from step_vcs import Vcs
    ledger = Reviews(events + [record], rid)
    if calculate(ledger, step).release_event == record["id"]:
        if line := at_clearance(Vcs(), ledger, step, record):
            records.append(ancillary(record, "step.branch", "step", line))
    return records


def review_transition(record, events, rid, step, dispatch, before):
    ledger = Reviews(events + [record], rid)
    after = ledger.effective
    records = [record]
    state = calculate(ledger, step)
    known = {frozenset(fields(event.get("step")).get("reviews") or ()) for event in ledger.events
             if event["kind"] == "step.redesign"}
    for transition in state.transitions:
        if frozenset(transition["reviews"]) not in known:
            if transition.get("cause") == "design":
                print(f"step {step}: {transition['fails']} design reviews in a row did not pass "
                      f"(run {transition['ordinal']} this round); recorded only, nothing is held", file=sys.stderr)
            else:
                print(f"step {step} redesign {transition['ordinal']}: {transition['hold']} decision required",
                      file=sys.stderr)
            records.append(ancillary(record, "step.redesign", "step", transition))
    prior_ids = {event.get("id") for event in before}
    for event in after:
        result = fields(event.get("review"))
        if (event.get("kind") == "review.result" and event.get("id") not in prior_ids
                and result.get("dispatch") == dispatch and result.get("step") == step):
            if event.get("id") in state.accepted_failures:
                planned = steps(ledger.events, rid).get((rid, step))
                if planned and planned["state"] == "done":
                    records.append(ancillary(record, "step.reopen", "step",
                                             {"id": step, "review": event["id"], "try": result["try"]}))
            return records, 0, (rid, step, result["try"], event["id"])
    return records, 0, None


def checked_hook(record, path, origin):
    record["rotationId"] = origin
    events = read_events(path)
    active = current_round()
    observed = observed_round(events, active)
    if record["kind"] == "review.rejected":
        record["reviewRejection"]["observedRound"] = observed
        return [record], 0, None
    check = fields(record.get("check"))
    if active == origin and not round_end(events, origin):
        if record["kind"] in CHECK_KINDS and check.get("step") and check.get("agentId"):
            records, rc, receipt = review_transition(record, events, origin, check["step"], check.get("dispatch"),
                                                     Reviews(events, origin).effective)
            return with_branch(records, record, events, origin, check["step"]), rc, receipt
        return [record], 0, None
    rejected = {"class": "late-end", "requestedKind": record["kind"], "observedRound": observed,
                "dispatch": check.get("dispatch") or fields(record.get("dispatch")).get("id"),
                "reviewer": check.get("agentId") or fields(record.get("agent")).get("id"),
                "reason": "reviewer hook tried to append after the dispatch's rotation closed"}
    return [ancillary(record, "review.rejected", "reviewRejection", rejected, reuse_id=True)], 0, None


def checked_records(record, path, rid):
    record["rotationId"] = rid or None
    release_proof = record.pop("reviewBasis", None)
    events = read_events(path)
    active = current_round()
    observed = observed_round(events, active)
    if not rid or active != rid or round_end(events, rid):
        value = evidence_fields(record)
        rejection = {k: value.get(k) for k in ("dispatch", "step", "try", "reviewer", "verdict", "points")}
        problem = "review round closed or changed before the event could be recorded"
        rejection.update(requestedKind=record["kind"], **{"class": "round-changed"}, reason=problem)
        if observed != rid:
            rejection["observedRound"] = observed
    else:
        ledger = Reviews(events, rid)
        rejection, problem = check_submission(record["kind"], record, ledger, release_proof)
        if rejection and rejection["class"] == "unlinkable":
            return [ancillary(record, "review.unlinked", "reviewUnlinked", rejection, reuse_id=True)], 4, None
    if problem:
        rejection = rejection or {"requestedKind": record["kind"], "class": "conflict",
                                  "reason": problem, **evidence_fields(record)}
        origin = originating_round(events, rejection.get("dispatch"))
        if origin and origin != rid:
            rejection.update(observedRound=observed, **{"class": "round-changed"})
            rejection["reason"] = problem = "review dispatch belongs to a previous rotation in this lane"
            record["rotationId"] = origin
        print(f"event.sh: {problem}", file=sys.stderr)
        return [ancillary(record, "review.rejected", "reviewRejection", rejection, reuse_id=True)], 3, None
    if record["kind"] in KINDS:
        key, _ = KINDS[record["kind"]]
        verdict = record[key]
        kind = record["kind"]
        verdict["ordinal"] = 1 + sum(1 for event in ledger.events if event["kind"] == kind
                                    and fields(event.get(key)).get("step") == verdict["step"])
        verdict["type"] = "code" if key == "review" else "design"
        if key == "design":
            plan = steps(ledger.events, rid).get((rid, verdict["step"]), {})
            verdict.setdefault("planVersion", plan.get("planVersion"))
    if record["kind"] == "agent.start":
        # a Codex reviewer has no agent.dispatch: its registration carries the kernel's count of the step's tries
        registration = fields(fields(record.get("agent")).get("review"))
        row = ledger.dispatches.get(registration.get("dispatch"))
        if registration.get("family") == "codex" and not (row and row["via"] == "helper"):
            registration.update(tries(ledger.events, rid, registration.get("type"), registration.get("step"),
                                      registration.get("attempt")))
    if record["kind"] == "review.result":
        review = record["review"]
        if note := wording_note(review):
            print(note, file=sys.stderr)
        return review_transition(record, events, rid, review["step"], review["dispatch"], ledger.effective)
    if record["kind"] == "design.review":
        design = record["design"]
        records, rc, receipt = [record], 0, None
        if design_review_limit():
            records, rc, receipt = review_transition(record, events, rid, design["step"], design.get("dispatch"),
                                                     ledger.effective)
        return with_branch(records, record, events, rid, design["step"]), rc, receipt
    return [record], 0, None
