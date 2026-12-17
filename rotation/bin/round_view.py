"""Print the lane's next action or the frozen plan for executor dispatch."""

import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from round_context import state_for_log


def tag_state(tag):
    """held B rN for a tag closed without delivery and not delivered since, else delivered"""
    from bundle_lib import all_events
    from round_state import delivered_tags

    lane = tag.split("/")[1]
    events = all_events()
    held = next((e for e in reversed(events) if e.get("kind") == "lane.held" and e.get("tag") == tag
                 and e.get("_lane") == lane), None)
    if held and tag not in delivered_tags(events, lane):
        body = held.get("held") or {}
        print(f"held {body.get('bundle')} r{body.get('n')}")
    else:
        print("delivered")
    return 0


def main(argv):
    verb, log, rid, project = argv
    if verb == "close-check":
        from bundle_append import close_evidence

        ok, detail = close_evidence(log, rid, project)
        print(detail)
        return 0 if ok else 1
    if verb == "tag-state":
        return tag_state(rid)
    state = state_for_log(log)
    if verb == "delivery":
        from round_state import met_close
        from step_lib import read_events

        bound = state.bound.get(rid, {})
        if len(bound) == 1:
            bundle = state.bundles[next(iter(bound))]
            if bundle.delivery == "on-met" and not met_close(read_events(log), bundle, rid):
                print(f"hold {bundle.id} r{bundle.bindings[rid][1]}")
                return 0
        print("deliver")
        return 0
    if verb == "bound-bundle":
        bound = state.bound.get(rid, {})
        if len(bound) == 1:
            print(next(iter(bound)))
        return 0
    if verb == "next":
        enabled = os.environ.get("ROTATION_PLAN_MODE") == "bundles" and os.environ.get("ROTATION_BUNDLE_MODE") in ("observe", "enforce")
        print(state.next_action(rid, show_unbound=enabled))
        for bundle in state.bundles.values():
            if bundle.deferred_return:
                print(f"note: {bundle.id} is parked with an unsettled return {bundle.deferred_return}", file=sys.stderr)
        return 0
    if rid and rid not in state.ends:
        bound = state.bound.get(rid)
        explicit = state.unbundled.get(rid)
        if bound and len(bound) == 1:
            plan, = bound.values()
            path = Path(project) / plan["file"]
            try:
                print(path.read_text(encoding="utf-8"), end="")
                return 0
            except OSError as problem:
                print(f"round prompt: {problem}", file=sys.stderr)
                return 2
        if explicit:
            print(explicit["text"])
            return 0
    print(f"round prompt: bind the current round before dispatch ({state.next_action(rid)})", file=sys.stderr)
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
