"""The review of a plan made before its round opens, and the check for it when the round's executor registers.

`hardev agent launch reviewer-plan --plan FILE [--bundle B]` is the manager session's, with or without a round in
progress. Its events belong to no round (rotationId null), and `wait` records the verdict as plan.review:
plan{lane,bundle,path,sha256,verdict,reviewer,dispatch} and the managerSession that submitted it. With
ROTATION_PLAN_REVIEW=observe|enforce the registration of an executor looks for a valid one and names it in
rotation.start.planReview, which is what uses it up for every other round."""
import os
import re

from helper_lib import OUTSIDE, ending, record, verdict_in
from manager_auth import caller_session, manager_session
from review_identity import fields
from round_context import state_for_log
from tables_lib import project_name
from work_lib import sha_of

ROUND_PLAN = re.compile(r"r(\d+)\.plan(?:\.[0-9a-f]+)?\.md")  # r<n>.plan.md of a bundle, or its frozen copy
SUBMIT = "submit it with hardev agent launch reviewer-plan --plan FILE --task-file FILE"


def canonical(path, project):
    """one spelling for a file: links and `..` resolved, relative to the project when inside it, else absolute"""
    real, root = os.path.realpath(path), os.path.realpath(project)
    return os.path.relpath(real, root) if os.path.commonpath([real, root]) == root else real


def submitted(a):
    """(the plan a launch with --plan submits, None), or (None, why it cannot)"""
    if a.type != "reviewer-plan":
        return None, "--plan goes with reviewer-plan"
    if a.step is not None or a.work is not None or a.rev is not None:
        return None, "--plan takes no --step, --try, --work or --rev: the plan file and its content are the work"
    try:
        sha = sha_of(a.plan)
    except OSError as e:
        return None, f"--plan: {e}"
    return {"lane": os.environ.get("ROTATION_LANE") or os.environ.get("ROTATION_LANE_NAME") or "main", "bundle": a.bundle,
            "path": canonical(a.plan, os.environ["ROTATION_PROJECT_DIR"]), "sha256": sha}, None


def work_prefix():
    """what the work id of every plan review of this project starts with; launch refuses it as a --work"""
    return f"{os.environ.get('ROTATION_PROJECT_NAME') or project_name()}.plan."


def work_id(plan):
    """a changed plan is another piece of work"""
    subject = re.sub(r"[^A-Za-z0-9._-]", "-", plan["bundle"] or os.path.basename(plan["path"]))
    return f"{work_prefix()}{subject}.{plan['sha256'][:8]}"


def brief(plan):
    """what the reviewer is told about the plan and its answer"""
    return (f"The plan under review is {os.path.join(os.environ['ROTATION_PROJECT_DIR'], plan['path'])}, "
            f"sha256 {plan['sha256']}. Your verdict is read from the first line of your result file, so that line is "
            "`REVIEW pass n=0` or `REVIEW changes n=<number of findings>`, with nothing before it. Record no event yourself.")


def submitter(events):
    """the caller when it is the lane's registered manager session itself, None for anybody else: an agent of that
    session has the same session id and its own agent id"""
    session = caller_session(strict=True)
    if (not session or session != manager_session(events) or os.environ.get("CLAUDE_CODE_AGENT_ID")
            or os.environ.get("ROTATION_AGENT_ID")):
        return None
    return {"agentId": None, "agentType": None, "effort": None, "session": session}


def not_cancelled(events, since):
    """the log without the plan reviews that were cancelled: only the manager submits and cancels them, so a version
    submitted again after a cancel is meant. A cancel recorded after `since`, where this launch read the log first,
    came to this launch while it was under way: it still stops it"""
    before = events[:since]
    return [e for i, e in enumerate(events)
            if not (e.get("kind") == "agent.dispatch" and fields(e.get("dispatch")).get("plan")
                    and ending(before, e["dispatch"]["id"]) == ("abandoned", "cancelled"))
            and not (i < since and e.get("kind") == "dispatch.quota" and fields(e.get("quota")).get("decision") == "cancelled")]


def reviews(events):
    return [dict(fields(e.get("plan")), event=e.get("id")) for e in events if e.get("kind") == "plan.review"]


def concluded(events, ident):
    return any(r.get("dispatch") == ident for r in reviews(events))


def conclude(events, dispatch, agent, content):
    """record the verdict of a collected plan review once; False when it could not be written"""
    found = verdict_in(content)
    if not found or concluded(events, dispatch["id"]):
        return True
    return record("plan.review", OUTSIDE, managerSession=dispatch["caller"]["session"],
                  plan=dict(dispatch["plan"], verdict=found[0], reviewer=agent["id"], dispatch=dispatch["id"])) == 0


def of_this_round(review, bound, project):
    """whether a review is one the round may open on: for a round bound to a bundle, of that bundle's plan for this
    round (r<n>.plan.md or its frozen copy; bundle.md and other files of the bundle are no round plan) with the content
    the round was bound to, since a file's name does not say it is the frozen copy; for a round
    bound to none, of a plan submitted without a bundle; in a project without bundles, of ROTATION_PLAN_FILE when
    rotation.conf sets it, else of any file"""
    if bound:
        plan = bound.get(review.get("bundle"))
        number = ROUND_PLAN.fullmatch(os.path.basename(review["path"]))
        return (plan is not None and number is not None and int(number[1]) == plan.get("n")
                and review.get("sha256") == plan.get("sha256"))
    if os.environ.get("ROTATION_PLAN_MODE") == "bundles":
        return not review.get("bundle")
    named = os.environ.get("ROTATION_PLAN_FILE")
    return not named or review["path"] == canonical(named, project)


def flaw(review, events, opened, rid, project, lane, bound):
    """why a review opens no round `rid` now, or None. `opened`: the rounds of every review a rotation.start names"""
    ident, path = review["dispatch"], os.path.join(project, review["path"])
    if review["verdict"] != "pass":
        return f"{ident} did not pass {review['path']}"
    ended = ending(events, ident)
    if ended is None:
        return f"{ident} has no end on record: collect it with hardev agent wait {ident}"
    if ended[0] != "ok":
        return f"{ident} ended {'/'.join(filter(None, ended))}"
    if not os.path.isfile(path) or sha_of(path) != review["sha256"]:
        return f"{review['path']} changed since its review {ident}"
    if bound:
        home = os.path.realpath(os.path.join(project, ".claude", "bundles", lane, review["bundle"]))
        if os.path.commonpath([home, os.path.realpath(path)]) != home:
            return f"{review['path']} of {ident} is outside the bundle {review['bundle']}"
    if other := sorted(opened.get(ident, set()) - {rid}):
        return f"{ident} was used by round {other[0]}"
    return None


def going_on(rid, events, project):
    """what a further executor of round `rid` goes on: the review the round was opened on, whatever its file has become,
    since progress is written into a plan while it runs. None for a round not opened on a review"""
    used = next((e["planReview"] for e in reversed(events) if e.get("kind") == "rotation.start" and e.get("planReview")
                 and e.get("rotationId") == rid), None)
    if not used and any(e.get("kind") == "rotation.start" and e.get("rotationId") == rid for e in events):
        # enforce was turned on while the round was open: it is checked from the next round on
        return {}, f"round {rid} was opened on no plan review (ROTATION_PLAN_REVIEW was off, or observe found none): its next executor goes on"
    review = next((r for r in reviews(events) if used and r.get("dispatch") == used), None)
    if not review:
        return None
    path = os.path.join(project, review["path"])
    now = sha_of(path) if os.path.isfile(path) else None
    if now == review["sha256"]:
        return {"planReview": used}, None
    return {"planReview": used, "planSha256": now}, f"{review['path']} changed since its review {used}, on which the round was opened"


def opening(start, events, log):
    """(the fields of the registration, what to warn of), or (None, why the executor opens no round). The fields name
    the review: planReview, and planSha256, what the plan file is now, when it changed within the round"""
    rid, project, lane = start.get("rotationId"), os.environ["AUTORUN_EVENT_PROJECT"], os.environ["AUTORUN_EVENT_LANE"]
    if same := going_on(rid, events, project):
        return same
    bound = state_for_log(log, events).bound.get(rid) or {}
    opened = {}
    for e in events:
        if e.get("kind") == "rotation.start" and e.get("planReview"):
            opened.setdefault(e["planReview"], set()).add(e.get("rotationId"))
    newest = {}  # by path; the last review of a path comes last
    for review in reviews(events):
        if of_this_round(review, bound, project):
            newest.pop(review["path"], None)
            newest[review["path"]] = review
    latest = list(reversed(newest.values()))
    flaws = []
    for review in latest[:1] if bound else latest:
        if not (why := flaw(review, events, opened, rid, project, lane, bound)):
            return {"planReview": review["dispatch"]}, None
        flaws.append(why)
    named = os.environ.get("ROTATION_PLAN_FILE") if os.environ.get("ROTATION_PLAN_MODE") != "bundles" else None
    plans = " ".join(f"{bundle} r{plan.get('n')} as bound (sha256 {str(plan.get('sha256'))[:8]})" for bundle, plan in bound.items())
    what = (f"bundle {plans}" if bound else f"{canonical(named, project)} (ROTATION_PLAN_FILE)" if named
            else "a plan of this lane")
    return None, f"{'; '.join(flaws) or f'no review of {what} is on record'}; {SUBMIT}"


def late_binding(row, events):
    """why a round plan cannot be bound to the round now, or None: an executor has opened the round, on another review
    or on none, and goes on without a check of this plan. A repeat of the binding it opened with is not looked at here"""
    rid, plan = row.get("rotationId"), fields(row.get("rplan"))
    start = next((e for e in events if e.get("kind") == "rotation.start" and e.get("rotationId") == rid), None)
    if not rid or not start or any(
            e.get("kind") == "rplan.start" and e.get("rotationId") == rid and all(
                fields(e.get("rplan")).get(key) == plan.get(key) for key in ("bundle", "n", "sha256")) for e in events):
        return None
    on = f"the review {start['planReview']}" if start.get("planReview") else "no plan review"
    return (f"round {rid} was opened on {on}: {plan.get('bundle')} r{plan.get('n')} cannot be bound to it any more; "
            "bind a round before its executor registers")


def admit(row, events, log):
    """(fields for the event about to be written, or None when its executor may not register, and a line to print).
    Only an executor's agent.start is checked; the rotation.start written after it takes what that agent.start
    carries. An executor trigger.sh registers again after a blocked close opens nothing"""
    agent = fields(row.get("agent"))
    if row["kind"] == "agent.start":
        if agent.get("role") != "rotation" or agent.get("reopened"):
            return {}, None
        return opening(row, events, log)
    start = next((e for e in reversed(events) if e.get("kind") == "agent.start" and e.get("rotationId") == row.get("rotationId")
                  and fields(e.get("agent")).get("id") == agent.get("id")), {})
    return {key: start[key] for key in ("planReview", "planSha256") if key in start}, None
