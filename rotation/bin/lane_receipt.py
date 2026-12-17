"""Validate a receipt against the ready, return, merge and manager report chain."""

import re
import subprocess
import sys
from os import environ

from bundle_lib import LANE, all_events
from dispatch_lib import manager_session
from round_state import RoundState, delivered_tags, returns_of
from step_lib import read_events


def latest(events, kind, predicate):
    return next((row for row in reversed(events) if row["kind"] == kind and predicate(row)), None)


TAG = r"lane/([a-z0-9-]+)/(r-[0-9]+-[0-9a-f]+)"


def checked_lane_acceptance(record, path):
    own = read_events(path)
    receipt = record["acceptance"]
    prior = re.fullmatch(TAG, receipt["replaces"])
    if prior:
        returns = returns_of(all_events(), prior[1])
        pending = [r for r in returns if r.tag == receipt["replaces"] and r.state == "open"
                   and r.event.get("_lane") == LANE]
        if not pending and latest(own, "lane.accepted", lambda e: e.get("tag") == record["tag"] and (
                e.get("acceptance") or {}).get("replaces") == receipt["replaces"]):
            return [], 0
    if problem := acceptance_problem(record, own):
        print(f"lane accept: {problem}", file=sys.stderr)
        return [], 3
    existing = latest(own, "lane.accepted",
                      lambda e: e.get("tag") == record["tag"] and (e.get("acceptance") or {}).get("returned") == receipt["returned"])
    return ([] if existing else [record]), 0


def settled_problem(old, returns):
    mine = [r for r in returns if r.tag == old and r.event.get("_lane") == LANE]
    if not mine:
        return f"{old} has no recorded return"
    last = mine[-1]
    if last.state == "withdrawn":
        return f"the return of {old} was withdrawn by {last.settled_by}; there is nothing to accept"
    if last.state == "unmet":
        return f"the return of {old} was settled by {last.settled_by}"
    return f"the return of {old} was already accepted by {last.settled_by}"


def met_problem(events, lane, bundle, tag, ready, git):
    rid = (ready.get("ready") or {}).get("rid")
    state = RoundState([e for e in events if e["_lane"] == lane])
    current = state.bundles.get(bundle)
    version = current.version if current else ""
    met, revised = None, False
    for e in events:
        body = e.get("bundle") or {}
        if e["_lane"] != lane or body.get("id") != bundle:
            continue
        if e["kind"] == "bundle.close" and e.get("rotationId") == rid and body.get("result") == "met":
            met, revised = e, False
        elif e["kind"] == "bundle.revise" and met:
            revised = True
    if not met or revised:
        return f"{bundle} has no met close in round {rid}", None
    target = subprocess.run([*git, "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}"],
                            capture_output=True, text=True).stdout.strip()
    head = met.get("head") or ""
    if not target or not head or subprocess.run([*git, "merge-base", "--is-ancestor", head, target],
                                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        return f"the met close of {bundle} (head {head[:9] or '?'}) is not an ancestor of the ready head {target[:9] or '?'}", None
    reading = next((e for e in reversed(events) if e["_lane"] == lane and e["kind"] == "bundle.reading"
                    and (e.get("bundle") or {}).get("id") == bundle and (e.get("bundle") or {}).get("sha256") == version
                    and e.get("head") == target), None)
    accepted = next((e["bundle"] for e in reversed(events) if e["_lane"] == lane
                     and e["kind"] in ("bundle.open", "bundle.revise") and (e.get("bundle") or {}).get("id") == bundle
                     and (e.get("bundle") or {}).get("sha256") == version), {})
    expect = accepted.get("expect")
    if reading:
        body = reading["bundle"]
        if body.get("reading") != expect or body.get("exit", 0) != 0:
            return f"{bundle} reads '{body.get('reading')}' at the ready head {target[:9]}, expected '{expect}'", None
    elif environ.get("ROTATION_SOURCE_BUNDLE_MODE") == "enforce":
        return f"lane {lane} is in enforce and has no reading of {bundle} at the ready head {target[:9]}", None
    return None, met


def acceptance_problem(record, own):
    tag = record["tag"]
    receipt = record["acceptance"]
    old = receipt["replaces"]
    link = re.fullmatch(TAG, tag)
    prior = re.fullmatch(TAG, old)
    if not link or not prior or link[1] != prior[1] or link[2] == prior[2]:
        return "use two different ready tags from the same source lane"
    events = all_events()
    delivered = delivered_tags(events, link[1])
    ready, original = delivered.get(tag), delivered.get(old)
    returns = returns_of(events, link[1])
    pending = [r for r in returns if r.tag == old and r.state == "open" and r.event.get("_lane") == LANE]
    merge = latest(own, "lane.merge.end", lambda e: e.get("tag") == tag)
    done = latest(own, "rotation.end", lambda e: e.get("rotationId") == receipt["rid"] and e.get("trigger") == "self")
    if not pending and ready and original:
        return settled_problem(old, returns)
    if not ready or not original or not pending or not merge or not done:
        return "the ready, returned, merged and closed round records are required"
    item = pending[-1]
    returned = item.event
    if (ready.get("ready") or {}).get("rid") != link[2] or (original.get("ready") or {}).get("rid") != prior[2]:
        return "the ready receipts must name their own source rounds"
    if (ready.get("ts") or 0) < (returned.get("ts") or 0) or any(
            r.tag == tag and r.state == "open" and r.event.get("_lane") == LANE for r in returns):
        return "the replacement must be from after the return and still accepted for integration"
    bound = RoundState([e for e in events if e["_lane"] == link[1]]).bound.get(link[2], {})
    shared = set(bound) & item.holders
    if len(shared) != 1:
        holders = ", ".join(sorted(item.holders)) or "no bundle"
        targets = ", ".join(sorted(bound)) or "no bundle"
        hint = ""
        if len(bound) == 1:
            hint = (f";\nmove it first: hardev --lane {link[1]} lane move-return {old} --to {targets}"
                    " --basis '<why>'")
        return f"the return of {old} is held by {holders}, but the replacement round {link[2]} is bound to {targets}{hint}"
    bundle, = shared
    git = [environ["ROTATION_BUNDLE_VCS"], "-C", environ["AUTORUN_EVENT_PROJECT"]]
    problem, met = met_problem(events, link[1], bundle, tag, ready, git)
    if problem:
        return problem
    for label, event in ((tag, ready), (old, original)):
        sha = (event.get("ready") or {}).get("head")
        ref = subprocess.run([*git, "rev-parse", "--verify", f"refs/tags/{label}^{{commit}}"],
                             capture_output=True, text=True)
        if not sha or ref.returncode or not ref.stdout.strip().startswith(sha):
            return "the ready heads must match the git tags"
    merged = merge.get("merge") or {}
    if (merged.get("status") != "ok" or not merged.get("commit") or merge.get("rotationId") != receipt["rid"]
            or own.index(merge) >= own.index(done)):
        return "the replacement must have merged successfully during the verified merging round"
    if not done.get("head") or subprocess.run([
        *git, "merge-base", "--is-ancestor",
        merged["commit"], done["head"]
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        return "the replacement merge commit is absent from the verified merging head"
    def manager_verified(event):
        session = event.get("managerSession")
        if environ.get("ROTATION_BUNDLE_MODE") == "enforce" and not event.get("managerProof"):
            return False
        return session and session == manager_session(own[:own.index(event)])

    verify = latest(own[own.index(done) + 1:], "manager.verify",
                    lambda e: ((e.get("manager") or {}).get("rid") or (
                        receipt["rid"] if e.get("rotationId") == done.get("next") else None
                    )) == receipt["rid"] and manager_verified(e))
    report = latest(own, "report.saved", lambda e: (e.get("report") or {}).get("rid") == receipt["rid"])
    checks = (verify.get("manager") or {}).get("checks", {}) if verify else {}
    if (not receipt["managerSession"] or receipt["managerSession"] != manager_session(own)
            or not report or any(checks.get(str(n)) != "pass" for n in range(1, 10))):
        return "the signing manager needs a saved report and nine passing checks"
    if not all(e.get("id") for e in (met, ready, original, returned, merge, report, verify)):
        return "the receipt's source events must have stable identifiers"
    receipt.update(bundle=bundle, met=met["id"], ready=ready["id"], replacesReady=original["id"], returned=returned["id"],
                   merge=merge["id"], report=report["id"], verify=verify["id"], verifiedBy=verify["managerSession"],
                   sourceRound=link[2], replacedRound=prior[2], head=done["head"])
    if item.moved_by:
        receipt["moved"] = item.moved_by
    return None
