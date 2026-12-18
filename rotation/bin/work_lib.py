"""One piece of work is started once (hardev agent launch --work/--rev, hardev agent cancel, hardev agent wait).

A helper dispatch names its work (`work`), the requirement's version (`rev`) and the sha256 of its task file
(`contentSha`). The work id is --work, else `<project>.<round>.<step>-<type>`; a dispatch with neither is its own work
and is never compared with another. Every reading of the log that decides whether to start, register, cancel or end a
dispatch is made under the flock of rotation-state/results/, the lock `wait` collects under; starting the helper is
not."""
import contextlib
import fcntl
import hashlib
import os
import re

from dispatch_audit import read_events
from helper_lib import STOP, MarspotError, ending, find_dispatch, find_start, listed, marspot, record
from review_identity import fields
from tables_lib import project_name

# marspot's state of a start by dispatch id. Its name and answer are not settled with marspot yet: they live here only
QUERY = ("helper", "status")
STATES = ("queued", "starting", "running", "absent")
WAITING = ("queued", "starting")
WORK = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


@contextlib.contextmanager
def locked(state_dir):
    results = os.path.join(state_dir, "results")
    os.makedirs(results, exist_ok=True)
    fd = os.open(results, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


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


def judge(events, work, rev, attempt, sha):
    """what a launch of this work, rev, try and content does: (go | exists | conflict | refuse | stale, detail)"""
    known = dispatches(events, work)
    top = max((d.get("rev") or 1 for d in known), default=rev)
    if rev < top:
        return "refuse", f"rev {rev} is below rev {top} of {work}"
    if any(d.get("rev") == rev and d["ended"] == ("abandoned", "cancelled") for d in known):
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
    return next((r for r in listed().values() if r.get("label") == ident), None)


def keep_draft(state_dir, ident, row):
    """copy what the helper has written so far: marspot deletes its files when it stops it"""
    path = row.get("result_path") or ""
    if not os.path.isfile(path):
        return
    saved = os.path.join(state_dir, "results", ident + ".md")
    with open(path, "rb") as f:
        content = f.read()
    with open(saved + ".part", "wb") as f:
        f.write(content)
    os.replace(saved + ".part", saved)


def stop_row(state_dir, ident, row):
    """keep its draft, stop it and see it gone from the list: None, or why it is still there"""
    keep_draft(state_dir, ident, row)
    try:
        marspot("helper", "stop", row["name"], "--json")
    except MarspotError as e:
        if e.code != "no_such_pane":
            return f"{row['name']} could not be stopped ({e.code}: {e})"
    if str(row["id"]) in listed():
        return f"{row['name']} is still in marspot's list after its stop"
    return None


def end_abandoned(event, reason, agent_id=None):
    d = event["dispatch"]
    agent = {"name": f"{d['type']}-{d['id']}", "role": d["role"], "model": d["model"], "via": "helper",
             "status": "abandoned", "reason": reason}
    if agent_id:
        agent["id"] = agent_id
    return record("agent.end", event.get("rotationId"), dispatch={"id": d["id"]}, hook=STOP, agent=agent)


def stop_dispatch(log, state_dir, ident, reason):
    """with the lock held: stop the open dispatch's helper, or its queued start, and end it abandoned for `reason`.
    None, or why it could not be confirmed gone (then nothing is recorded)"""
    events = read_events(log)
    event = find_dispatch(events, ident)
    if ending(events, ident) is not None:
        return None
    agent = find_start(events, ident)
    try:
        rows = listed()
        row = rows.get(agent["helper"]["id"]) if agent else None
        row = row or by_label(ident)
        if row is None and status_of(ident) in WAITING:
            try:
                marspot("helper", "stop", ident, "--json")
            except MarspotError as e:
                if e.code != "no_such_pane":
                    return f"the queued start of {ident} could not be cancelled ({e.code}: {e})"
            row = by_label(ident)  # it may have left the queue as it was cancelled
        if row is not None and (why := stop_row(state_dir, ident, row)):
            return why
    except MarspotError as e:
        return f"marspot does not answer ({e.code}): {e}"
    if end_abandoned(event, reason, agent["id"] if agent else f"marspot-{row['id']}" if row else None) != 0:
        return f"the end of {ident} could not be recorded"
    return None


def registered(log, state_dir, event, adopt):
    """the dispatch's agent, registered now from the helper `adopt` finds when its launch did not get that far;
    None when there is none or the dispatch has ended meanwhile"""
    ident = event["dispatch"]["id"]
    with locked(state_dir):
        events = read_events(log)
        if (agent := find_start(events, ident)) or ending(events, ident) is not None:
            return agent
        agent = adopt(event["dispatch"])
        if agent:
            record("agent.start", event.get("rotationId"), agent=agent, dispatch={"id": ident})
        return agent


def unfound(log, state_dir, event, age, launching):
    """a dispatch whose helper is not in the list: (exit code, message) while it may still come, None once its end
    is recorded. MarspotError when marspot does not answer"""
    ident = event["dispatch"]["id"]
    state = status_of(ident)
    if state in WAITING or state == "running":
        return 6, f"marspot reports the start of {ident} as {state}: wait again"
    if age < launching:
        return 6, f"{ident} is not registered yet and its launch may still be running: wait again"
    with locked(state_dir):
        if ending(read_events(log), ident) is None:
            end_abandoned(event, "launch cut off")
    return None
