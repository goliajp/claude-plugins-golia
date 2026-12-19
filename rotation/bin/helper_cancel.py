#!/usr/bin/env python3
"""Cancel a work: stop the helper of each of its open dispatches, or its queued start, and end them (agent_helper.sh
cancel). The caller is limited as for `launch`."""
import argparse
import functools
import sys

import plan_review
from dispatch_audit import read_events
import helper_launch
from helper_lib import record, round_of
from review_append import current_round, observed_round
from work_lib import QUOTA_ENDS, WORK, dispatches, locked, stop_dispatch

die = functools.partial(helper_launch.die, verb="cancel")


def main(argv):
    log, state_dir, *rest = argv
    p = argparse.ArgumentParser(prog="hardev agent cancel")
    p.add_argument("work")
    a = p.parse_args(rest)
    if not WORK.fullmatch(a.work):
        die("the work is a work id ([A-Za-z0-9._-])")
    events = read_events(log)
    known = dispatches(events, a.work)
    round_id = current_round()
    if any(d.get("plan") for d in known):
        if not plan_review.submitter(events):
            die("only the lane's registered manager session cancels the review of a plan", 3)
    elif not round_id and known and all(d.get("type") == "designer" and not d["rotationId"] for d in known):
        # a designer launched before the project's first round: only the manager session launched it
        if not plan_review.submitter(events):
            die("before the first round only the lane's registered manager session cancels a designer", 3)
    else:
        if not round_id or observed_round(events, round_id) != round_id:
            die("no round is in progress, or it has just closed", 3)
        helper_launch.caller_of(events, "cancel")
    failed = 0
    with locked(state_dir):
        known = dispatches(read_events(log), a.work)
        live = [d for d in known if d["ended"] is None]
        if not live and known and known[-1]["ended"][1] in QUOTA_ENDS:
            # its launch is deciding what to do, or was told to launch again later: refuse that launch
            rev = known[-1].get("rev") or 1
            quota = {"decision": "cancelled", "work": a.work, "rev": rev}
            if record("dispatch.quota", round_of(known[-1]), quota=quota):
                print(f"agent cancel: the cancel of {a.work} could not be recorded", file=sys.stderr)
                return 6
            if known[-1].get("plan"):
                print(f"CANCELLED work={a.work} rev={rev}: nothing was running; a launch deciding now is refused. "
                      "The same launch run again, as QUOTA-WAIT or PANE-FULL asks, starts the review: stop what would repeat it")
            else:
                print(f"CANCELLED work={a.work} rev={rev}: nothing was running; a launch of rev {rev} is refused")
            return 0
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
