"""Check and commit one review submission while the event log is locked."""

import json
import os
import secrets
import sys
from pathlib import Path

from dispatch_audit import CHECK_KINDS, read_events
from dispatch_holds import REVIEW_FAILS, redesign_failures
from review_accounting import Reviews
from review_identity import KINDS, eligible_reviewers, fields
from review_lifecycle import originating_round
from review_results import result_problem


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


def check_submission(kind, doc, ledger):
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
    problem = result_problem(ledger, kind, verdict)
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


def review_transition(record, events, rid, step, dispatch, before):
    after = Reviews(events + [record], rid).effective
    records = [record]
    failures = redesign_failures(after, step)
    if len(failures) >= REVIEW_FAILS > len(redesign_failures(before, step)):
        print(f"step {step} failed review twice this round: back to design (step.redesign); "
              "no worker for it until a design.review pass", file=sys.stderr)
        records.append(ancillary(record, "step.redesign", "step",
                                 {"id": step, "fails": REVIEW_FAILS, "reviews": failures[:REVIEW_FAILS]}))
    prior_ids = {event.get("id") for event in before}
    for event in after:
        result = fields(event.get("review"))
        if (event.get("kind") == "review.result" and event.get("id") not in prior_ids
                and result.get("dispatch") == dispatch and result.get("step") == step):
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
            return review_transition(record, events, origin, check["step"], check.get("dispatch"),
                                     Reviews(events, origin).effective)
        return [record], 0, None
    rejected = {"class": "late-end", "requestedKind": record["kind"], "observedRound": observed,
                "dispatch": check.get("dispatch") or fields(record.get("dispatch")).get("id"),
                "reviewer": check.get("agentId") or fields(record.get("agent")).get("id"),
                "reason": "reviewer hook tried to append after the dispatch's rotation closed"}
    return [ancillary(record, "review.rejected", "reviewRejection", rejected, reuse_id=True)], 0, None


def checked_records(record, path, rid):
    record["rotationId"] = rid or None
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
        rejection, problem = check_submission(record["kind"], record, ledger)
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
    if record["kind"] == "review.result":
        review = record["review"]
        return review_transition(record, events, rid, review["step"], review["dispatch"], ledger.effective)
    return [record], 0, None
