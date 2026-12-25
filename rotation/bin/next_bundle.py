"""What `hardev next` adds on a lane with ROTATION_PLAN_MODE=bundles and ROTATION_BUNDLE_MODE set. Once nothing of the
lane runs, the move is the decision the last line of `recover.sh` names there, as one code; while recovery has something
to settle first (an executor to continue, a dirty tree, an open remote job, foreign commits), it stays `recover`."""
import os

import recover_lib
from bundle_recover import decision_is_due
from rework_lib import manager_holds
from round_context import state_for_log

CODES = {"OPEN": "bundle-open", "BIND": "bundle-bind", "DECIDE": "bundle-decide", "UNBOUND": "bundle-unbound",
         "BOUND": "bundle-executor", "UNBUNDLED": "bundle-executor"}
DO = {
    "bundle-open": "no bundle is open: when the project's plan has a goal left for this lane, have its bundle page designed "
                   "and reviewed, then `{hardev} bundle open BUNDLE`; else record why the lane stops with "
                   "`{shim}manager_log.sh stop no-work`",
    "bundle-bind": "verify the report of the round that closed, if that is not done; then bind the next plan of the bundle "
                   "`{hardev} round next` names: `{hardev} round bind BUNDLE`, and start the round's executor",
    "bundle-decide": "run `{hardev} round next`: the bundle it names has used its rounds, or several are open or returned at once. "
                     "Revise its budget, close or park it (`{hardev} bundle revise|close|park`) before a round is bound",
    "bundle-unbound": "the open round has no binding: record it with `{hardev} round bind BUNDLE` or `{hardev} round bind --none`, "
                      "then see `{shim}recover.sh` for what is left of it",
    "bundle-executor": "the round is open and nobody works on it: run `{shim}recover.sh` for what is left, then start its "
                       "next executor on the plan `{hardev} round prompt` prints",
    "bundle-ruling": "run `{shim}step.sh list`: a step was returned to design twice and waits for the manager's ruling "
                     "(`{shim}step.sh rule`); then start the round's next executor",
}


def mode():
    """observe or enforce on a lane that keeps bundles by protocol 2, else None"""
    value = os.environ.get("ROTATION_BUNDLE_MODE")
    return value if os.environ.get("ROTATION_PLAN_MODE") == "bundles" and value in ("observe", "enforce") else None


def round_id():
    return os.environ.get("ROTATION_RECOVER_MARKER") or None


def action(logged):
    """the first word of `hardev round next`"""
    return state_for_log(os.environ["ROTATION_EVENTS_LOG"], local=logged).next_action(round_id()).split()[0]


def code(events, logged, session):
    """the manager's move on a lane nothing of which runs. The trees are left out: they only add to what a new
    executor takes over, and reading them costs a git call each"""
    recover_lib.CURRENT_SESSION = session  # the page as the manager sees it, whoever asks
    rnd = recover_lib.current_round(recover_lib.read_jsonl(recover_lib.ROTATIONS))
    agents = recover_lib.agents_of(events, rnd["ts"])
    executor = recover_lib.executor_of(agents)
    scene = {"executor": executor, "session": recover_lib.session_state(executor), "agents": agents, "worktrees": [],
             "openAfterBlocked": recover_lib.open_after_blocked(events, agents, rnd["ts"]),
             "dirty": recover_lib.dirty_files(), "foreign": recover_lib.foreign_commits(rnd, agents, events),
             "remotes": recover_lib.open_remotes(logged, probe=False)}
    if not decision_is_due(scene, recover_lib.decide(scene)):
        return "recover"
    found = CODES[action(logged)]
    return "bundle-ruling" if found == "bundle-executor" and manager_holds(logged, round_id()) else found
