"""Validate v2 bundle writes while the lane's event log is locked."""

import sys

from review_append import ancillary
from round_state import RoundState
from step_lib import read_events


def refuse(reason):
    print(f"bundle: {reason}", file=sys.stderr)
    return [], 2


def open_bundle(record, path):
    state = RoundState(read_events(path))
    body = record["bundle"]
    if body["id"] in state.bundles:
        return refuse(f"{body['id']} already exists in this lane")
    active = [bundle.id for bundle in state.bundles.values() if bundle.status == "open"]
    if active:
        return refuse(f"close or park {', '.join(active)} first")
    accepted = {key: body[key] for key in ("id", "lane", "rounds", "sha256", "file")}
    return [record, ancillary(record, "bundle.accept", "bundle", accepted)], 0
