"""Apply manager round writes under the lane event log's append lock."""

import os
import secrets
import sys
from pathlib import Path

from review_append import current_round, observed_round
from round_state import RoundState
from step_lib import read_events


def refuse(reason):
    print(f"round: {reason}", file=sys.stderr)
    return [], 3


def annotate(record, events, state):
    body = record["round"]
    target = body["rid"]
    if body["bundle"] not in state.bundles:
        return refuse(f"no bundle {body['bundle']} in this lane")
    if target not in state.starts and target not in state.ends:
        return refuse(f"no recorded round {target} in this lane")
    previous = [e["round"] for e in events if e["kind"] == "round.attributed"
                and (e.get("round") or {}).get("rid") == target]
    if previous:
        return ([], 0) if previous[-1] == body else refuse(f"{target} already has an attribution")
    return [record], 0


def checked_round(record, path):
    events = read_events(path)
    state = RoundState(events)
    active = current_round()
    if (record.get("rotationId") or "") != active or observed_round(events, active) != active:
        return refuse("the current round changed; run round next before retrying")
    if record["kind"] == "round.attributed":
        return annotate(record, events, state)
    if active in state.starts or active in state.ends or active in state.bound or active in state.unbundled:
        return refuse("the round already started or has a bundle decision")
    decision = state.next_action(active)
    if decision.startswith("DECIDE "):
        return refuse(decision)
    body = record["round"]
    if body["kind"] == "repair" and body.get("for") not in state.bundles:
        return refuse("repair requires a recorded bundle from this lane")
    if not active:
        active = f"r-{record['ts']}-{secrets.token_hex(2)}"
        marker = Path(os.environ["AUTORUN_EVENT_INITIAL"])
        marker.write_text(active + "\n", encoding="utf-8")
    record["rotationId"] = active
    return [record], 0
