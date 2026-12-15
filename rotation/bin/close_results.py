"""Render the results section of a close verdict."""

from review_report import markdown as review_markdown

RESULTS_BEGIN = "<!-- results:begin -->"
RESULTS_END = "<!-- results:end -->"


def fmt_v(v):
    if v is None:
        return "—"
    if isinstance(v, float):
        return f"{v:.4f}".rstrip("0").rstrip(".")
    return str(v)


def render(v, msg, join_names, join_sentences):
    out = [RESULTS_BEGIN, msg("h_results"), ""]
    res = v.get("results") or {}
    if not res.get("filledAt"):
        out += [msg("results_pending", rid=v["rotationId"]), "", RESULTS_END]
        return "\n".join(out)
    out += [msg("results_filled", at=res["filledAt"], prev=v["prevSha"][:9]), ""]
    out += [msg("results_table_head"), "|---|---|---|---|---|---|"]
    for c in v["checks"]:
        if c["prerequisite"]:
            continue
        r = c.get("result") or {}
        st = r.get("status")
        word = {"ran": msg("status_ran"), "carried": msg("status_carried", sha=(r.get("stampSha") or "")[:9]),
                "pending": msg("status_pending"), "missing": msg("status_missing")}.get(st, st)
        parts = []
        for x in r.get("readings") or []:
            s = f"{x['key']}={fmt_v(x['value'])}"
            if x.get("delta") is not None:
                s += f"({x['delta']:+g})"
            parts.append(s)
        parts += r.get("caseSets") or []
        flags = r.get("flags") or []
        judge = join_names((msg("flag_red") if f["level"] == "red" else msg("flag_amber")) + f" {f['key']}" for f in flags) or msg("judge_ok")
        el = f"{r['elapsedSec']:.0f}s" if isinstance(r.get("elapsedSec"), (int, float)) else "—"
        out.append(f"| {c['name']} | {word} | {(r.get('stampSha') or '')[:9] or '—'} | {' '.join(parts) or '—'} | {el} | {judge} |")
    out.append("")
    if res.get("red"):
        out += [msg("results_red", items=join_sentences(res["red"])), "", msg("results_red_action"), ""]
    if res.get("amber"):
        out += [msg("results_amber", items=join_sentences(res["amber"])), ""]
    if not res.get("red") and not res.get("amber"):
        out += [msg("results_none"), ""]
    if res.get("notices"):
        out += [msg("results_notices", items=join_sentences(res["notices"])), ""]
    if holds := res.get("managerHolds"):
        out += ["### Steps awaiting a manager ruling", ""]
        out.extend(f"- `{item['id']}` · redesign {item['ordinal']} · carried forward" for item in holds)
        out.append("")
    out.extend(review_markdown(res.get("reviewEvidence")))
    out.append(RESULTS_END)
    return "\n".join(out)
