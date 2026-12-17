"""Validate corrections of lane returns while the writing lane's event log is locked."""

import os
import re
import subprocess
import sys

from bundle_lib import LANE, all_events
from manager_auth import legacy_record_manager
from round_state import RoundState, delivered_tags, returns_of
from step_lib import read_events

TAG = r"lane/([a-z0-9-]+)/(r-[0-9]+-[0-9a-f]+)"
VERBS = {"lane.return.withdrawn": "withdraw", "lane.return.moved": "move-return", "lane.delivered": "deliver"}


def refuse(kind, reason, code=3):
    print(f"lane {VERBS[kind]}: {reason}", file=sys.stderr)
    return [], code


def predates(kind, tag):
    verb = "withdrawn" if kind == "lane.return.withdrawn" else "moved"
    return refuse(kind, f"the return of {tag} predates event ids (kernel 2.6.0) and cannot be {verb}")


def withdrawn(record, own):
    kind, tag = record["kind"], record["tag"]
    link = re.fullmatch(TAG, tag)
    if not link or not any(e.get("kind") == "lane.returned" and e.get("tag") == tag for e in own):
        return refuse(kind, f"{tag} has no recorded return in this lane's log "
                            "(a return is withdrawn by the lane that recorded it)")
    mine = [r for r in returns_of(all_events(), link[1]) if r.tag == tag and r.event.get("_lane") == LANE]
    pending = [r for r in mine if r.state == "open"]
    if pending:
        item = pending[-1]
        if not item.id:
            return predates(kind, tag)
        record["withdrawal"]["returned"] = item.id
        return [record], 0
    if not mine:
        return refuse(kind, f"{tag} has no unsettled return in this lane's log")
    last = mine[-1]
    if last.state == "withdrawn":
        print(f"lane withdraw: the return of {tag} is already withdrawn ({last.settled_by})", file=sys.stderr)
        return [], 0
    return refuse(kind, f"the return of {tag} was already settled by {last.settled_by}")


def moved(record):
    kind, tag = record["kind"], record["tag"]
    move = record["move"]
    link = re.fullmatch(TAG, tag)
    events = all_events()
    if not link or link[1] != LANE or tag not in delivered_tags(events, LANE):
        return refuse(kind, f"{tag} is not a delivered tag of lane {LANE}")
    pending = [r for r in returns_of(events, LANE) if r.tag == tag and r.state == "open"]
    if not pending:
        return refuse(kind, f"{tag} has no unsettled return (never returned, withdrawn, accepted, "
                            "or settled by bundle close unmet)")
    item = pending[-1]
    if not item.id:
        return predates(kind, tag)
    target = move.get("to") or ""
    bundle = RoundState([e for e in events if e.get("_lane") == LANE]).bundles.get(target)
    if not bundle or not bundle.version:
        return refuse(kind, f"no accepted bundle {target} in lane {LANE}")
    if bundle.protocol != 2:
        return refuse(kind, f"{target} is a legacy bundle; returns are tracked only on v2 bundles. Convert it first: "
                            f"edit its page to the v2 fields and run hardev --lane {LANE} bundle revise {target} "
                            "--basis '<why>'")
    if item.holders == {target}:
        return [], 0
    move["returned"] = item.id
    return [record], 0


def delivery_problem(tag, own):
    """(problem, the lane.held to deliver); neither when the tag is delivered already"""
    link = re.fullmatch(TAG, tag)
    held = next((e for e in reversed(own) if e.get("kind") == "lane.held" and e.get("tag") == tag), None)
    if not link or link[1] != LANE or not held:
        return f"{tag} was not closed without delivery in lane {LANE}", None
    if tag in delivered_tags(all_events(), LANE):
        return None, None
    head = (held.get("held") or {}).get("head") or ""
    ref = subprocess.run([os.environ["ROTATION_BUNDLE_VCS"], "-C", os.environ["AUTORUN_EVENT_PROJECT"], "rev-parse",
                          "--verify", f"refs/tags/{tag}^{{commit}}"], capture_output=True, text=True)
    if not head or ref.returncode or not ref.stdout.strip().startswith(head):
        return f"{tag} no longer points at the head it was closed at ({head or '?'})", None
    return None, held


def delivered(record, own):
    kind, tag = record["kind"], record["tag"]
    line = record.pop("inboxLine", None)
    problem, held = delivery_problem(tag, own)
    if problem:
        return refuse(kind, problem)
    if not held:
        print(f"lane deliver: {tag} is already delivered", file=sys.stderr)
        return [], 0
    from review_append import ancillary

    record["delivery"]["held"] = held["id"]
    body = held.get("held") or {}
    ready = {key: body.get(key) for key in ("rid", "head", "commits", "gate", "mergedFrom")}
    ready.update(inboxLine=line, handoff=body.get("handoff"), delivery="manual", deliveredBy=record["id"])
    row = ancillary(record, "lane.ready", "ready", ready)
    row["tag"] = tag
    return [record, row], 0


def checked_return(record, path):
    own = read_events(path)
    if not record.get("managerStart") and (problem := legacy_record_manager(record, own)):
        print(f"manager: {problem}", file=sys.stderr)
        return [], 2
    if record["kind"] == "lane.return.withdrawn":
        return withdrawn(record, own)
    if record["kind"] == "lane.delivered":
        return delivered(record, own)
    return moved(record)


if __name__ == "__main__":
    # deliver-check LOG TAG: the checks of hardev lane deliver before its inbox row is written
    own_events = read_events(sys.argv[2])
    problem = legacy_record_manager({}, own_events)
    if problem:
        print(f"manager: {problem}", file=sys.stderr)
        sys.exit(2)
    problem, held = delivery_problem(sys.argv[3], own_events)
    if problem:
        print(f"lane deliver: {problem}", file=sys.stderr)
        sys.exit(3)
    print((held.get("held") or {}).get("handoff") or "" if held else "delivered")
