"""Review identity and the agent named by a lifecycle record."""

KINDS = {"review.result": ("review", "reviewer"), "design.review": ("design", "reviewer-plan")}
TYPES = {"reviewer", "reviewer-plan"}


def fields(value):
    return value if isinstance(value, dict) else {}


def reviewer_type(doc):
    value = doc.get("type") or str(doc.get("subagentType") or "").removeprefix("rotation:")
    return value if value in TYPES else None


def attempt_number(value):
    return type(value) is int and value > 0


def subject(doc, role):
    return role, doc.get("step"), doc.get("attempt")


def witnessed(row):
    """whether the kernel itself records who answered the dispatch: the SubagentStop hook for a Claude subagent,
    `hardev agent wait` for a helper of either family. A Codex child has only its own registration"""
    return row["family"] == "claude" or row["via"] == "helper"


def helper_verdict_problem(row, event):
    """why a verdict on a helper's dispatch does not count: only `hardev agent wait` records one, from the helper's
    result, so nobody can answer in its place"""
    if row and row["via"] == "helper" and fields(event.get("hook")).get("event") != "HelperStop":
        return "the verdict of a helper is recorded only by hardev agent wait, from its result"
    return None


def trusted_reviewers(row):
    return row["observed"] if witnessed(row) else row["declared"]


def eligible_reviewers(row):
    return trusted_reviewers(row) or row["declared"]


def lifecycle_ids(events):
    starts = {}
    for event in events:
        kind = event.get("kind")
        if kind not in ("agent.start", "agent.stop", "agent.end"):
            yield event, None
            continue
        agent = fields(event.get("agent"))
        aid, name = agent.get("id"), agent.get("name")
        if kind == "agent.start" and aid:
            starts[aid] = name
        elif kind == "agent.end":
            # A name-only end belongs to the uniquely live registration at that event.
            if not aid and name:
                candidates = [actor for actor, registered in starts.items() if registered == name]
                aid = candidates[0] if len(candidates) == 1 else None
            starts.pop(aid, None)
        yield event, aid
