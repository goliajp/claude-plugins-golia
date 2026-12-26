"""The result of a helper that was closed before anybody saw it finish: kept as a draft, never collected by itself.

What marspot keeps of a closed helper is the file as it was at that moment. It is collected only when the helper had
stopped with it before it was closed, and for a review only when it has its verdict line too: a helper also stops to wait
for input. Any other is copied to rotation-state/results/<dispatch id>.md and put on record as `agent.draft` with its
sha256 and what the helper ran on, and the dispatch stays open until somebody has read the draft: `wait --accept`
collects it, `cancel` leaves it a draft."""
import hashlib
import os
import shlex
import time

from dispatch_audit import read_events
from helper_lib import NO_FILE, hardev, read_file, record, round_of, verdict_in
from review_identity import fields
from wait_poll import say
from work_lib import keep, locked
from work_marks import planned_end

AT_WORK = ("preparing", "starting", "running")
DRAFT = 7  # the exit code of a wait that leaves a draft


def moment(at):
    return time.strftime("%Y-%m-%d %H:%M:%S %z", time.localtime(at))


def finished_first(row, seen, content):
    """(whether the helper had stopped with this result when it was closed, how that is known). What marspot says of it
    in the closed row (`closed_from`, with `idle_since_ms` for a stopped one; after 0.30.2) goes before what a wait saw
    last, `seen`: (state, when, sha256 of the result it had stopped with, or None) or None. A sighting is older than the
    close, and a stopped helper goes on when it is answered or its background command ends: it vouches only for the
    result that was there. The row's `stopped_ms` is when it was closed and tells nothing"""
    if "closed_from" in row:
        state = row["closed_from"]
        if state == "stopped":
            since = row.get("idle_since_ms")
            return True, "marspot has it stopped" + (f" since {moment(since / 1000)}" if isinstance(since, int) else "") + " when it was closed"
        if state in AT_WORK:
            return False, f"marspot has it {state} when it was closed"
        return False, f"marspot gives closed_from={state!r}, which this kernel does not know"
    if seen is None:
        return False, "no wait saw its state before it was closed"
    state, at, sha = seen
    how = f"a wait saw it last {state} at {moment(at)}"
    if state != "stopped":
        return False, how
    if sha is None:
        return False, f"{how}, with no result yet or at a question"
    if sha != hashlib.sha256(content).hexdigest():
        return False, f"{how}, and its result was changed after that"
    return True, f"{how}, with this result"


def is_review(dispatch):
    return dispatch["type"] == "reviewer-plan" and bool(dispatch["step"] or dispatch.get("plan"))


def unfinished(dispatch, row, seen, content):
    """(why the result of a closed helper is only a draft, or None, how its last state is known)"""
    finished, how = finished_first(row, seen, content)
    if not finished:
        return "not known to have finished before it was closed", how
    if is_review(dispatch) and verdict_in(content) is None:
        return "it does not start with `REVIEW pass n=0` or `REVIEW changes n=<findings>`", how
    return None, how


def draft_of(events, ident):
    """the draft on record for a dispatch: {sha, why, seen, actual, transcript}, or None"""
    return next((e["draft"] for e in events if e.get("kind") == "agent.draft"
                 and fields(e.get("dispatch")).get("id") == ident), None)


def leave(log, saved, event, content, why, how, ran):
    """keep the draft and put it on record once; False when a cancel or a higher rev was ending the dispatch, which its
    end then says"""
    ident, state_dir = event["dispatch"]["id"], os.path.dirname(os.path.dirname(saved))
    with locked(state_dir):
        if planned_end(state_dir, ident):
            return False
        if draft_of(read_events(log), ident) is None:
            keep(saved, content)
            actual, transcript = ran
            record("agent.draft", round_of(event), dispatch={"id": ident}, draft={
                "sha": hashlib.sha256(content).hexdigest(), "why": why, "seen": how, "actual": actual, "transcript": transcript})
    return True


def read_draft(saved, draft):
    """(the bytes of the draft on record, None), or (None, why the file is not that draft any more)"""
    content, why = read_file(saved)
    if why == NO_FILE:
        why = f"{saved} is gone"
    elif content is not None and hashlib.sha256(content).hexdigest() != draft["sha"]:
        content, why = None, f"{saved} is not the draft on record: it was changed"
    return content, why


def show(saved, dispatch, draft):
    """what is on record for a draft, and the two ways on; the exit code"""
    command = lambda *words: shlex.join(hardev("agent", *words))  # noqa: E731
    cancel = command("cancel", dispatch.get("work") or dispatch["id"])
    _, lost = read_draft(saved, draft)
    if lost:
        print(f"DRAFT dispatch={dispatch['id']} type={dispatch['type']} result=-\n"
              f"The helper was closed before it was known to have finished, and its draft cannot be accepted now: {lost}. No "
              f"verdict and no end is recorded.\n"
              f"End the work: {cancel}")
        return DRAFT
    print(f"DRAFT dispatch={dispatch['id']} type={dispatch['type']} result={saved}\n"
          f"The helper was closed and its result may be cut short: {draft['why']} ({draft['seen']}). No verdict and no end is recorded.\n"
          f"Read {saved}, then either\n"
          f"  it is whole, collect it: {command('wait', dispatch['id'], '--accept')}\n"
          f"  it is not, end the work: {cancel}")
    return DRAFT


def accepted(saved, draft):
    """the bytes of the draft on record, or None, said why, when the file is not that draft any more"""
    content, why = read_draft(saved, draft)
    if content is None:
        say(f"{why}. Nothing is recorded")
    return content
