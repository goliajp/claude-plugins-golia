"""Render the advisory review accounting in the close verdict."""


def markdown(report):
    if not report or not any(report[key] for key in ("tracked", "legacy", "unmatched", "rejected")):
        return []
    lines = ["### Review evidence", "",
             f"- {report['properlyLinked']}/{report['completed']} completed reviews linked; "
             f"{report['completedTries']} distinct completed step tries, {report['tracked']} tracked dispatches."]
    for row in report["dispatches"]:
        results = ", ".join(f"{r['verdict']} ({r['event']})" for r in row["results"])
        reviewers = ", ".join(row["reviewers"]) or "unknown"
        lines.append(f"- `{row['dispatch']}` · {row['type']} · {row['step'] or '?'}#{row['try'] or '?'} "
                     f"· {reviewers} · {row['state']} / {row['status']}" + (f": {results}" if results else ""))
        for ref in row["conflicts"]:
            lines.append(f"  - conflicting identity evidence: `{ref}`")
    for key in ("legacy", "unmatched", "rejected"):
        for item in report[key]:
            link = item.get("dispatch") or item.get("step") or "unknown subject"
            references = [f"`{item[field]}`" for field in ("priorResult", "dispatchEvent") if item.get(field)]
            source = f" (see {', '.join(references)})" if references else ""
            lines.append(f"- {item.get('class', key)} · `{item['event']}` · `{link}`: {item['reason']}{source}")
    return lines + [""]
