"""State from the current lane, with tag returns and receipts from sibling lanes."""

import os

from bundle_lib import LANE, all_events
from round_state import RoundState
from step_lib import read_events


def state_for_log(path, local=None):
    state = RoundState(read_events(path) if local is None else local)
    if os.environ.get("ROTATION_WINDOW_LOGS"):
        state.apply_returns(all_events(), LANE)
    return state
