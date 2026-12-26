#!/usr/bin/env python3
"""Wait for a helper dispatch, then collect its result and record what it ran on (agent_helper.sh wait)."""
import argparse
import hashlib
import json
import os
import sys
import time

from dispatch_audit import CHECK_KINDS, checked_ids, read_events
from dispatch_lib import compare
from helper_draft import accepted, draft_of, is_review, leave, show, unfinished
from helper_lib import OUTSIDE, STOP, MarspotError, by_id, causes_in, ending, find_dispatch, find_start, helper_rows, marspot, \
    outcome, record, result_of, verdict_in, vouched_copy
import plan_review
from review_accounting import Reviews
from review_append import current_round, round_end
from review_identity import reviewer_type
from transcript_lib import find_transcript
from wait_ends import Caller, OwnEvents
from wait_poll import follow, poll, say
from wait_share import SLOWEST, Seat
from work_lib import LAUNCHING, keep, locked, registered, stop_late, unfound
from work_marks import planned_end, unmark_ending

EXITS = {"ok": 0, "fail": 1, "abandoned": 4, "late": 5}
REASONS = {"cancelled": 4, "stale": 5}  # an abandoned dispatch ended by cancel, or by a launch of a higher rev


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


def write_end(origin, dispatch, agent, ran, status, reason, log, content):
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
    act, path = ran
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


def collect(log, saved, origin, dispatch, agent, ran, closed, status, reason, content):
    """keep the result and record the end once, whichever of several waits gets here first"""
    state_dir = os.path.dirname(os.path.dirname(saved))
    with locked(state_dir):
        if outcome(read_events(log), dispatch["id"]) is None:
            if (status == "abandoned" or closed) and (planned := planned_end(state_dir, dispatch["id"])):
                status, reason = "abandoned", planned  # a cancel or a higher rev stopped it and was cut off before recording the end
            if content is not None:
                keep(saved, content)
            write_end(origin, dispatch, agent, ran, status, reason, log, content)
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
    if why and why not in REASONS:
        say(f"no result is collected: {why}")
    check = next((e for e in events if e.get("kind") in CHECK_KINDS and (e.get("check") or {}).get("dispatch") == ident), None)
    if check:
        c = check["check"]
        ran = f"{c['actual'].get('model')} {c['actual'].get('effort')}"
        print(f"{check['kind']}: expected {c['expected']['model']} {c['expected']['effort']}, ran on {ran}"
              + (f" ({c['reason']})" if c.get("reason") else ""))
    if ended == "late":
        say(f"round {origin} closed before the helper finished: its result is kept, its verdict does not count")
    elif ended == "ok" and is_review(dispatch):
        if not (plan_review.concluded(events, ident) if dispatch.get("plan") else Reviews(events, origin).outcomes.get(ident)):
            say("the result does not start with `REVIEW pass n=0` or `REVIEW changes n=<findings>`: no verdict is "
                "recorded and the review does not count; launch another")
    return REASONS.get(why) or EXITS.get(ended, 1)


def accept(log, state_dir, saved, origin, dispatch, draft):
    """collect the draft of a closed helper as its result: somebody has read it"""
    content = accepted(saved, draft)
    if content is None:
        return 1
    agent = find_start(read_events(log), dispatch["id"])
    if collect(log, saved, origin, dispatch, agent, (draft["actual"], draft["transcript"]), True, "ok", None, content):
        Seat(state_dir, dispatch["id"]).clear()
    return report(log, saved, origin, dispatch)


def main(argv):
    log, state_dir, *rest = argv
    caller = Caller()
    p = argparse.ArgumentParser(prog="hardev agent wait")
    p.add_argument("dispatch")
    p.add_argument("--interval", type=float, default=15, metavar="SECONDS", help=f"at first; {SLOWEST} at most")
    p.add_argument("--accept", action="store_true", help="collect the draft of a closed helper, once you have read it")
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
    if draft := draft_of(events, a.dispatch):
        return accept(log, state_dir, saved, origin, dispatch, draft) if a.accept else show(saved, dispatch, draft)
    if a.accept:
        say(f"{a.dispatch} has no draft to accept: wait for it without --accept")
        return 2
    try:
        agent = registered(log, state_dir, event)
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
    own, seat = OwnEvents(log, a.dispatch), Seat(state_dir, a.dispatch)
    state = follow(seat, a.dispatch, a.interval, own.ended, caller)
    if state is None:
        state, row, screen = poll(helper, a.interval, lambda: result_of(own.read(), helper, saved, a.dispatch)[0] is not None,
                                  own.ended, caller, seat)
    if state == "ended":
        seat.clear()
        return report(log, saved, origin, dispatch)
    if state == "left":
        say(f"{helper['name']} is still at work and nothing is recorded yet: run the same command again to collect it")
    if state == "undelivered":
        say(f"{helper['name']} is still starting and marspot gives no budget for it: the budget was NOT extended and nothing "
            f"is recorded. Look at it with `marspot-peer pane read {helper['name']}`, close it with `marspot-peer helper stop "
            f"{helper['name']}`, then run the same command again")
    if state in ("unreachable", "left", "undelivered"):
        return 6
    if state == "prompt":
        print(f"PROMPT dispatch={a.dispatch} helper={helper['name']} is stopped at a question; nothing is recorded. "
              f"Answer it in its pane, then wait again.\n{screen}")
        return 3
    caller.gone()  # a dead caller's pipe is let go of before anything is recorded
    row, closed = row or {}, (row or {}).get("state") == "closed"
    content, why = result_of(own.read(), helper, saved, a.dispatch, row if closed else None)
    if content is None and not closed:  # it may have been closed, and its file moved, since marspot's last answer
        try:
            present, gone = map(by_id, helper_rows())
        except MarspotError as e:
            say(f"marspot does not answer ({e.code}): {e}")
            return 6
        if closed := helper["id"] in gone:
            state, row = "gone", {**row, **gone[helper["id"]]}
            content, why = result_of(own.read(), helper, saved, a.dispatch, row)
        elif state == "gone" and helper["id"] in present:
            say(f"marspot lists {helper['name']} again: wait again")
            return 6
    ran = ran_on(dispatch, helper, row)
    if state == "gone" and content is not None and vouched_copy(own.read(), a.dispatch, saved) is None:
        draft, how = unfinished(dispatch, row, seat.seen(), content)
        say(f"{helper['name']} is closed: {how}")
        if draft and leave(log, saved, event, content, draft, how, ran):
            events = read_events(log)
            if outcome(events, a.dispatch) is None and (known := draft_of(events, a.dispatch)):
                return show(saved, dispatch, known)
            return report(log, saved, origin, dispatch)
    status, reason = (("ok", None) if content is not None else ("abandoned", f"helper gone, {why}") if state == "gone"
                      else ("fail", why))
    if screen and content is None:
        say(f"{helper['name']} stopped without a result file. The end of its screen:\n" + "\n".join(screen.rstrip().split("\n")[-20:]))
    ended = collect(log, saved, origin, dispatch, agent, ran, closed, status, reason, content)
    if ended:
        seat.clear()
    if state != "gone" and ended:  # an end not on record is collected again, from this helper
        try:
            marspot("helper", "stop", helper["name"], "--json")
        except MarspotError as e:
            say(f"{helper['name']} could not be stopped ({e.code}): {e}")
    return report(log, saved, origin, dispatch)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
