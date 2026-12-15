"""Validation for review result submissions and historical outcomes."""

from dispatch_audit import CHECK_KINDS
from review_identity import KINDS, attempt_number, fields, reviewer_type, trusted_reviewers


def matching_legacy(ledger, kind, verdict):
    key, _ = KINDS[kind]
    for event in ledger.effective:
        old = fields(event.get(key))
        who = old.get("reviewer")
        if (event.get("kind") == kind and not old.get("dispatch")
                and (old.get("step"), old.get("try")) == (verdict.get("step"), verdict.get("try"))
                and (who == verdict["reviewer"] or ledger.names.get(who) == {verdict["reviewer"]})):
            return event
    return None


def legacy_mismatch(verdict, role, prior, observations=None):
    who = verdict.get("reviewer")
    ids = {who} | {a["id"] for e in prior for a in [fields(e.get("agent"))]
                   if e.get("kind") == "agent.start" and a.get("id") and a.get("name") == who}
    ids.discard(None)
    typed = set()
    for event in observations if observations is not None else prior:
        check = fields(event.get("check"))
        agent = fields(event.get("agent"))
        if (event.get("kind") in CHECK_KINDS and check.get("agentId") in ids
                and check.get("step") in (None, verdict.get("step"))
                and check.get("attempt") in (None, verdict.get("try"))):
            typ = reviewer_type(check)
            if typ:
                typed.add(typ)
            elif check.get("type") or check.get("subagentType"):
                typed.add("other")
        if event.get("kind") == "agent.start" and agent.get("id") in ids:
            registered = fields(agent.get("review")).get("type")
            if registered or agent.get("role") != "reviewer":
                typed.add(registered or "other")
    if typed and typed != {role}:
        return "explicit reviewer role conflicts with the result kind"
    return None


def result_problem(ledger, kind, verdict):
    _, role = KINDS[kind]
    names = (verdict.get("step"), verdict.get("reviewer"))
    if verdict.get("verdict") not in ("pass", "fail") or not all(isinstance(x, str) and x for x in names):
        return "invalid", "review result needs an explicit pass/fail, step and reviewer"
    if (kind == "review.result" or verdict.get("dispatch")) and not attempt_number(verdict.get("try")):
        return "invalid", "review result needs try=int:<positive try number>"
    if kind == "review.result" and type(verdict.get("points")) is not int:
        return "invalid", "review.result needs review.points=int:<n>"
    if kind == "review.result" and any(
        fields(event.get("check")).get("agentId") in ledger.candidate_ids(verdict["reviewer"])
        and fields(event.get("check")).get("step") == verdict["step"]
        and reviewer_type(fields(event["check"])) is None
        for event in ledger.events if event.get("kind") in CHECK_KINDS
    ):
        return "conflict", "a step is not reviewed by its own implementer"
    if "dispatch" in verdict:
        if not isinstance(verdict["dispatch"], str) or not verdict["dispatch"]:
            return "invalid", "review dispatch id must be a nonempty string"
        row = ledger.dispatches.get(verdict["dispatch"])
        if (row and not row["linkable"] and trusted_reviewers(row) == {verdict["reviewer"]} and not row["conflicts"]
                and row["subject"][0] == role and row["subject"][1] in (None, verdict["step"])
                and row["subject"][2] in (None, verdict.get("try"))):
            earlier = ledger.unlinked[verdict["dispatch"]]
            if earlier:
                keys = ("verdict", "points", "step", "try")
                same = all(earlier[0].get(key) == verdict.get(key) for key in keys)
                return ("duplicate" if same else "conflict"), "an unlinked result is already recorded for this dispatch"
            return "unlinkable", "received an explicit verdict without a dispatch step/try; it is advisory only"
        issue = ledger.linked_problem(verdict, role)
        if issue:
            return "conflict", issue
        if previous := matching_legacy(ledger, kind, verdict):
            old = previous[KINDS[kind][0]]
            same = (old.get("verdict"), old.get("points")) == (verdict["verdict"], verdict.get("points"))
            return ("duplicate" if same else "conflict"), f"legacy review result {previous.get('id')} already records this reviewer, step and try"
        earlier = ledger.outcomes.get(verdict["dispatch"], [])
        if earlier:
            if (earlier[0]["verdict"], earlier[0]["points"]) == (verdict["verdict"], verdict.get("points")):
                return "duplicate", "review result is already recorded for this dispatch"
            return "conflict", "review result contradicts the first result for this dispatch"
        return None
    issue = legacy_mismatch(verdict, role, ledger.events)
    if issue:
        return "conflict", issue
    return "unmatched", "no matching reviewer registration and dispatch for this new result"
