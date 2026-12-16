"""Validate a receipt against the ready, return, merge and manager report chain."""

import re
import subprocess
import sys
from os import environ

from bundle_lib import all_events
from dispatch_lib import manager_session
from step_lib import read_events


def latest(events, kind, predicate):
    return next((row for row in reversed(events) if row["kind"] == kind and predicate(row)), None)


def checked_lane_acceptance(record, path):
    own = read_events(path)
    if problem := acceptance_problem(record, own):
        print(f"lane accept: {problem}", file=sys.stderr)
        return [], 3
    receipt = record["acceptance"]
    existing = latest(own, "lane.accepted",
                      lambda e: e.get("tag") == record["tag"] and (e.get("acceptance") or {}).get("returned") == receipt["returned"])
    return ([] if existing else [record]), 0


def acceptance_problem(record, own):
    tag = record["tag"]
    receipt = record["acceptance"]
    old = receipt["replaces"]
    link = re.fullmatch(r"lane/([a-z0-9-]+)/(r-[0-9]+-[0-9a-f]+)", tag)
    prior = re.fullmatch(r"lane/([a-z0-9-]+)/(r-[0-9]+-[0-9a-f]+)", old)
    if not link or not prior or link[1] != prior[1] or link[2] == prior[2]:
        return "use two different ready tags from the same source lane"
    events = all_events()
    ready = latest(events, "lane.ready", lambda e: e.get("tag") == tag and e["_lane"] == link[1])
    original = latest(events, "lane.ready", lambda e: e.get("tag") == old and e["_lane"] == prior[1])
    returned = latest(own, "lane.returned", lambda e: e.get("tag") == old)
    merge = latest(own, "lane.merge.end", lambda e: e.get("tag") == tag)
    done = latest(own, "rotation.end", lambda e: e.get("rotationId") == receipt["rid"] and e.get("trigger") == "self")
    if not ready or not original or not returned or not merge or not done:
        return "the ready, returned, merged and closed round records are required"
    if (ready.get("ready") or {}).get("rid") != link[2] or (original.get("ready") or {}).get("rid") != prior[2]:
        return "the ready receipts must name their own source rounds"
    if (ready.get("ts") or 0) < (returned.get("ts") or 0) or latest(own, "lane.returned", lambda e: e.get("tag") == tag):
        return "the replacement must be from after the return and still accepted for integration"
    bound = {rid: {e["rplan"]["bundle"] for e in events if e["_lane"] == link[1] and e["kind"] == "rplan.start"
                   and e.get("rotationId") == rid and (e.get("rplan") or {}).get("bundle")}
             for rid in (link[2], prior[2])}
    shared = bound[link[2]] & bound[prior[2]]
    if len(shared) != 1:
        return "the old and replacement ready rounds must share one bound bundle"
    bundle, = shared
    met = latest(events, "bundle.close", lambda e: e["_lane"] == link[1] and e.get("rotationId") == link[2]
                 and (e.get("bundle") or {}).get("id") == bundle and e["bundle"].get("result") == "met")
    ready_head = (ready.get("ready") or {}).get("head")
    if not met or not ready_head or not (met.get("head") or "").startswith(ready_head):
        return "the replacement bundle needs a met reading at the replacement ready head"
    git = [environ["ROTATION_BUNDLE_VCS"], "-C", environ["AUTORUN_EVENT_PROJECT"]]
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
    return None
