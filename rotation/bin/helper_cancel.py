#!/usr/bin/env python3
"""Cancel a work: stop the helper of each of its open dispatches, or its queued start, and end them (agent_helper.sh
cancel). The caller is limited as for `launch`."""
import argparse
import sys

import plan_review
from dispatch_audit import read_events
from helper_launch import caller_of, die
from review_append import current_round, observed_round
from work_lib import WORK, dispatches, locked, stop_dispatch


def main(argv):
    log, state_dir, *rest = argv
    p = argparse.ArgumentParser(prog="hardev agent cancel")
    p.add_argument("work")
    a = p.parse_args(rest)
    if not WORK.fullmatch(a.work):
        die("the work is a work id ([A-Za-z0-9._-])")
    events = read_events(log)
    if any(d.get("plan") for d in dispatches(events, a.work)):
        if not plan_review.submitter(events):
            die("only the lane's registered manager session cancels the review of a plan", 3)
    else:
        round_id = current_round()
        if not round_id or observed_round(events, round_id) != round_id:
            die("no round is in progress, or it has just closed", 3)
        caller_of(events)
    failed = 0
    with locked(state_dir):
        live = [d for d in dispatches(read_events(log), a.work) if d["ended"] is None]
        if not live:
            print(f"agent cancel: {a.work} has no open dispatch", file=sys.stderr)
            return 1
        for d in live:
            if why := stop_dispatch(log, state_dir, d["id"], "cancelled"):
                failed += 1
                print(f"agent cancel: {d['id']} is not cancelled: {why}", file=sys.stderr)
            else:
                print(f"CANCELLED dispatch={d['id']} work={a.work} rev={d.get('rev') or 1}")
    return 6 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
