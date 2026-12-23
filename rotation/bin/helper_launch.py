#!/usr/bin/env python3
"""Start a best-tier role as a marspot helper and put it on the round's record (agent_helper.sh launch)."""
import argparse
import contextlib
import hashlib
import os
import re
import secrets
import shlex
import sys

from dispatch_audit import read_events
from dispatch_holds import holds
import dispatch_step
import plan_review
import quota_lib
import work_lib
from helper_lib import KDIR, OUTSIDE, STOP, MarspotError, ending, find_start, hardev, marspot, record, refused_settings, \
    running_agent
from manager_auth import caller_session, manager_session
from review_append import current_round, observed_round
from tables_lib import FAMILIES, TableError, Tables, marspot_peer, worker_backend

# minutes; marspot closes a helper whose budget has run out, and `wait` extends it
BUDGET = {"reviewer-plan": 60}
DEFAULT_BUDGET = 180
# a claude helper keeps every settings source (user hooks, permissions.deny); the files turn the rotation plugin off (its
# hooks rewrite kernel.path, take an autorun intent), set ROTATION_HELPER=1, and for omit leave out the instructions
SETTINGS = {"omit": os.path.join(KDIR, "bin", "claude-md-omit.json"), "keep": os.path.join(KDIR, "bin", "claude-md-keep.json")}


def die(message, code=2, verb="launch"):
    print(f"agent {verb}: {message}", file=sys.stderr)
    sys.exit(code)


def arguments(argv):
    p = argparse.ArgumentParser(prog="hardev agent launch")
    p.add_argument("type")
    p.add_argument("--step")
    p.add_argument("--try", dest="attempt", type=int)
    p.add_argument("--task-file", required=True)
    p.add_argument("--plan")
    p.add_argument("--bundle")
    p.add_argument("--family", choices=FAMILIES)
    p.add_argument("--worktree")
    p.add_argument("--work")
    p.add_argument("--rev", type=int)
    a = p.parse_args(argv)
    if a.work is not None and not work_lib.WORK.fullmatch(a.work) or a.rev is not None and a.rev < 1:
        die("--work is a work id ([A-Za-z0-9._-]), --rev a positive number")
    if (a.step is None) != (a.attempt is None):
        die("--step and --try go together")
    if a.step is not None and not (re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", a.step) and a.attempt > 0):
        die("--step is a step id, --try a positive number")
    if why := dispatch_step.launch_problem(a.type, a.step):
        die(why)
    if a.worktree and not os.path.isdir(a.worktree):
        die(f"--worktree: no directory {a.worktree}")
    if a.plan is not None:
        a.plan, why = plan_review.submitted(a)
        if why:
            die(why)
        a.work = plan_review.work_id(a.plan)
    elif a.work and a.work.startswith(reserved := plan_review.work_prefix()):
        die(f"--work {a.work}: the work ids that start with {reserved} are those of plan reviews (launch reviewer-plan --plan FILE)")
    return a


def caller_of(events, verb="launch"):
    """the round's manager session, an executor subagent of it (same session id), or a registered Codex executor"""
    session = caller_session(strict=True)
    if not session:
        die("run it from one Claude or Codex session; set ROTATION_AGENT_FAMILY if both session ids are present",
            verb=verb)
    thread = session.removeprefix("codex:")
    registered = thread != session and running_agent(events, thread)
    if not registered and session != manager_session(events):
        die(f"session {session} is neither this round's manager nor a registered executor", 3, verb)
    return {"agentId": thread if registered else os.environ.get("CLAUDE_CODE_AGENT_ID"), "agentType": None,
            "effort": None, "session": session}


def task_text(a, role, ident, task):
    """what the helper reads: its role file first, the task, and for a review where its verdict is taken from"""
    where = [f"Dispatch {ident}."]
    if a.step:
        where.append(f"Step {a.step}, try {a.attempt}.")
    if a.bundle:
        where.append(f"Bundle {a.bundle}.")
    if a.worktree:
        where.append(f"Your worktree is {os.path.realpath(a.worktree)}; your agent name is {a.type}-{ident}.")
    elif a.type == "debug":
        where.append("You have no worktree: read-only.")
    parts = [f"Read {KDIR}/roles/{a.type}.md first and follow it.", " ".join(where), task.strip()]
    if role["kernel_role"] == "reviewer" and a.step:
        parts.append("Your verdict is read from the first line of your result file, so that line is `REVIEW pass n=0` or "
                     "`REVIEW changes n=<number of findings>`, with nothing before it. Record no design.review yourself: "
                     "it is refused.")
    if a.plan:
        parts.append(plan_review.brief(a.plan))
    return "\n\n".join(parts) + "\n"


def helper_cwd(a):
    return os.path.realpath(a.worktree or os.environ["ROTATION_PROJECT_DIR"])


def dotted_cwd(a):
    """why a claude helper cannot start here: marspot does not see a claude helper stop when any part of its working
    directory's path has a dot, so `hardev agent wait` would never return; the whole path counts, not only .tmp/"""
    cwd = helper_cwd(a)
    if "." not in cwd:
        return None
    return (f"a claude helper cannot run in {cwd}: the path has a dot in it, and marspot does not see such a helper "
            f"stop, so `hardev agent wait` would never return. Launch with --family codex, or from a directory "
            f"whose path has no dot")


def start(a, role, row, ident, title, text):
    words = ["helper", "start", "--agent", row["family"], "--model", row["model"], "--effort", row["effort"],
             "--budget", str(BUDGET.get(a.type, DEFAULT_BUDGET)), "--name", ident, "--title", title,
             "--cwd", helper_cwd(a)]
    if row["family"] == "claude":
        words += ["--settings", SETTINGS[role["claude_md"]]] + (["--strict-mcp-config"] if role["claude_md"] == "omit" else [])
    started = marspot(*words, "--json", "-", text=text)
    if started.get("state") in work_lib.WAITING and not started.get("id"):
        return None
    if not started.get("id") or not started.get("name"):
        raise MarspotError("no_answer", f"the start answer names no helper: {started}")
    return started


def abandon(a, role, row, ident, round_id, reason, **known):
    record("agent.end", round_id, dispatch={"id": ident}, hook=STOP,
           agent=dict({"name": f"{a.type}-{ident}", "role": role["kernel_role"], "model": row["model"], "via": "helper",
                       "status": "abandoned", "reason": reason}, **known))


def not_started(a, role, row, ident, round_id, error, log, state_dir):
    """marspot refused the start: end the dispatch, unless a cancel or a higher rev has ended it meanwhile; then the
    launch stops here"""
    with work_lib.locked(state_dir):
        ended = ending(read_events(log), ident)
        if ended is None:
            abandon(a, role, row, ident, round_id, error.code)
    if ended:
        die(f"{ident} ended {'/'.join(filter(None, ended))} while marspot answered its start ({error.code}): nothing is "
            "running and nothing else is tried", 4)


def register(a, role, row, ident, round_id, title, started, log, state_dir):
    """agent.start under the helper's id; a review also declares the dispatch it answers"""
    with work_lib.locked(state_dir):
        events = read_events(log)
        if agent := find_start(events, ident):  # a wait found it first
            return agent
        if ended := ending(events, ident):
            how = "/".join(filter(None, ended))
            try:
                why = work_lib.stop_row(state_dir, ident, started)
            except MarspotError as e:
                why = f"marspot does not answer ({e.code}): {e}"
            if why:
                die(f"{ident} ended {how} while its helper started, and it is still running: {why}", 6)
            die(f"{ident} ended {how} while its helper started: stopped {started['name']}", 4)
        return enroll(a, role, row, ident, round_id, title, started)


def enroll(a, role, row, ident, round_id, title, started):
    agent = {"name": f"{a.type}-{ident}", "role": role["kernel_role"], "model": row["model"], "task": title, "report": None,
             "id": f"marspot-{started['id']}", "type": a.type, "family": row["family"], "via": "helper",
             "helper": {"name": started["name"], "id": str(started["id"]), "account": started.get("account"),
                        "threadId": started.get("thread_id"), "resultPath": started.get("result_path")}}
    if a.bundle:
        agent["bundle"] = a.bundle
    if a.worktree:
        agent["worktree"] = os.path.realpath(a.worktree)
    if role["kernel_role"] == "reviewer" and a.step:
        agent["review"] = {"type": a.type, "family": row["family"], "dispatch": ident, "step": a.step, "attempt": a.attempt}
    if record("agent.start", round_id, agent=agent, dispatch={"id": ident}) == 0:
        return agent
    marspot("helper", "stop", started["name"], "--json")
    abandon(a, role, row, ident, round_id, "not registered", id=agent["id"])
    die(f"{started['name']} could not be registered (the round may have closed): stopped it", 1)


def judged(a, log, work, sha):
    """the work_lib verdict on this launch; prints EXISTS and exits 0 when the work runs already"""
    events = read_events(log)
    if a.rev is None:
        a.rev = work_lib.top_rev(events, work)
        if old := work_lib.lower_rev_of(events, work, sha):
            return "refuse", (f"this task file is rev {old} of {work}, whose highest is rev {a.rev}: launch the task file of "
                              f"rev {a.rev}, or name the rev this one is with --rev")
    verdict, found = work_lib.judge(plan_review.not_cancelled(events, a.since) if a.plan else events, work, a.rev, a.attempt, sha)
    if verdict == "exists":
        print(f"EXISTS dispatch={found['id']} work={work} rev={a.rev}")
        print(f"wait: {shlex.join(hardev('agent', 'wait', found['id']))}")
        sys.exit(0)
    return verdict, found


def claim(a, log, state_dir, work, sha):
    """with the lock held: whether this work may start now; prints EXISTS and exits 0 when it runs already"""
    verdict, found = judged(a, log, work, sha)
    if verdict == "conflict":
        die(f"CONFLICT: {found['id']} is rev {a.rev} of {work} with another task file: give it --rev {a.rev + 1}")
    if verdict == "refuse":
        die(found)
    for d in found if verdict == "stale" else ():
        if why := work_lib.stop_dispatch(log, state_dir, d["id"], "stale"):
            die(f"rev {d.get('rev') or 1} of {work} is still running and was not stopped, nothing started: {why}", 6)


def launch(a, tables, family, caller, held, round_id, task, log, state_dir):
    """one family's try: (agent, None), or (None, why) when marspot has no account for its model"""
    role, row = tables.resolve(a.type, family)
    ident = f"h-{secrets.token_hex(8)}"
    subject = f"{a.step}#{a.attempt}" if a.step else a.bundle or os.path.basename(a.plan["path"] if a.plan else a.task_file)
    title = f"{role['task']}: {subject}"
    text = task_text(a, role, ident, task)
    mode = os.environ.get("ROTATION_DISPATCH_MODE") or "observe"
    refused = mode == "enforce" and bool(held)
    doc = {"id": ident, "via": "helper", "family": family, "mode": mode, "decision": "deny" if refused else "allow",
           "caller": caller, "subagentType": f"rotation:{a.type}", "type": a.type, "role": role["kernel_role"],
           "model": row["model"], "effort": row["effort"], "background": True, "description": subject,
           "step": a.step, "attempt": a.attempt, "toolUseId": None,
           "promptSha": hashlib.sha256(text.encode()).hexdigest()[:16],
           "expected": {"model": row["model"], "effort": row["effort"], "tier": role["tier"], "row": row["id"]},
           "projectType": False, "mismatch": [], "held": held, "tables": tables.shas,
           **dispatch_step.tries(read_events(log), round_id, a.type, a.step, a.attempt)}
    work, compared = work_lib.work_of(a, round_id, ident)
    doc.update(work=work, rev=a.rev or 1, contentSha=a.plan["sha256"] if a.plan else work_lib.sha_of(a.task_file))
    if a.plan:
        doc["plan"] = a.plan
    with work_lib.locked(state_dir) if compared else contextlib.nullcontext():
        if compared and not refused:
            claim(a, log, state_dir, work, doc["contentSha"])
            doc["rev"] = a.rev
        if record("agent.dispatch", round_id, dispatch=doc) != 0:
            die("the dispatch could not be recorded; nothing was started", 1)
    if refused:
        die("; ".join(h["why"] for h in held), 3)
    try:
        started = start(a, role, row, ident, title, text)
    except MarspotError as e:
        if e.code in ("timeout", "garbled"):  # it may have started all the same: `wait` finds it by its label, or ends the dispatch
            die(f"{e}; the helper may be running. Find out with: {shlex.join(hardev('agent', 'wait', ident))}", 6)
        not_started(a, role, row, ident, round_id, e, log, state_dir)
        if e.code in quota_lib.PANE_FULL:
            quota_lib.pane_full(ident, e)
        if e.code == "no_account":
            if compared:
                quota_lib.no_account(read_events(log), round_id, work, ident, family, row["model"], role["task"])
            return None, f"{family} {row['model']}: {e}"
        die(f"marspot did not start {family} {row['model']} ({e.code}): {e}{refused_settings(family, e)}", 1)
    if started is None:
        return (ident, None, row), None
    return (ident, register(a, role, row, ident, round_id, title, started, log, state_dir), row), None


def main(argv):
    log, state_dir, *rest = argv
    a = arguments(rest)
    if worker_backend() != "helper":
        die("this machine's worker implementation is subagent (~/.config/rotation/worker-backend): "
            "dispatch this role as a subagent (hardev agent brief)")
    if not marspot_peer():
        die("this machine's worker implementation is helper, and worker-backend names no marspot-peer and none is on PATH")
    try:
        with open(a.task_file, encoding="utf-8") as f:
            task = f.read()
    except OSError as e:
        die(f"--task-file: {e}")
    if not task.strip():
        die(f"--task-file: {a.task_file} is empty")
    events = read_events(log)
    a.since = len(events)
    if a.plan:
        round_id, caller = OUTSIDE, plan_review.submitter(events)
        if not caller:
            die("only the lane's registered manager session submits a plan for review", 3)
    elif a.type == "designer" and not current_round():
        # the project's first round has not started: its plan is written first, by the manager's designer, in no round
        round_id, caller = OUTSIDE, plan_review.submitter(events)
        if not caller:
            die("before the first round only the lane's registered manager session launches a designer", 3)
    else:
        round_id = current_round()
        if not round_id or observed_round(events, round_id) != round_id:
            die("no round is in progress, or it has just closed", 3)
        caller = caller_of(events)
    family = a.family or ("codex" if caller["session"].startswith("codex:") else "claude")
    try:
        tables = Tables(KDIR)
        if a.type not in tables.roles:
            die(f"unknown role type '{a.type}'")
        if not tables.runs_as_helper(a.type):
            die(f"{a.type} does not run as a helper: dispatch it as a subagent (hardev agent brief {a.type})")
        held = holds(events, round_id, a.type, a.step)
        refusals = []
        for fam in (family, *(f for f in FAMILIES if f != family)):
            if fam == "claude" and (dotted := dotted_cwd(a)):
                # the same launch run again for work started with --family codex finds it, as it would elsewhere
                work, compared = work_lib.work_of(a, round_id, None)
                if compared:
                    judged(a, log, work, a.plan["sha256"] if a.plan else work_lib.sha_of(a.task_file))
                if refusals:
                    die(" | ".join(refusals) + f"; and {dotted}. Nothing is running", 4)
                die(dotted)
            done, why = launch(a, tables, fam, caller, held, round_id, task, log, state_dir)
            if done:
                break
            refusals.append(why)
            print(f"agent launch: no account, {why}", file=sys.stderr)
        else:
            die("no account in either family; nothing is running. " + " | ".join(refusals), 4)
    except TableError as e:
        die(e)
    ident, agent, row = done
    if agent is None:
        print(f"QUEUED dispatch={ident} family={row['family']} model={row['model']} rev={a.rev or 1}: marspot starts it when it has room")
        print(f"wait: {shlex.join(hardev('agent', 'wait', ident))}")
        return 0
    print(f"LAUNCHED dispatch={ident} helper={agent['helper']['name']} agent={agent['name']} id={agent['id']} "
          f"family={row['family']} model={row['model']} effort={row['effort']} rev={a.rev or 1}")
    if agent["role"] == "reviewer" and not a.step and not a.plan:
        print("note: without --step and --try this review's verdict is advisory; read it in the result")
    print(f"wait: {shlex.join(hardev('agent', 'wait', ident))}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
