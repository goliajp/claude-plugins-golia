"""Print the lane's next action or the frozen plan for executor dispatch."""

import sys
from pathlib import Path

sys.dont_write_bytecode = True

from round_state import RoundState
from step_lib import read_events


def main(argv):
    verb, log, rid, project = argv
    state = RoundState(read_events(log))
    if verb == "next":
        print(state.next_action(rid))
        return 0
    if verb == "close-check":
        bound = state.bound.get(rid)
        if rid in state.unbundled and not bound:
            print("the round is declared out of bundle")
            return 0
        if not bound or len(bound) != 1:
            print("bind one bundle or explicitly declare the round out of bundle")
            return 1
        from bundle_append import current_reading

        bundle = state.bundles[next(iter(bound))]
        if current_reading(read_events(log), bundle.id, bundle.version, project, rid) is None:
            print(f"run hardev bundle check {bundle.id} at the current head and version")
            return 1
        print(f"{bundle.id} has a reading at the current head and version")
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
