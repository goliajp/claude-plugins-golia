#!/usr/bin/env bash
#
# rotation kernel — run a best-tier role (tasks.tsv run=helper: designer, reviewer-plan, debug) as a marspot helper.
#
# usage: agent_helper.sh launch <type> --task-file FILE [--step ID --try N] [--bundle B] [--family claude|codex] [--worktree DIR]
#        agent_helper.sh wait <dispatch id> [--interval SECONDS]
#
#   launch  records agent.dispatch (via=helper), starts the helper on the model and effort of the tables, records
#           agent.start and prints the wait command. When marspot answers no_account the dispatch is recorded as
#           abandoned and the other family is tried once.
#   wait    asks for the helper's state every SECONDS (default 15) until it has finished; extends its budget while it
#           works; then copies its result to rotation-state/results/<dispatch id>.md, records the check
#           (agent.verified | agent.deviation | agent.unverified), for a review the verdict in the result's first line
#           (design.review), and agent.end, and stops the helper. An interrupted
#           wait is run again with the same id.
#
# Needs ROTATION_BEST_VIA=helper in rotation.conf and marspot-peer on PATH; there is no fallback to a subagent.
#
# exit, launch: 0 started · 1 marspot could not start it · 2 usage, configuration or a table error · 3 refused (the
#               caller is not of this round, or a hold) · 4 neither family has an account for its model · 6 marspot did not
#               answer in time, the helper may be running (the wait command it prints finds out)
# exit, wait:   0 result collected · 1 the helper finished without a result file · 2 usage · 3 it is stopped at a prompt
#               (nothing recorded: answer it, then wait again) · 4 the helper is gone and left no result · 5 the round had
#               closed: the result is kept, the review does not count · 6 marspot does not answer, or the end could not be recorded (wait again)

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"

case "${1:-}" in
  launch|wait|cancel) verb=$1; shift ;;
  *) echo "usage: agent_helper.sh launch <type> --task-file FILE [options] | wait <dispatch id> [--interval SECONDS] | cancel <work>" >&2; exit 2 ;;
esac
if [ -z "$ROTATION_LANE" ] && in_lane=$(autorun_lane_of_cwd) && [ -n "$in_lane" ]; then
  echo "agent $verb: $PWD is lane $in_lane's tree: run it with hardev --lane $in_lane" >&2
  exit 2
fi
export ROTATION_PROJECT_DIR="$PROJECT_DIR"
export AUTORUN_EVENT_INTENT="$INTENT_FILE" AUTORUN_EVENT_ROTATIONS="$ROTATIONS_LOG" AUTORUN_EVENT_INITIAL="$STATE_DIR/rotation.current"
PYTHONDONTWRITEBYTECODE=1 exec python3 "$SCRIPT_DIR/helper_$verb.py" "$EVENTS_LOG" "$STATE_DIR" "$@"
