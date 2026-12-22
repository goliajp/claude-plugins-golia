"""Review subjects, dispatcher identities and close evidence for one rotation."""

from collections import defaultdict

from dispatch_audit import CHECK_KINDS
from dispatch_step import registration_problem as step_problem
from review_identity import (KINDS, TYPES, attempt_number, eligible_reviewers, fields, helper_verdict_problem, lifecycle_ids,
                             reviewer_type, subject, trusted_reviewers, witnessed)
from review_results import legacy_mismatch, matching_legacy

# the hook.event of an agent.end the kernel wrote from what it saw, not from what an agent declared
KERNEL_ENDS = ("SubagentStop", "HelperStop")


class Reviews:
    def __init__(self, events, rid):
        self.events = [e for e in events if isinstance(e, dict) and rid and e.get("rotationId") == rid]
        self.log = events
        self.rid = rid
        self.past_generations = {fields(fields(e.get("agent")).get("review")).get("dispatch")
                                 for e in events if isinstance(e, dict) and e.get("kind") == "agent.start"
                                 and e.get("rotationId") != rid
                                 and fields(fields(e.get("agent")).get("review")).get("family") == "codex"}
        self.dispatches = {}
        self.revs = {}  # the highest rev of each work dispatched in the round
        self.names = defaultdict(set)
        self.declared = {}
        self.trusted = {}
        self.valid_checks = set()
        self.rejections = [dict(rejection, event=e.get("id"), originRound=e.get("rotationId"))
                           for e in events if isinstance(e, dict) and rid and e.get("kind") == "review.rejected"
                           for rejection in [fields(e.get("reviewRejection"))]
                           if rid in (e.get("rotationId"), rejection.get("observedRound"))]
        self.unlinked = defaultdict(list)
        for event in self.events:
            kind = event.get("kind")
            if kind == "agent.dispatch":
                self.add_dispatch(event)
            elif kind == "agent.start":
                self.add_registration(event)
            elif kind in CHECK_KINDS:
                self.add_check(event)
            elif kind == "review.unlinked":
                result = fields(event.get("reviewUnlinked"))
                self.unlinked[result.get("dispatch")].append(dict(result, event=event.get("id")))
        self.outcomes = defaultdict(list)
        self.effective = []
        self.superseded_designs = []  # first, trusted design verdicts kept out of effective only by a higher rev
        self.legacy_results = []
        self.unmatched = []
        self.attach_states()
        self.add_outcomes()

    def add_dispatch(self, event):
        d = fields(event.get("dispatch"))
        role = reviewer_type(d)
        if d.get("decision") == "allow" and d.get("work") and isinstance(d.get("rev"), int):
            self.revs[d["work"]] = max(self.revs.get(d["work"], 0), d["rev"])
        if role and d.get("decision") == "allow" and d.get("id"):
            row = self.new_dispatch(d["id"], subject(d, role), d.get("family") or "claude", event.get("id"), d.get("via"))
            row.setdefault("work", (d.get("work"), d.get("rev")))

    def superseded(self, ident):
        """a verdict for a rev below the work's latest no longer counts"""
        work, rev = self.dispatches[ident].get("work") or (None, None)
        return isinstance(rev, int) and rev < self.revs.get(work, rev)

    def new_dispatch(self, ident, target, family, evidence, via=None):
        if ident in self.dispatches:
            self.dispatches[ident]["conflicts"].append(evidence)
        else:
            self.dispatches[ident] = {"subject": target, "family": family, "via": via, "evidence": evidence,
                                      "declared": set(), "observed": set(), "state": "unresolved",
                                      "conflicts": [], "declarationConflicts": [], "checks": [],
                                      "declaredEnds": [],
                                      "linkable": bool(target[1] and attempt_number(target[2]))}
        return self.dispatches[ident]

    def trust(self, row, ident, aid, evidence):
        previous = self.trusted.setdefault(aid, ident)
        if previous != ident:
            row["conflicts"].append(evidence)
            self.dispatches[previous]["conflicts"].append(evidence)

    def add_registration(self, event):
        a = fields(event.get("agent"))
        registration = fields(a.get("review"))
        ident, family = registration.get("dispatch"), registration.get("family")
        role = registration.get("type")
        aid = a.get("id")
        if a.get("name") and aid:
            self.names[a["name"]].add(aid)
        if role not in TYPES or not ident or not aid or family not in {"claude", "codex"}:
            return
        target = subject(registration, role)
        row = self.dispatches.get(ident)
        declares = family == "codex" and not (row and row["via"] == "helper")
        if declares:
            row = self.new_dispatch(ident, target, family, event.get("id"))
        if row is None:
            return
        if row["subject"] != target or row["family"] != family:
            key = "conflicts" if declares else "declarationConflicts"
            row[key].append(event.get("id"))
            return
        previous = self.declared.setdefault(aid, ident)
        if declares:
            if previous != ident and witnessed(self.dispatches[previous]):
                self.dispatches[previous]["declarationConflicts"].append(event.get("id"))
            self.trust(row, ident, aid, event.get("id"))
        elif previous != ident or row["declared"] - {aid}:
            row["declarationConflicts"].append(event.get("id"))
        row["declared"].add(aid)

    def add_check(self, event):
        c = fields(event.get("check"))
        row = self.dispatches.get(c.get("dispatch"))
        aid = c.get("agentId")
        if not row:
            return
        row["checks"].append({"event": event.get("id"), "kind": event["kind"], "reason": c.get("reason")})
        if not aid or c.get("reason") == "no stop matched":
            return
        target = (reviewer_type(c), c.get("step"), c.get("attempt"))
        if not witnessed(row) or target != row["subject"]:
            row["conflicts"].append(event.get("id"))
            return
        if row["observed"] - {aid}:
            row["conflicts"].append(event.get("id"))
        if row["declared"] - {aid}:
            row["declarationConflicts"].append(event.get("id"))
        if (claimed := self.declared.get(aid)) and claimed != c["dispatch"]:
            prior = self.dispatches[claimed]
            if witnessed(prior):
                prior["declarationConflicts"].append(event.get("id"))
        row["observed"].add(aid)
        self.trust(row, c["dispatch"], aid, event.get("id"))
        self.valid_checks.add(id(event))

    def attach_states(self):
        for event, aid in lifecycle_ids(self.events):
            kind = event.get("kind")
            a, c = fields(event.get("agent")), fields(event.get("check"))
            if kind in CHECK_KINDS:
                row = self.dispatches.get(c.get("dispatch"))
                if row and id(event) in self.valid_checks and not row["conflicts"] and row["state"] not in ("paused", "abandoned"):
                    row["state"] = "completed"
            elif kind in ("agent.start", "agent.end", "agent.stop"):
                ident = fields(event.get("dispatch")).get("id") or fields(a.get("review")).get("dispatch")
                row = self.dispatches.get(ident or self.trusted.get(aid) or self.declared.get(aid))
                if not ident and (kind == "agent.start" or (row and not witnessed(row))):
                    continue
                if (row and row["via"] == "helper" and a.get("status") in ("abandoned", "fail")
                        and fields(event.get("hook")).get("event") == "HelperStop"):
                    # neither has a check to name its reviewer. a failed one is a review that ended without a result
                    row["state"] = "abandoned" if a["status"] == "abandoned" else "completed"
                    continue
                if row and aid in eligible_reviewers(row) and row["state"] != "abandoned":
                    if kind == "agent.end" and witnessed(row) and a.get("status") != "abandoned":
                        if fields(event.get("hook")).get("event") not in KERNEL_ENDS:
                            row["declaredEnds"].append({"event": event.get("id"), "status": a.get("status")})
                            continue
                        if aid not in trusted_reviewers(row) or row["conflicts"]:
                            continue
                    state = {"agent.start": "running", "agent.end": "completed", "agent.stop": "paused"}[kind]
                    row["state"] = "abandoned" if kind == "agent.end" and a.get("status") == "abandoned" else state

    def registration_problem(self, agent):
        r = fields(agent.get("review"))
        role, family = r.get("type"), r.get("family")
        ident = r.get("dispatch")
        if (not self.rid or role not in TYPES or family not in {"claude", "codex"}
                or agent.get("role") != "reviewer" or not agent.get("id") or not ident
                or not r.get("step") or not attempt_number(r.get("attempt"))):
            return "review registration needs a current round, agent.id, role reviewer, review.type, family, dispatch, step and attempt"
        if why := step_problem(r["step"]):
            return why
        row = self.dispatches.get(ident)
        aid = agent["id"]
        helper = bool(row) and row["via"] == "helper"
        previous = self.trusted.get(aid) or (self.declared.get(aid) if family == "claude" or helper else None)
        if previous and previous != ident:
            return "this actual reviewer id is already bound to a different dispatch in the round"
        if row and not row["linkable"]:
            return "review dispatch description must begin with <step>#<try>"
        if family == "codex" and not helper:
            if row or ident in self.past_generations:
                return "review generation is already registered; use a new id for a different generation"
        elif not row or row["family"] != family or row["subject"] != subject(r, role) or row["conflicts"]:
            return "review registration does not match an allowed dispatch in this round"
        elif eligible_reviewers(row) - {aid}:
            return "review dispatch is already bound to a different agent"
        return None

    def end_problem(self, agent):
        ident = fields(agent.get("review")).get("dispatch")
        row = self.dispatches.get(ident)
        if not row or eligible_reviewers(row) != {agent.get("id")}:
            return "review completion does not match the current round's registered agent and generation"
        return None

    def candidate_ids(self, reviewer):
        return {reviewer} | self.names.get(reviewer, set())

    def linked_problem(self, verdict, role):
        ident, aid = verdict.get("dispatch"), verdict.get("reviewer")
        row = self.dispatches.get(ident)
        if not row:
            return "no matching review dispatch in this round"
        if not row["linkable"]:
            return "review dispatch description must begin with <step>#<try>"
        if row["subject"] != (role, verdict.get("step"), verdict.get("try")):
            return "review role, step or try differs from the dispatch"
        if eligible_reviewers(row) != {aid} or row["conflicts"] or self.trusted.get(aid, ident) != ident:
            return "reviewer id is unbound or conflicts with dispatch evidence"
        return None

    def add_outcomes(self):
        for index, event in enumerate(self.events):
            shape = KINDS.get(event.get("kind"))
            if not shape:
                continue
            key, role = shape
            verdict = fields(event.get(key))
            if not verdict:
                self.unmatched.append({"event": event.get("id"), "kind": event["kind"],
                                       "reason": "empty review body"})
                continue
            if not verdict.get("dispatch"):
                prior = self.events[:index]
                original_issue = legacy_mismatch(verdict, role, prior)
                audit_issue = legacy_mismatch(verdict, role, prior, self.events)
                detail = {"event": event.get("id"), "kind": event["kind"], "step": verdict.get("step"),
                          "try": verdict.get("try"), "reviewer": verdict.get("reviewer"), "subject": verdict.get("subject"),
                          "reason": audit_issue or "no immutable dispatch link"}
                (self.unmatched if audit_issue else self.legacy_results).append(detail)
                if not original_issue:
                    self.effective.append(event)
                continue
            issue = (self.linked_problem(verdict, role)
                     or helper_verdict_problem(self.dispatches.get(verdict["dispatch"]), event))
            if legacy := matching_legacy(self, event["kind"], verdict):
                issue = f"legacy result {legacy.get('id')} already applies to this reviewer, step and try"
            if issue:
                self.unmatched.append({"event": event.get("id"), "dispatch": verdict["dispatch"],
                                       "reviewer": verdict.get("reviewer"), "verdict": verdict.get("verdict"), "reason": issue})
                continue
            ident = verdict["dispatch"]
            trusted = verdict.get("reviewer") in trusted_reviewers(self.dispatches[ident])
            self.outcomes[ident].append({"event": event.get("id"), "verdict": verdict.get("verdict"),
                                         "points": verdict.get("points"), "sha": verdict.get("sha"),
                                         "ordinal": verdict.get("ordinal"), "type": verdict.get("type"),
                                         "authority": "confirmed" if trusted else "pending"})
            if trusted and len(self.outcomes[ident]) == 1:
                if not self.superseded(ident):
                    self.effective.append(event)
                elif event["kind"] == "design.review":
                    self.superseded_designs.append(event)

    def report(self):
        from review_report import evidence
        return evidence(self)
