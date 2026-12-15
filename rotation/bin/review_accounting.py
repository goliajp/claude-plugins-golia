"""Review subjects, dispatcher identities and close evidence for one rotation."""

from collections import defaultdict

from dispatch_audit import CHECK_KINDS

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


class Reviews:
    def __init__(self, events, rid):
        self.events = [e for e in events if isinstance(e, dict) and rid and e.get("rotationId") == rid]
        self.rid = rid
        self.past_generations = {fields(fields(e.get("agent")).get("review")).get("dispatch")
                                 for e in events if isinstance(e, dict) and e.get("kind") == "agent.start"
                                 and e.get("rotationId") != rid
                                 and fields(fields(e.get("agent")).get("review")).get("family") == "codex"}
        self.dispatches = {}
        self.names = defaultdict(set)
        self.bindings = {}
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
        self.legacy_results = []
        self.unmatched = []
        self.attach_states()
        self.add_outcomes()

    def add_dispatch(self, event):
        d = fields(event.get("dispatch"))
        role = reviewer_type(d)
        if role and d.get("decision") == "allow" and d.get("id"):
            self.new_dispatch(d["id"], subject(d, role), "claude", event.get("id"))

    def new_dispatch(self, ident, target, family, evidence):
        if ident in self.dispatches:
            self.dispatches[ident]["conflicts"].append(evidence)
        else:
            self.dispatches[ident] = {"subject": target, "family": family, "evidence": evidence,
                                      "agents": set(), "state": "unresolved", "conflicts": [], "checks": [],
                                      "linkable": bool(target[1] and attempt_number(target[2]))}
        return self.dispatches[ident]

    def bind(self, row, ident, aid, evidence, observed=False):
        previous = self.bindings.setdefault(aid, ident)
        if previous != ident:
            row["conflicts"].append(evidence)
            if observed:
                self.dispatches[previous]["conflicts"].append(evidence)
            return
        if row["agents"] - {aid}:
            row["conflicts"].append(evidence)
        row["agents"].add(aid)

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
        row = (self.new_dispatch(ident, target, family, event.get("id"))
               if family == "codex" else self.dispatches.get(ident))
        if row is None:
            return
        if row["subject"] != target or row["family"] != family:
            row["conflicts"].append(event.get("id"))
        self.bind(row, ident, aid, event.get("id"))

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
        if row["family"] != "claude" or any(incoming is not None and stored != incoming
                                            for incoming, stored in zip(target, row["subject"])):
            row["conflicts"].append(event.get("id"))
        self.bind(row, c["dispatch"], aid, event.get("id"), observed=True)

    def attach_states(self):
        for event in self.events:
            kind = event.get("kind")
            a, c = fields(event.get("agent")), fields(event.get("check"))
            if kind in CHECK_KINDS:
                row = self.dispatches.get(c.get("dispatch"))
                if row and c.get("agentId") and c.get("reason") != "no stop matched" and row["state"] not in ("paused", "abandoned"):
                    row["state"] = "completed"
            elif kind in ("agent.start", "agent.end", "agent.stop"):
                names = self.names.get(a.get("name"), ())
                aid = a.get("id") or (next(iter(names)) if kind == "agent.end" and len(names) == 1 else None)
                ident = fields(event.get("dispatch")).get("id") or fields(a.get("review")).get("dispatch")
                row = self.dispatches.get(ident or self.bindings.get(aid))
                if not ident and (kind == "agent.start" or (row and row["family"] != "claude")):
                    continue
                if row and aid in row["agents"] and row["state"] != "abandoned":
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
        row = self.dispatches.get(ident)
        if self.bindings.get(agent["id"], ident) != ident:
            return "this actual reviewer id is already bound to a different dispatch in the round"
        if row and not row["linkable"]:
            return "review dispatch description must begin with <step>#<try>"
        if family == "codex":
            if row or ident in self.past_generations:
                return "review generation is already registered; use a new id for a different generation"
        elif not row or row["family"] != "claude" or row["subject"] != subject(r, role) or row["conflicts"]:
            return "review registration does not match an allowed Claude dispatch in this round"
        elif row["agents"] - {agent["id"]}:
            return "review dispatch is already bound to a different agent"
        return None

    def end_problem(self, agent):
        ident = fields(agent.get("review")).get("dispatch")
        row = self.dispatches.get(ident)
        if not row or row["agents"] != {agent.get("id")}:
            return "review completion does not match the current round's registered agent and generation"
        return None

    def candidate_ids(self, reviewer):
        return {reviewer} | self.names.get(reviewer, set())

    def linked_problem(self, verdict, role):
        row = self.dispatches.get(verdict.get("dispatch"))
        if not row:
            return "no matching review dispatch in this round"
        if not row["linkable"]:
            return "review dispatch description must begin with <step>#<try>"
        if row["subject"] != (role, verdict.get("step"), verdict.get("try")):
            return "review role, step or try differs from the dispatch"
        if row["agents"] != {verdict.get("reviewer")} or row["conflicts"]:
            return "reviewer id is unbound or conflicts with dispatch evidence"
        return None

    def matching_legacy(self, kind, verdict):
        key, _ = KINDS[kind]
        for event in self.effective:
            old = fields(event.get(key))
            who = old.get("reviewer")
            if (event.get("kind") == kind and not old.get("dispatch")
                    and (old.get("step"), old.get("try")) == (verdict.get("step"), verdict.get("try"))
                    and (who == verdict["reviewer"] or self.names.get(who) == {verdict["reviewer"]})):
                return event
        return None

    def add_outcomes(self):
        for index, event in enumerate(self.events):
            shape = KINDS.get(event.get("kind"))
            if not shape:
                continue
            key, role = shape
            verdict = fields(event.get(key))
            if not verdict.get("dispatch"):
                prior = self.events[:index]
                original_issue = self.legacy_mismatch(verdict, role, prior)
                audit_issue = self.legacy_mismatch(verdict, role, prior, self.events)
                detail = {"event": event.get("id"), "kind": event["kind"], "step": verdict.get("step"),
                          "try": verdict.get("try"), "reviewer": verdict.get("reviewer"), "subject": verdict.get("subject"),
                          "reason": audit_issue or "no immutable dispatch link"}
                (self.unmatched if audit_issue else self.legacy_results).append(detail)
                if not original_issue:
                    self.effective.append(event)
                continue
            issue = self.linked_problem(verdict, role)
            if legacy := self.matching_legacy(event["kind"], verdict):
                issue = f"legacy result {legacy.get('id')} already applies to this reviewer, step and try"
            if issue:
                self.unmatched.append({"event": event.get("id"), "dispatch": verdict["dispatch"], "reason": issue})
                continue
            ident = verdict["dispatch"]
            self.outcomes[ident].append({"event": event.get("id"), "verdict": verdict.get("verdict"), "points": verdict.get("points")})
            if len(self.outcomes[ident]) == 1:
                self.effective.append(event)

    def legacy_mismatch(self, verdict, role, prior, observations=None):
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

    def result_problem(self, kind, verdict):
        _, role = KINDS[kind]
        names = (verdict.get("step"), verdict.get("reviewer"))
        if verdict.get("verdict") not in ("pass", "fail") or not all(isinstance(x, str) and x for x in names):
            return "invalid", "review result needs an explicit pass/fail, step and reviewer"
        if (kind == "review.result" or verdict.get("dispatch")) and not attempt_number(verdict.get("try")):
            return "invalid", "review result needs try=int:<positive try number>"
        if kind == "review.result" and type(verdict.get("points")) is not int:
            return "invalid", "review.result needs review.points=int:<n>"
        if kind == "review.result" and any(
            fields(event.get("check")).get("agentId") in self.candidate_ids(verdict["reviewer"])
            and fields(event.get("check")).get("step") == verdict["step"]
            and reviewer_type(fields(event["check"])) is None
            for event in self.events if event.get("kind") in CHECK_KINDS
        ):
            return "conflict", "a step is not reviewed by its own implementer"
        if "dispatch" in verdict:
            if not isinstance(verdict["dispatch"], str) or not verdict["dispatch"]:
                return "invalid", "review dispatch id must be a nonempty string"
            row = self.dispatches.get(verdict["dispatch"])
            if (row and not row["linkable"] and row["agents"] == {verdict["reviewer"]} and not row["conflicts"]
                    and row["subject"][0] == role and row["subject"][1] in (None, verdict["step"])
                    and row["subject"][2] in (None, verdict.get("try"))):
                earlier = self.unlinked[verdict["dispatch"]]
                if earlier:
                    keys = ("verdict", "points", "step", "try")
                    same = all(earlier[0].get(key) == verdict.get(key) for key in keys)
                    return ("duplicate" if same else "conflict"), "an unlinked result is already recorded for this dispatch"
                return "unlinkable", "received an explicit verdict without a dispatch step/try; it is advisory only"
            issue = self.linked_problem(verdict, role)
            if issue:
                return "conflict", issue
            if previous := self.matching_legacy(kind, verdict):
                old = previous[KINDS[kind][0]]
                same = (old.get("verdict"), old.get("points")) == (verdict["verdict"], verdict.get("points"))
                return ("duplicate" if same else "conflict"), f"legacy review result {previous.get('id')} already records this reviewer, step and try"
            earlier = self.outcomes.get(verdict["dispatch"], [])
            if earlier:
                if (earlier[0]["verdict"], earlier[0]["points"]) == (verdict["verdict"], verdict.get("points")):
                    return "duplicate", "review result is already recorded for this dispatch"
                return "conflict", "review result contradicts the first result for this dispatch"
            return None
        issue = self.legacy_mismatch(verdict, role, self.events)
        if issue:
            return "conflict", issue
        return "unmatched", "no matching reviewer registration and dispatch for this new result"

    def report(self):
        from review_report import evidence
        return evidence(self)
