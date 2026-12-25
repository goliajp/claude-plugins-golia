"""Fold effective review evidence into the current state of one step."""

from __future__ import annotations

import os
from dataclasses import dataclass, field

from dispatch_audit import CHECK_KINDS
from review_accounting import Reviews
from review_files import recorded
from review_identity import fields
from review_wording import wording_only
from step_lib import steps


@dataclass
class Rework:
    status: str = "clear"
    count: int = 0
    entered: int = -1
    released: int = -1
    release_event: str | None = None
    failures: list = field(default_factory=list)
    accepted_failures: set = field(default_factory=set)
    passes: set = field(default_factory=set)
    content_passes: dict = field(default_factory=dict)  # commit id: {event id: pass that names review.files}
    earlier_shas: set = field(default_factory=set)
    pass_events: set = field(default_factory=set)
    transitions: list = field(default_factory=list)
    design_failures: list = field(default_factory=list)
    ruled: int = -1
    wording: dict | None = None  # the last code review, with its event id, when all its findings are about wording
    unrecorded: list = field(default_factory=list)  # earlier reviews of wording that a later one took the place of
    reworded: str | None = None  # the commit whose changes answer it (step.reword)
    open_code: dict = field(default_factory=dict)  # commit id: the last review with a finding of code no pass answers
    same_code: dict = field(default_factory=dict)  # reworded commit: the first one reviewed with the same code

    def code_fail(self, sha):
        """the review whose finding of code still stands on this commit, or on the reviewed one it was recorded for"""
        return self.open_code.get(self.same_code.get(sha, sha))

    def release(self, at):
        self.status = "clear"
        self.released = at
        self.failures.clear()
        self.clear_passes()
        self.pass_events.clear()

    def clear_passes(self):
        self.passes.clear()
        self.content_passes.clear()
        self.wording = self.reworded = None
        self.unrecorded.clear()


def design_review_limit():
    v = os.environ.get("ROTATION_DESIGN_REVIEW_LIMIT") or "0"
    return int(v) if v.isascii() and v.isdigit() else 0


def effective_order(ledger):
    indexes = {id(event): i for i, event in enumerate(ledger.events)}
    by_id = {event.get("id"): i for i, event in enumerate(ledger.events) if event.get("id")}
    checks = {}
    for i, event in enumerate(ledger.events):
        if event["kind"] in CHECK_KINDS and id(event) in ledger.valid_checks:
            check = event["check"]
            checks.setdefault((check["dispatch"], check["agentId"]), i)
    ordered = []
    # a design verdict kept out of effective only by a higher rev still counts towards the design review limit
    extra = ledger.superseded_designs if design_review_limit() else []
    for event, counted_only in [(e, False) for e in ledger.effective] + [(e, True) for e in extra]:
        at = indexes[id(event)]
        body = event["review"] if event["kind"] == "review.result" else event["design"]
        row = ledger.dispatches.get(body.get("dispatch"))
        launch = by_id.get(row["evidence"], at) if row else at
        confirmation = checks.get((body.get("dispatch"), body.get("reviewer")), at)
        ordered.append((max(at, confirmation), at, launch, event, counted_only))
    return sorted(ordered)


def count_design(state, kind, body, ident, launch, at, step, limit):
    """only records: a run of design review failures never changes the step's status"""
    if kind == "step.ruling":
        state.ruled = at
        state.design_failures.clear()
    elif kind in ("review.result", "design.review") and body.get("verdict") == "pass":
        state.design_failures.clear()
    elif (kind == "design.review" and body.get("verdict") == "fail"
          and state.status not in ("manager-hold", "closed") and launch > state.ruled):
        state.design_failures.append(ident)
        if len(state.design_failures) == limit:
            ordinal = 1 + sum(1 for t in state.transitions if t.get("cause") == "design")
            state.transitions.append({"id": step, "schema": 3, "cause": "design", "hold": "observe",
                                      "ordinal": ordinal, "fails": limit, "reviews": list(state.design_failures)})


def replaced_count(ledger, source, at, ordered):
    """how often the step a new one takes the place of (step.add --from) had been returned to design by then; a split
    is the manager's own and starts anew"""
    if any(e["kind"] == "step.ruling" and e["step"].get("id") == source and e["step"].get("action") == "split"
           for e in ledger.events[:at]):
        return 0
    return calculate(ledger, source, ordered, before=at).count


def calculate(ledger, step, ordered=None, before=None):
    """the state of `step`; with `before`, as the events up to that index leave it"""
    limit = design_review_limit()
    events = ledger.events
    plan_version = None
    state = Rework()
    relevant = []
    for active, submitted, launched, event, counted_only in ordered if ordered is not None else effective_order(ledger):
        body = fields(event.get("review") or event.get("design"))
        if body.get("step") == step:
            relevant.append((active, submitted, launched, event, counted_only))
    relevant.extend((i, i, i, e, False) for i, e in enumerate(events)
                    if e["kind"] in ("step.add", "step.carry", "step.replan", "step.ruling", "step.reword")
                    and fields(e.get("step")).get("id") == step)
    for at, submitted, launch, event, counted_only in sorted(relevant):
        if before is not None and at >= before:
            break
        kind = event["kind"]
        body = fields(event.get("review") or event.get("design") or event.get("step"))
        if limit:
            count_design(state, kind, body, event.get("id") or f"line-{submitted + 1}", launch, at, step, limit)
        if counted_only:
            continue
        if kind == "step.carry":
            plan_version = body.get("planVersion")
            state.status, state.entered = "manager-hold", at
            state.count = body["ordinal"]
            state.failures = list(body["reviews"])
        elif kind == "step.add":
            plan_version = body.get("planVersion")
            if body.get("from"):
                state.status, state.entered = "design-required", at
                state.count = replaced_count(ledger, body["from"], at, ordered)
        elif kind == "step.replan":
            plan_version = body.get("to")
        elif kind == "step.ruling":
            state.entered = at
            state.status = "design-required" if body["action"] == "change-plan" else "closed"
            state.clear_passes()
        elif kind == "step.reword":
            if state.wording and body.get("review") == state.wording["id"]:
                state.reworded = body["sha"]
                state.unrecorded.clear()
                state.same_code[body["sha"]] = state.same_code.get(state.wording["sha"], state.wording["sha"])
        elif kind == "design.review":
            if (body.get("verdict") == "pass" and state.status in ("redesign", "design-required")
                    and launch > state.entered
                    and ("planVersion" not in body or body["planVersion"] == plan_version)):
                state.release(at)
                state.release_event = events[at].get("id")
                state.earlier_shas = {fields(prior.get("review") or prior.get("step")).get("sha")
                                      for prior in events[:at + 1]
                                      if fields(prior.get("review")).get("step") == step
                                      or fields(prior.get("step")).get("id") == step}
                state.earlier_shas.add(event.get("head"))
        elif state.status == "clear" and min(submitted, launch) > state.released:
            if state.wording and not state.reworded:
                state.unrecorded.append(state.wording)
            state.wording = state.reworded = None
            if body.get("verdict") == "pass":
                state.unrecorded.clear()
                fresh = body.get("dispatch") and body.get("sha") and body["sha"] not in state.earlier_shas
                # review.design: the review judged a commit from before the clearance against the cleared design
                if fresh or state.release_event and state.release_event in (body.get("contentBasis"), body.get("design")):
                    if recorded(body):
                        state.content_passes.setdefault(body["sha"], {})[event.get("id")] = body
                    else:
                        state.passes.add(body["sha"])
                    state.pass_events.add(event.get("id"))
                    state.open_code.pop(state.same_code.get(body["sha"], body["sha"]), None)
            elif wording_only(body) and event.get("id"):
                state.accepted_failures.add(event["id"])
                state.wording = dict(body, id=event["id"])
            elif body.get("verdict") == "fail":
                state.failures.append(event.get("id") or f"line-{submitted + 1}")
                state.accepted_failures.add(event.get("id"))
                state.open_code[state.same_code.get(body.get("sha"), body.get("sha"))] = body | {"id": state.failures[-1]}
                if len(state.failures) == 2:
                    state.count += 1
                    state.entered = at
                    state.status = "redesign" if state.count == 1 else "manager-hold"
                    state.clear_passes()
                    state.transitions.append({"id": step, "schema": 2, "ordinal": state.count,
                                              "fails": 2, "reviews": list(state.failures),
                                              "hold": "design" if state.count == 1 else "manager"})
    return state


def manager_holds(events, rid):
    ledger = Reviews(events, rid)
    ordered = effective_order(ledger)
    planned = steps(ledger.events, rid)
    subjects = dict.fromkeys(ident for _, ident in planned)
    subjects.update((e.get("review", {}).get("step"), None) for e in ledger.effective
                    if e["kind"] == "review.result")
    result = []
    for ident in subjects:
        if ident and (state := calculate(ledger, ident, ordered)).status == "manager-hold":
            plan = planned.get((rid, ident), {})
            result.append({"id": ident, "ordinal": state.count, "reviews": state.failures,
                           "planVersion": plan.get("planVersion"), "text": plan.get("text") or ident,
                           "plan": plan.get("plan"), "class": plan.get("class"), "tries": plan.get("tries", [])})
    return result
