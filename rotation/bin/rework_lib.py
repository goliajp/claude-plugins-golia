"""Fold effective review evidence into the current state of one step."""

from __future__ import annotations

from dataclasses import dataclass, field

from dispatch_audit import CHECK_KINDS
from review_accounting import Reviews
from review_identity import fields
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
    earlier_shas: set = field(default_factory=set)
    pass_events: set = field(default_factory=set)
    transitions: list = field(default_factory=list)

    def release(self, at):
        self.status = "clear"
        self.released = at
        self.failures.clear()
        self.passes.clear()
        self.pass_events.clear()


def effective_order(ledger):
    indexes = {id(event): i for i, event in enumerate(ledger.events)}
    by_id = {event.get("id"): i for i, event in enumerate(ledger.events) if event.get("id")}
    checks = {}
    for i, event in enumerate(ledger.events):
        if event["kind"] in CHECK_KINDS and id(event) in ledger.valid_checks:
            check = event["check"]
            checks.setdefault((check["dispatch"], check["agentId"]), i)
    ordered = []
    for event in ledger.effective:
        at = indexes[id(event)]
        body = event["review"] if event["kind"] == "review.result" else event["design"]
        row = ledger.dispatches.get(body.get("dispatch"))
        launch = by_id.get(row["evidence"], at) if row else at
        confirmation = checks.get((body.get("dispatch"), body.get("reviewer")), at)
        ordered.append((max(at, confirmation), at, launch, event))
    return sorted(ordered)


def calculate(ledger, step, ordered=None):
    events = ledger.events
    plan_version = None
    state = Rework()
    relevant = []
    for active, submitted, launched, event in ordered if ordered is not None else effective_order(ledger):
        body = fields(event.get("review") or event.get("design"))
        if body.get("step") == step:
            relevant.append((active, submitted, launched, event))
    relevant.extend((i, i, i, e) for i, e in enumerate(events)
                    if e["kind"] in ("step.add", "step.carry", "step.replan", "step.ruling")
                    and fields(e.get("step")).get("id") == step)
    for at, submitted, launch, event in sorted(relevant):
        kind = event["kind"]
        body = fields(event.get("review") or event.get("design") or event.get("step"))
        if kind == "step.carry":
            plan_version = body.get("planVersion")
            state.status, state.entered = "manager-hold", at
            state.count = body["ordinal"]
            state.failures = list(body["reviews"])
        elif kind == "step.add":
            plan_version = body.get("planVersion")
            if body.get("from"):
                state.status, state.entered = "design-required", at
        elif kind == "step.replan":
            plan_version = body.get("to")
        elif kind == "step.ruling":
            state.entered = at
            state.status = "design-required" if body["action"] == "change-plan" else "closed"
            state.passes.clear()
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
            if body.get("verdict") == "pass":
                if body.get("dispatch") and body.get("sha") and body["sha"] not in state.earlier_shas:
                    state.passes.add(body["sha"])
                    state.pass_events.add(event.get("id"))
            elif body.get("verdict") == "fail":
                state.failures.append(event.get("id") or f"line-{submitted + 1}")
                state.accepted_failures.add(event.get("id"))
                if len(state.failures) == 2:
                    state.count += 1
                    state.entered = at
                    state.status = "redesign" if state.count == 1 else "manager-hold"
                    state.passes.clear()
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
