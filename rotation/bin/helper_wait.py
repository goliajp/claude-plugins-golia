#!/usr/bin/env python3
"""Wait for a helper dispatch, then collect its result and record what it ran on (agent_helper.sh wait)."""
import argparse
import hashlib
import json
import os
import re
import sys
import time

from dispatch_audit import CHECK_KINDS, checked_ids, read_events
from dispatch_lib import compare
from helper_lib import OUTSIDE, STOP, MarspotError, ending, find_dispatch, listed, marspot, outcome, record, result_of, \
    causes_in, verdict_in, vouched_copy
import plan_review
from review_accounting import Reviews
from review_append import current_round, round_end
from review_identity import reviewer_type
from transcript_lib import find_transcript
from work_lib import LAUNCHING, locked, registered, stop_late, unfound
from work_marks import planned_end, unmark_ending

EXTEND_BELOW = 600  # seconds of budget left
EXTEND_BY = 30      # minutes
LONGEST = 360       # minutes, marspot's own limit
# polls a helper may be stopped with neither a result nor a prompt (it can be waiting on its own background command),
# and polls marspot may fail to answer, before `wait` gives up
PATIENCE = 20
QUIET = 300  # seconds without output after which a running helper with a result file is remarked on
EXITS = {"ok": 0, "fail": 1, "abandoned": 4, "late": 5}
REASONS = {"cancelled": 4, "stale": 5}  # an abandoned dispatch ended by cancel, or by a launch of a higher rev
CHOICE = re.compile(r"^\s*[│|]?\s*[❯›>]\s*\d+\.\s", re.M)
CONFIRM = re.compile(r"(esc to cancel|enter to (confirm|select|continue)|\(esc\))", re.I)


def say(message):
    print(f"agent wait: {message}", file=sys.stderr, flush=True)


def prompt_on(screen):
    """the lines of a question the helper is stopped at, or None. Both a marked numbered choice and the key hint are
    required near the end of the screen: a reply that merely quotes one of them is no prompt"""
    tail = "\n".join([line.rstrip() for line in screen.rstrip().split("\n")][-25:])
    return tail.strip("\n") if CHOICE.search(tail) and CONFIRM.search(tail) else None


def read_screen(name):
    try:
        return marspot("pane", "read", name, "--json").get("text") or ""
    except MarspotError as e:
        say(f"{name}: its screen cannot be read ({e.code}: {e})")
        return ""


def extend(row):
    """whether the helper's budget needed no change or was extended"""
    left, ran = row.get("budget_left_s"), row.get("running_s")
    if not isinstance(left, int) or not isinstance(ran, int) or left >= EXTEND_BELOW:
        return True
    minutes = min(EXTEND_BY, LONGEST - (ran + left) // 60)
    if minutes < 1:
        return True
    try:
        marspot("helper", "extend", row["name"], "--minutes", str(minutes), "--json")
    except MarspotError as e:
        say(f"{row['name']} has {left // 60} min left and could not be extended ({e.code}: {e})")
        return False
    say(f"{row['name']}: budget extended by {minutes} min")
    return True


def remark(row, answered):
    """whether it was said that a helper marspot reports running looks finished; `wait` goes on waiting all the same"""
    quiet = row.get("quiet_s")
    if looks_done := isinstance(quiet, int) and quiet > QUIET and answered():
        say(f"{row['name']} has a result file and no output for {quiet // 60} min, but marspot still reports it running: look "
            "at its pane. marspot misses the stop of a Claude helper whose working directory has a dot in its path. Still waiting")
    return looks_done


def poll(helper, interval, answered):
    """wait until the helper has finished or is gone: (state, its last row, screen), state being done | silent | gone |
    prompt | unreachable. `answered` tells whether its result is there"""
    row, idle, deaf, extending, remarked = None, 0, 0, True, False
    while True:
        try:
            rows = listed()
        except MarspotError as e:
            deaf += 1
            if e.code in ("not_installed", "timeout") or deaf >= PATIENCE:
                say(f"marspot does not answer ({e.code}): {e}")
                return "unreachable", row, None
            time.sleep(interval)
            continue
        deaf = 0
        if helper["id"] not in rows:
            return "gone", row, None
        row = rows[helper["id"]]
        if row.get("state") == "stopped":
            screen = read_screen(row["name"])
            if question := prompt_on(screen):
                return "prompt", row, question
            if answered():
                return "done", row, None
            idle += 1
            if idle >= PATIENCE:
                return "silent", row, screen
        else:
            idle = 0
            extending = extending and extend(row)
            remarked = remarked or remark(row, answered)
        time.sleep(interval)


def codex_ran_on(thread):
    """the models and efforts of a Codex rollout's turns, with the rollout's path"""
    path = find_transcript(thread, f"codex:{thread}") if thread else None
    if not path:
        return {"model": None, "effort": None, "missing": "no rollout found for the helper's thread"}, None
    models, efforts = set(), set()
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            if '"turn_context"' not in raw:
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            if entry.get("type") == "turn_context" and isinstance(entry.get("payload"), dict):
                models.add(entry["payload"].get("model"))
                efforts.add(entry["payload"].get("effort"))
    return {"model": one(models), "effort": one(efforts)}, path


def one(values):
    values = sorted(v for v in values if v)
    return (values[0] if len(values) == 1 else values) or None


def ran_on(dispatch, helper, row):
    """(actual, evidence path) in the shape the SubagentStop check uses"""
    if dispatch["family"] == "codex":
        act, path = codex_ran_on((row or {}).get("thread_id") or helper.get("threadId"))
    else:
        effective = (row or {}).get("effective") or {}
        act, path = {"model": effective.get("model"), "effort": effective.get("effort")}, None
    gone = [key for key in ("model", "effort") if not act.get(key)]
    if gone:
        act.setdefault("missing", f"{' and '.join(gone)} not reported for the helper")
    return act, path


def write_end(origin, dispatch, agent, helper, row, status, reason, log, content):
    """the check, a review's verdict and the end, or the one rejection of a review whose round has closed"""
    ident, plan = dispatch["id"], dispatch.get("plan")
    review, scope = (None, OUTSIDE) if plan else (reviewer_type(dispatch), None)
    sha = hashlib.sha256(content).hexdigest() if content is not None else None
    events = read_events(log)
    if review and (current_round() != origin or round_end(events, origin)):
        record("review.rejected", reviewHookRound=origin, reviewRejection={
            "class": "late-end", "requestedKind": "HelperStop", "dispatch": ident, "reviewer": agent["id"], "resultSha": sha,
            "reason": "reviewer stopped after the dispatch's rotation closed"})
        return
    bound = {"reviewHookRound": origin} if review else {}
    act, path = ran_on(dispatch, helper, row)
    if status == "ok" and ident not in checked_ids(events):  # a check confirms who answered: nobody did otherwise
        kind, diff, why = compare(dispatch, act)
        record(kind, scope, check={
            "dispatch": ident, "toolUseId": None, "step": dispatch["step"], "attempt": dispatch["attempt"],
            "agentId": agent["id"], "subagentType": dispatch["subagentType"], "type": dispatch["type"], "via": "helper",
            "expected": dispatch["expected"], "actual": act, "diff": diff, "reason": why, "transcript": path,
            "resultSha": sha}, **bound)
    if status == "ok" and review and dispatch["step"] and not Reviews(events, origin).outcomes.get(ident):
        if found := verdict_in(content):
            record("design.review", origin, hook=STOP, design={
                "step": dispatch["step"], "try": dispatch["attempt"], "reviewer": agent["id"], "dispatch": ident,
                "verdict": found[0], "points": found[1], **causes_in(content)})
    if status == "ok" and plan and not plan_review.conclude(events, dispatch, agent, content):
        return
    end = {"name": agent["name"], "role": agent["role"], "model": agent["model"], "id": agent["id"], "via": "helper",
           "status": status}
    if reason:
        end["reason"] = reason
    record("agent.end", scope, agent=end, dispatch={"id": ident}, hook=STOP, actual=act, **bound)


def collect(log, saved, origin, dispatch, agent, helper, row, status, reason, content):
    """keep the result and record the end once, whichever of several waits gets here first"""
    state_dir = os.path.dirname(os.path.dirname(saved))
    with locked(state_dir):
        if outcome(read_events(log), dispatch["id"]) is None:
            if status == "abandoned" and (planned := planned_end(state_dir, dispatch["id"])):
                reason = planned  # a cancel or a higher rev stopped it and was cut off before recording the end
            if content is not None:
                with open(saved + ".part", "wb") as f:
                    f.write(content)
                os.replace(saved + ".part", saved)
            write_end(origin, dispatch, agent, helper, row, status, reason, log, content)
        unmark_ending(state_dir, dispatch["id"])
    return outcome(read_events(log), dispatch["id"])


def report(log, saved, origin, dispatch):
    """what is on record for an ended dispatch, as output and exit code"""
    events, ident = read_events(log), dispatch["id"]
    ended, why = ending(events, ident) or (None, None)
    kept = vouched_copy(events, ident, saved) is not None
    if ended is None:
        say(f"the end of {ident} could not be recorded; run the same command again")
        return 6
    print(f"COLLECTED dispatch={ident} type={dispatch['type']} status={ended} result={saved if kept else '-'}"
          + (f" reason={why}" if why in REASONS else ""))
    check = next((e for e in events if e.get("kind") in CHECK_KINDS and (e.get("check") or {}).get("dispatch") == ident), None)
    if check:
        c = check["check"]
        ran = f"{c['actual'].get('model')} {c['actual'].get('effort')}"
        print(f"{check['kind']}: expected {c['expected']['model']} {c['expected']['effort']}, ran on {ran}"
              + (f" ({c['reason']})" if c.get("reason") else ""))
    if ended == "late":
        say(f"round {origin} closed before the helper finished: its result is kept, its verdict does not count")
    elif ended == "ok" and dispatch["type"] == "reviewer-plan" and (dispatch["step"] or dispatch.get("plan")):
        if not (plan_review.concluded(events, ident) if dispatch.get("plan") else Reviews(events, origin).outcomes.get(ident)):
            say("the result does not start with `REVIEW pass n=0` or `REVIEW changes n=<findings>`: no verdict is "
                "recorded and the review does not count; launch another")
    return REASONS.get(why) or EXITS.get(ended, 1)


def adopt(dispatch):
    """a launch cut off between marspot's answer and agent.start: the helper still carries the dispatch id as its label"""
    row = next((r for r in listed().values() if r.get("label") == dispatch["id"]), None)
    if row is None:
        return None
    return {"name": f"{dispatch['type']}-{dispatch['id']}", "role": dispatch["role"], "model": dispatch["model"],
            "task": dispatch["description"], "report": None, "id": f"marspot-{row['id']}", "type": dispatch["type"],
            "family": dispatch["family"], "via": "helper",
            "helper": {"name": row["name"], "id": str(row["id"]), "account": row.get("account"),
                       "threadId": row.get("thread_id"), "resultPath": row.get("result_path")},
            **({"review": {"type": dispatch["type"], "family": dispatch["family"], "dispatch": dispatch["id"],
                           "step": dispatch["step"], "attempt": dispatch["attempt"]}}
               if dispatch["role"] == "reviewer" and dispatch["step"] else {})}


def main(argv):
    log, state_dir, *rest = argv
    p = argparse.ArgumentParser(prog="hardev agent wait")
    p.add_argument("dispatch")
    p.add_argument("--interval", type=float, default=15, metavar="SECONDS")
    a = p.parse_args(rest)
    saved = os.path.join(state_dir, "results", a.dispatch + ".md")
    events = read_events(log)
    event = find_dispatch(events, a.dispatch)
    if event is None or event["dispatch"]["decision"] != "allow":
        say(f"no allowed helper dispatch {a.dispatch} in {log}")
        return 2
    dispatch, origin = event["dispatch"], event.get("rotationId")
    if outcome(events, a.dispatch) is not None:
        try:
            if why := stop_late(log, state_dir, a.dispatch):
                say(why)
        except MarspotError as e:
            say(f"marspot does not answer ({e.code}), so a helper that came up late is not looked for: {e}")
        return report(log, saved, origin, dispatch)
    try:
        agent = registered(log, state_dir, event, adopt)
        if agent is None and outcome(read_events(log), a.dispatch) is None:
            if waiting := unfound(log, state_dir, event, time.time() - event["ts"], LAUNCHING):
                say(waiting[1])
                return waiting[0]
            say(f"the launch of {a.dispatch} was cut off before its helper started: launch again")
    except MarspotError as e:
        say(f"marspot does not answer ({e.code}): {e}")
        return 6
    if agent is None:
        return report(log, saved, origin, dispatch)
    helper = agent["helper"]
    if dispatch["role"] != "manager" and not dispatch.get("plan"):
        # the reaper ends it with the round. no process.end: that would read as the executor having moved on
        record("process.start", process={"pid": os.getpid(), "what": f"helper wait {a.dispatch}"})
    state, row, screen = poll(helper, a.interval,
                              lambda: result_of(log, helper, saved, a.dispatch) is not None)
    if state == "unreachable":
        return 6
    if state == "prompt":
        print(f"PROMPT dispatch={a.dispatch} helper={helper['name']} is stopped at a question; nothing is recorded. "
              f"Answer it in its pane, then wait again.\n{screen}")
        return 3
    content = result_of(log, helper, saved, a.dispatch)
    status, reason = (("ok", None) if content is not None else ("abandoned", "helper gone, no result file")
                      if state == "gone" else ("fail", "no result file"))
    if screen and content is None:
        say(f"{helper['name']} stopped without a result file. The end of its screen:\n" + "\n".join(screen.rstrip().split("\n")[-20:]))
    ended = collect(log, saved, origin, dispatch, agent, helper, row, status, reason, content)
    if state != "gone" and ended:  # an end not on record is collected again, from this helper
        try:
            marspot("helper", "stop", helper["name"], "--json")
        except MarspotError as e:
            say(f"{helper['name']} could not be stopped ({e.code}): {e}")
    return report(log, saved, origin, dispatch)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
