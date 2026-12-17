"""Validate v2 bundle writes while the lane's event log is locked."""

import os
import subprocess
import sys

from manager_auth import legacy_record_manager
from review_append import ancillary
from round_context import state_for_log
from step_lib import read_events


def same_lane_head(record):
    command = [os.environ["AUTORUN_EVENT_VCS"], "-C", os.environ["AUTORUN_EVENT_PROJECT"],
               "rev-parse", "--verify", os.environ["AUTORUN_EVENT_REF"]]
    resolved = subprocess.run(command, capture_output=True, text=True)
    return resolved.returncode == 0 and resolved.stdout.strip() == record["head"]


def refuse(reason):
    print(f"bundle: {reason}", file=sys.stderr)
    return [], 2


def blocking(state, target):
    """why the other bundles keep TARGET from being opened or revised, one clause per bundle"""
    reasons = []
    for bundle in state.bundles.values():
        if bundle.id == target:
            continue
        if bundle.returned:
            tag = bundle.returned
            reasons.append(f"{bundle.id} has an unsettled return {tag}: bind its replacement round, move the return "
                           f"(hardev lane move-return {tag} --to {target} --basis …), have the merging lane withdraw "
                           f"it (hardev lane withdraw {tag} --basis …), or park {bundle.id}")
        elif bundle.status == "open":
            reasons.append(f"{bundle.id} is open: park it (hardev bundle park {bundle.id} --basis …) or close it first")
    return "; ".join(reasons)


def open_bundle(record, path):
    state = state_for_log(path)
    body = record["bundle"]
    if body["id"] in state.bundles:
        return refuse(f"{body['id']} already exists in this lane")
    if reason := blocking(state, body["id"]):
        return refuse(reason)
    accepted = {key: body[key] for key in ("id", "lane", "rounds", "sha256", "file")}
    return [record, ancillary(record, "bundle.accept", "bundle", accepted)], 0


def current_reading(events, bundle, version, head, rid=None):
    for row in reversed(events):
        body = row.get("bundle") or {}
        if (row["kind"] == "bundle.reading" and body.get("id") == bundle
                and body.get("sha256") == version and row.get("head") == head
                and (rid is None or row.get("rotationId") == rid)):
            return body
    return None


def checked_bundle(record, path):
    from review_append import current_round, observed_round

    verb = record["kind"]
    events = read_events(path)
    if (verb != "bundle.reading" and not record.get("managerStart")
            and (problem := legacy_record_manager(record, events))):
        return refuse(problem)
    if verb == "bundle.open":
        return open_bundle(record, path)
    state = state_for_log(path, events)
    body = record["bundle"]
    current = state.bundles.get(body["id"])
    if not current:
        return refuse(f"{body['id']} is not recorded in this lane")
    active = current_round()
    if (record.get("rotationId") or "") != active or observed_round(events, active) != active:
        return refuse("the round changed during the bundle operation")
    if verb == "bundle.revise":
        prior = next((e for e in reversed(events) if (e.get("bundle") or {}).get("id") == current.id
                      or (e.get("rplan") or {}).get("bundle") == current.id), {})
        if prior.get("kind") == verb and prior.get("bundle") == body:
            return [], 0
        if reason := blocking(state, current.id):
            return refuse(reason)
        return [record], 0
    if verb == "bundle.park":
        if current.status != "open" and not current.returned:
            return refuse(f"{current.id} is {current.status} and has no unsettled return; there is nothing to park")
        if current.id in state.bound.get(active, {}) and active not in state.ends:
            return refuse(f"{current.id} is bound to the active round {active}; park it after the round closes")
        return [record], 0
    if verb == "bundle.close" and body.get("migrationBasis"):
        if current.protocol != 1 or current.status != "open" or not current.rounds or body["next"] != "split":
            return refuse("migration closes only an open legacy bundle with a recorded round budget")
        if current.id in state.bound.get(active, {}) and active not in state.ends:
            return refuse("close the active bound round before migrating the legacy bundle")
        body.update(result="unmet", reading=f"{len(current.bindings)} of {current.rounds} planned rounds bound",
                    auto=False, source="legacy-migration")
        return [record], 0
    if body["sha256"] != current.version or body["head"] != record["head"] or not same_lane_head(record):
        return refuse("the accepted bundle version or lane head changed")
    met = [e for e in events if e["kind"] == "bundle.close" and e.get("rotationId") == record.get("rotationId")
           and (e.get("bundle") or {}).get("id") == current.id and e["bundle"].get("sha256") == current.version
           and e["bundle"].get("result") == "met"]
    if current.status == "met" and not current.returned and not met:
        return refuse(f"{current.id} is met; revise before checking or closing")
    accepted = next((e["bundle"] for e in reversed(events) if e["kind"] in ("bundle.open", "bundle.revise")
                     and (e.get("bundle") or {}).get("id") == current.id
                     and (e.get("bundle") or {}).get("sha256") == current.version), {})
    expected = accepted.get("expect")
    if verb == "bundle.reading":
        bound = state.bound.get(active, {})
        if bound and current.id not in bound:
            return refuse("the current round is bound to a different bundle")
        matches = body["reading"] == expected and body.get("exit", 0) == 0
        if current.status == "met" and met:
            if not matches:
                return refuse(f"{current.id} no longer meets its goal; restore it or ask the manager to run hardev bundle revise")
            if current_reading(events, current.id, current.version, record["head"], active):
                return [], 0
            return [record], 0
        if current.status != "open" and not current.returned:
            return refuse(f"{current.id} is {current.status}; revise before checking")
        if not matches:
            return [record], 0
        close = {"id": current.id, "result": "met", "reading": body["reading"], "auto": True, "next": None,
                 "sha256": current.version}
        return [record, ancillary(record, "bundle.close", "bundle", close)], 0
    if current.status == "met" and met:
        if body.get("next"):
            return refuse(f"{current.id} is already met; use hardev bundle revise to reopen it")
        return [], 0
    if current.status != "open" and not current.returned:
        return refuse(f"{current.id} is {current.status}; revise before closing")
    reading = current_reading(events, current.id, current.version, record["head"])
    if reading is None:
        return refuse("no bundle reading at this head and version; run hardev bundle check")
    result = "met" if reading["reading"] == expected and reading.get("exit", 0) == 0 else "unmet"
    if result == "unmet" and not body.get("next"):
        return refuse("an unmet bundle needs --next retry, split, or drop")
    body.update(result=result, reading=reading["reading"], auto=False)
    return [record], 0


def close_evidence(path, rid, head):
    events = read_events(path)
    state = state_for_log(path, events)
    bound = state.bound.get(rid)
    if rid in state.unbundled and not bound:
        return True, "the round is declared out of bundle"
    if not bound or len(bound) != 1:
        return False, "bind one bundle or explicitly declare the round out of bundle"
    bundle = state.bundles[next(iter(bound))]
    if current_reading(events, bundle.id, bundle.version, head, rid) is None:
        return False, f"run hardev bundle check {bundle.id} at the current head and version"
    return True, f"{bundle.id} has a reading at the current head and version"
