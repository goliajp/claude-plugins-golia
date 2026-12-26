"""One piece of work is started once (hardev agent launch --work/--rev, hardev agent cancel, hardev agent wait).

A helper dispatch names its work (`work`), the requirement's version (`rev`) and the sha256 of its task file
(`contentSha`). The work id is --work, else `<project>.<round>.<step>-<type>`; a dispatch with neither is its own work
and is never compared with another. Every reading of the log that decides whether to start, register, cancel or end a
dispatch is made under the flock of rotation-state/results/, the lock `wait` collects under; starting the helper is
not."""
import hashlib
import os
import re
import sys
import time

from dispatch_audit import read_events
from helper_lib import NO_FILE, STOP, MarspotError, by_id, ending, find_dispatch, find_start, helper_rows, kept_result, labelled, marspot, \
    read_file, record, round_of
from review_identity import fields
from tables_lib import project_name
from work_lock import locked
from work_marks import UNSEEN_LIMIT, mark_ending, planned_end, seen, unmark_ending, unseen

# marspot's state of a start by dispatch id. Its name and answer are not settled with marspot yet: they live here only
QUERY = ("helper", "status")
STATES = ("queued", "starting", "running", "absent")
WAITING = ("queued", "starting")
WORK = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
LAUNCHING = 120  # seconds after its dispatch in which a launch may still be on its way to agent.start
QUOTA_ENDS = ("no_account", "limit_count", "limit_rate")  # ends after which the launch may run again later


def sha_of(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def work_of(a, round_id, ident):
    """(work id, whether it is compared with the work's other dispatches)"""
    if a.work:
        return a.work, True
    if a.step:
        project = os.environ.get("ROTATION_PROJECT_NAME") or project_name()
        return f"{project}.{round_id}.{a.step}-{a.type}", True
    return ident, False


def dispatches(events, work):
    """the allowed helper dispatches of a work, each with how it ended"""
    return [dict(e["dispatch"], ended=ending(events, e["dispatch"]["id"]), rotationId=e.get("rotationId"))
            for e in events if e.get("kind") == "agent.dispatch" and fields(e.get("dispatch")).get("via") == "helper"
            and e["dispatch"].get("decision") == "allow" and e["dispatch"].get("work") == work]


def top_rev(events, work):
    """the rev of a launch that names none: the work's highest so far, so a new try of a revised step needs no count"""
    return max((d.get("rev") or 1 for d in dispatches(events, work)), default=1)


def lower_rev_of(events, work, sha):
    """the rev below the work's highest that has this task file, when the highest has not: a launch that names no rev
    would put the old requirement's verdict under the new one. None when there is none"""
    revs = {d.get("rev") or 1 for d in dispatches(events, work) if d.get("contentSha") == sha}
    return max(revs) if revs and top_rev(events, work) not in revs else None


def judge(events, work, rev, attempt, sha):
    """what a launch of this work, rev, try and content does: (go | exists | conflict | refuse | stale, detail)"""
    known = dispatches(events, work)
    top = max((d.get("rev") or 1 for d in known), default=rev)
    if rev < top:
        return "refuse", f"rev {rev} is below rev {top} of {work}"
    if any(d.get("rev") == rev and d["ended"] == ("abandoned", "cancelled") for d in known) or any(
            e.get("kind") == "dispatch.quota" and fields(e.get("quota")).get("decision") == "cancelled"
            and e["quota"].get("work") == work and e["quota"].get("rev") == rev for e in events):
        return "refuse", f"rev {rev} of {work} was cancelled: launch it with a higher --rev"
    same = [d for d in known if d.get("rev") == rev and d.get("attempt") == attempt]
    # an abandoned or failed dispatch gave no result: it is no content to keep to
    if other := next((d for d in same if d["ended"] in (None, ("ok", None)) and d.get("contentSha") != sha), None):
        return "conflict", other
    if live := [d for d in same if d["ended"] is None]:
        return "exists", live[-1]
    if old := [d for d in known if (d.get("rev") or 1) < rev and d["ended"] is None]:
        return "stale", old
    return "go", None


def status_of(ident):
    """marspot's state of the start labelled `ident`, `unsupported` when this marspot cannot tell; MarspotError when
    it does not answer"""
    try:
        state = marspot(*QUERY, ident, "--json").get("state")
    except MarspotError as e:
        if e.code == "unsupported":
            return "unsupported"
        raise
    if state not in STATES:
        raise MarspotError("no_answer", f"{' '.join(QUERY)} {ident}: state {state!r}")
    return state


def by_label(ident):
    """the helper that is there under this label; a closed one is none"""
    return labelled(helper_rows()[0], ident)


def keep_draft(state_dir, ident, row):
    """copy what the helper has written so far, since marspot deletes its files when it stops it; of a closed one, the
    result marspot kept, when it is unchanged. One that is there and cannot be taken is named"""
    content, why = kept_result(row) if row.get("state") == "closed" else read_file(row.get("result_path"))
    if content is not None:
        keep(os.path.join(state_dir, "results", ident + ".md"), content)
    elif why != NO_FILE:
        print(f"{ident}: no draft is kept: {why}", file=sys.stderr)


def keep(saved, content):
    with open(saved + ".part", "wb") as f:
        f.write(content)
    os.replace(saved + ".part", saved)


def stop_row(state_dir, ident, row):
    """keep its draft, stop it and see it gone from the list, or closed in it: None, or why it is still there"""
    keep_draft(state_dir, ident, row)
    try:
        marspot("helper", "stop", row["name"], "--json")
    except MarspotError as e:
        if e.code != "no_such_pane":
            return f"{row['name']} could not be stopped ({e.code}: {e})"
    present, closed = map(by_id, helper_rows())
    if str(row["id"]) in present:
        return f"{row['name']} is still in marspot's list after its stop"
    if kept := closed.get(str(row["id"])):
        keep_draft(state_dir, ident, kept)  # it may have written more since the draft was copied
    return None


def end_abandoned(event, reason, agent_id=None):
    d = event["dispatch"]
    agent = {"name": f"{d['type']}-{d['id']}", "role": d["role"], "model": d["model"], "via": "helper",
             "status": "abandoned", "reason": reason}
    if agent_id:
        agent["id"] = agent_id
    return record("agent.end", round_of(event), dispatch={"id": d["id"]}, hook=STOP, agent=agent)


def stop_dispatch(log, state_dir, ident, reason):
    """with the lock held: stop the open dispatch's helper, or its queued start, and end it abandoned for `reason`.
    None, or why it could not be confirmed gone (then nothing is recorded)"""
    events = read_events(log)
    event = find_dispatch(events, ident)
    if ending(events, ident) is not None:
        return None
    agent = find_start(events, ident)
    mark_ending(state_dir, ident, reason)
    why, row = halt(state_dir, ident, event, agent)
    if why:
        unmark_ending(state_dir, ident)
        return why
    if end_abandoned(event, reason, agent["id"] if agent else f"marspot-{row['id']}" if row else None) != 0:
        return f"the end of {ident} could not be recorded"
    unmark_ending(state_dir, ident)
    return None


def rows_of(ident, agent):
    """the dispatch's row among the helpers that are there, and among the closed ones; None for each without one"""
    return tuple(by_id(rows).get(agent["helper"]["id"] if agent else None) or labelled(rows, ident) for rows in helper_rows())


def halt(state_dir, ident, event, agent):
    """stop the dispatch's helper or queued start: (None, the row stopped or found closed, or None), or (why it is not
    confirmed gone, None)"""
    try:
        row, gone = rows_of(ident, agent)
        if row is None and gone:
            keep_draft(state_dir, ident, gone)
            return None, gone
        state = status_of(ident) if row is None else None
        if state not in (None, "running"):
            seen(state_dir, ident)
        if state in WAITING:
            try:
                marspot("helper", "stop", ident, "--json")
            except MarspotError as e:
                if e.code != "no_such_pane":
                    return f"the queued start of {ident} could not be cancelled ({e.code}: {e})", None
            row = by_label(ident)  # it may have left the queue as it was cancelled
        elif state == "running" and (row := by_label(ident)) is None:  # it may have come up since the list was read
            if unseen(state_dir, ident) < UNSEEN_LIMIT:
                return f"marspot reports the start of {ident} as running and lists no helper for it: try again", None
            # as for `wait`: after that many answers in a row it is taken as gone, and stop_late stops it if it comes
        elif state == "unsupported" and not agent and time.time() - event["ts"] < LAUNCHING:
            # a start that timed out may still come up, and this marspot cannot say whether it will
            return (f"{ident} has no helper yet and this marspot cannot tell whether its start is still on its way: "
                    f"try again {LAUNCHING} s after the dispatch"), None
        if row is not None and (why := stop_row(state_dir, ident, row)):
            return why, None
        if row is None and (gone := rows_of(ident, agent)[1]):  # it was just being closed as the list was read
            keep_draft(state_dir, ident, gone)
            return None, gone
    except MarspotError as e:
        return f"marspot does not answer ({e.code}): {e}", None
    return None, row


def stop_late(log, state_dir, ident):
    """with the dispatch ended and never registered (its start timed out, then it was cancelled or went stale), stop a
    helper that came up under its label after all: None, or why it is still running"""
    with locked(state_dir):
        events = read_events(log)
        if ending(events, ident) is None or find_start(events, ident) is not None:
            return None
        row = by_label(ident)
        return stop_row(state_dir, ident, row) if row else None


def adopt(dispatch):
    """a launch cut off between marspot's answer and agent.start: the helper, there or closed since, still carries the
    dispatch id as its label"""
    present, closed = helper_rows()
    row = labelled(present, dispatch["id"]) or labelled(closed, dispatch["id"])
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


def registered(log, state_dir, event):
    """the dispatch's agent, registered now from the helper that carries its label when its launch did not get that far;
    None when there is none or the dispatch has ended meanwhile"""
    ident = event["dispatch"]["id"]
    with locked(state_dir):
        events = read_events(log)
        if (agent := find_start(events, ident)) or ending(events, ident) is not None:
            return agent
        agent = adopt(event["dispatch"])
        if agent:
            record("agent.start", round_of(event), agent=agent, dispatch={"id": ident})
        return agent


def unfound(log, state_dir, event, age, launching):
    """a dispatch whose helper is not in the list: (exit code, message) while it may still come, None once its end
    is recorded. MarspotError when marspot does not answer"""
    ident = event["dispatch"]["id"]
    state = status_of(ident)
    if state == "running":
        with locked(state_dir):
            count = unseen(state_dir, ident)
        if count < UNSEEN_LIMIT:
            return 6, f"marspot reports the start of {ident} as running and lists no helper for it: wait again"
    else:
        with locked(state_dir):
            seen(state_dir, ident)
    if state in WAITING:
        return 6, f"marspot reports the start of {ident} as {state}: wait again"
    if age < launching:
        return 6, f"{ident} is not registered yet and its launch may still be running: wait again"
    if any(rows_of(ident, None)):  # it was just coming up, or being closed, as the list was read
        return 6, f"marspot lists the helper of {ident} now: wait again"
    with locked(state_dir):
        if ending(read_events(log), ident) is None:
            end_abandoned(event, planned_end(state_dir, ident) or "launch cut off")
            unmark_ending(state_dir, ident)
    return None
