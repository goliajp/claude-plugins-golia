"""Render the advisory review accounting in the close verdict."""


def evidence(ledger):
    rows = []
    for ident, d in ledger.dispatches.items():
        role, step, attempt = d["subject"]
        outcomes = ledger.outcomes.get(ident, [])
        if d["conflicts"] or d["declarationConflicts"] or len({(result["verdict"], result["points"]) for result in outcomes}) > 1:
            status = "conflict"
        elif not d["linkable"]:
            status = "unlinkable"
        elif len(outcomes) > 1:
            status = "duplicate"
        elif outcomes:
            status = "linked" if outcomes[0]["authority"] == "confirmed" else "pending"
        else:
            status = {"completed": "missing", "abandoned": "abandoned"}.get(d["state"], "pending")
        abnormal = any(check["kind"] != "agent.verified" for check in d["checks"])
        rows.append({"dispatch": ident, "family": d["family"], "via": d["via"], "type": role, "step": step, "try": attempt,
                     "reviewers": sorted(d["declared"] | d["observed"]), "state": d["state"], "status": status,
                     "declaredReviewers": sorted(d["declared"]), "observedReviewers": sorted(d["observed"]),
                     "declarationConflicts": d["declarationConflicts"],
                     "declaredEnds": d["declaredEnds"],
                     "results": outcomes, "conflicts": d["conflicts"], "sourceEvent": d["evidence"], "linkable": d["linkable"],
                     "checks": d["checks"], "abnormal": abnormal, "unlinkedResults": ledger.unlinked.get(ident, [])})
    completed = [row for row in rows if row["state"] == "completed" and row["linkable"]]
    return {"tracked": len(rows), "completed": len(completed),
            "completedTries": len({(row["step"], row["try"]) for row in completed
                                   if row["step"] and type(row["try"]) is int}),
            "properlyLinked": sum(row["status"] == "linked" for row in completed),
            "abnormalCompleted": sum(row["abnormal"] for row in completed),
            "unlinkableCompleted": sum(row["state"] == "completed" and not row["linkable"] for row in rows),
            "abnormal": [row["dispatch"] for row in rows if row["abnormal"]],
            "dispatches": rows, "legacy": ledger.legacy_results, "unmatched": ledger.unmatched,
            "rejected": ledger.rejections}


def markdown(report):
    if not report or not any(report[key] for key in ("tracked", "legacy", "unmatched", "rejected")):
        return []
    lines = ["### Review evidence", "",
             f"- {report['properlyLinked']}/{report['completed']} completed reviews linked; "
             f"{report['completedTries']} distinct completed step tries, {report['tracked']} tracked dispatches; "
             f"{report['abnormalCompleted']} abnormal completions, {report['unlinkableCompleted']} unlinkable completions."]
    given_up = [row for row in report["dispatches"] if row["status"] == "abandoned"]
    for row in [row for row in report["dispatches"] if row["status"] != "abandoned"]:
        results = ", ".join(f"{r['verdict']} ({r['event']}, {r['authority']})" for r in row["results"])
        reviewers = ", ".join(row["reviewers"]) or "unknown"
        lines.append(f"- `{row['dispatch']}` · {row['type']} · {row['step'] or '?'}#{row['try'] or '?'} "
                     f"· {reviewers} · {row['state']} / {row['status']}" + (f": {results}" if results else ""))
        if row["status"] == "unlinkable":
            lines.append("  - no immutable step/try; use a dispatch description beginning with `<step>#<try>`")
        for result in row["unlinkedResults"]:
            lines.append(f"  - advisory unlinked verdict: {result['verdict']} (`{result['event']}`), "
                         f"reported {result.get('step') or '?'}#{result.get('try') or '?'}")
        for check in row["checks"]:
            category = "verified" if check["kind"] == "agent.verified" else "abnormal"
            detail = f": {check['reason']}" if check["reason"] else ""
            lines.append(f"  - {category}: {check['kind']} `{check['event']}`{detail}")
        for ref in row["conflicts"]:
            lines.append(f"  - conflicting authoritative identity evidence: `{ref}`")
        for ref in row["declarationConflicts"]:
            lines.append(f"  - conflicting identity declaration: `{ref}`")
        for end in row["declaredEnds"]:
            lines.append(f"  - unconfirmed completion declaration: `{end['event']}`")
    if given_up:
        lines.append("- abandoned dispatches, no review expected: " + ", ".join(
            f"`{row['dispatch']}` ({row['type']} {row['step'] or '?'}#{row['try'] or '?'})" for row in given_up))
    for key in ("legacy", "unmatched", "rejected"):
        for item in report[key]:
            link = item.get("dispatch") or item.get("step") or "unknown subject"
            references = [f"`{item[field]}`" for field in ("priorResult", "dispatchEvent") if item.get(field)]
            source = f" (see {', '.join(references)})" if references else ""
            origin = f" · original rotation `{item['originRound']}`" if item.get("originRound") and item.get("observedRound") else ""
            lines.append(f"- {item.get('class', key)} · `{item['event']}` · `{link}`{origin}: {item['reason']}{source}")
    return lines + [""]
