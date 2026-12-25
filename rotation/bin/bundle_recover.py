"""Add the bundle action to the recovery page, preserving recovery priorities."""

import json
import os
import sys

sys.dont_write_bytecode = True

from recover_lib import build_scene, print_scene
from round_context import state_for_log


def decision_is_due(scene, ordinary):
    """whether recovery has nothing to settle before the bundle decision"""
    return ordinary == "IDLE" or bool(ordinary.startswith("RESPAWN") and not scene["remotes"] and not scene["executor"]
                                      and not (scene.get("foreign") or {}).get("count"))


def main(rid, args):
    scene = build_scene(probe="--no-probe" not in args)
    action = state_for_log(os.environ["ROTATION_EVENTS_LOG"]).next_action(rid)
    scene["bundleAction"] = action
    ordinary = scene["action"]
    if decision_is_due(scene, ordinary) and action.startswith(("OPEN", "BIND ", "DECIDE ", "UNBOUND")):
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
