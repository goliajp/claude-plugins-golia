"""Add the bundle action to the recovery page, preserving recovery priorities."""

import json
import os
import sys

sys.dont_write_bytecode = True

from recover_lib import build_scene, print_scene
from round_state import RoundState
from step_lib import read_events


def main(rid, args):
    scene = build_scene(probe="--no-probe" not in args)
    action = RoundState(read_events(os.environ["ROTATION_EVENTS_LOG"])).next_action(rid)
    scene["bundleAction"] = action
    ordinary = scene["action"]
    ready = ordinary == "IDLE" or (ordinary.startswith("RESPAWN") and not scene["remotes"] and not scene["executor"]
                                   and not (scene.get("foreign") or {}).get("count"))
    if ready and action.startswith(("OPEN", "BIND ", "DECIDE ", "UNBOUND")):
        scene["recoveryAction"] = ordinary
        scene["action"] = action
    if "--json" in args:
        print(json.dumps(scene, ensure_ascii=False, indent=1))
    else:
        if scene["action"] != action:
            print(f"bundle next: {action}")
        if scene.get("recoveryAction") and scene["recoveryAction"] != "IDLE":
            print(f"after bundle decision: {scene['recoveryAction']}")
        print_scene(scene)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2:]))
