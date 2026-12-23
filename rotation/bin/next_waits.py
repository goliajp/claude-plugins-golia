"""Helpers of a lane that wait in the background for something that seems to be over: the helper's turn is done, a
background command of its own still runs, nothing was written for half an hour, and every remote job the lane
registered since the helper started has ended. A loop that reads a log its own script deleted waits like this for ever.
It may also be a wait for something the lane did not register, so this is told and never acted on."""
import recover_lib
from next_panes import launched_at
from review_identity import fields

QUIET = 1800


def over(logged, panes, manager, now):
    """[{pane, parent, written}]: the lane's manager, or a helper a dispatch of this lane launched, waiting like this"""
    ids = {fields(e.get("dispatch")).get("id") for e in logged if e.get("kind") == "agent.dispatch"}
    last = max((e.get("ts") or 0 for e in logged), default=0)
    if now - last < QUIET:
        return []
    found, running = [], [r for r in panes.alive if r.get("label") in ids and r.get("state") != "stopped"]
    for row in panes.alive:
        if row.get("label") not in ids and row["name"] != manager:
            continue
        seen = panes.helper_state(row)
        if seen["state"] != "background" or seen["since"] is None or now - seen["since"] < QUIET:
            continue
        if any(r is not row for r in running) and row["name"] == manager:
            continue  # it waits for a helper of its own
        since = [e for e in logged if (e.get("ts") or 0) >= launched_at(row)]
        if any(e.get("kind") == "remote.start" for e in since) and not recover_lib.open_remotes(since, probe=False):
            found.append({"pane": row["name"], "parent": row.get("parent"), "written": seen["since"]})
    return found
