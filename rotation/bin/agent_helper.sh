#!/usr/bin/env bash
#
# rotation kernel — run a best-tier role (tasks.tsv run=helper: designer, reviewer-plan, debug) as a marspot helper.
#
# usage: agent_helper.sh launch <type> --task-file FILE [--step ID --try N | --plan FILE] [--work W] [--rev N] [--bundle B] [--family claude|codex] [--worktree DIR]
#        agent_helper.sh wait <dispatch id> [--interval SECONDS] [--accept]
#        agent_helper.sh cancel <work>
#
#   launch  records agent.dispatch (via=helper), starts the helper on the model and effort of the tables, records
#           agent.start and prints the wait command. When marspot answers no_account the dispatch is recorded as
#           abandoned and, unless ROTATION_QUOTA_CMD says to wait or leave, the other family is tried once. One work (--work, else <project>.<round>.<step>-<type> with
#           --step) is started once: EXISTS for an open dispatch of its rev and try, CONFLICT for other content, a
#           higher rev stops the lower revs' helpers first (abandoned, reason stale).
#           reviewer-plan with --plan is the review of a plan before its round opens: the manager session's, with or
#           without a round, its events in no round (plan_review.py).
#   cancel  stops the helpers of a work's open dispatches, keeping their drafts, and ends them abandoned, reason cancelled.
#   wait    asks for the helper's state every SECONDS (default 15) until it has finished; extends its budget while it
#           works; then copies its result to rotation-state/results/<dispatch id>.md, records the check
#           (agent.verified | agent.deviation | agent.unverified), for a review the verdict in the result's first line
#           (design.review, or plan.review for --plan), and agent.end, and stops the helper. An interrupted
#           wait is run again with the same id. The waits of a machine share one query per interval, which grows with the
#           helper's running time and is 25 s at most; a second wait for a dispatch follows the first. A wait ends as well
#           when the end is on record, and when the process that started it is gone (a helper still at work is left to the
#           next wait, its budget extended; not extended when marspot does not answer or the budget of a starting helper
#           stays unknown for 5 minutes). The result of a helper closed before it is known to have finished is left as a
#           draft, the dispatch open: --accept collects it once somebody has read it (helper_draft.py).
#
# Needs this machine's worker implementation to be helper (~/.config/rotation/worker-backend) and the marspot-peer it
# names, else one on PATH; there is no fallback to a subagent.
#
# exit, launch: 0 started, queued, or EXISTS · 1 marspot could not start it · 2 usage, configuration, a table error,
#               CONFLICT, a lower or cancelled rev, a --work of a plan review · 3 refused (the caller is not of this
#               round, or a hold) · 4 neither family has an account for its model, or the dispatch was cancelled or
#               replaced as it started · 6 marspot did not answer in time, the helper may be running (the wait command
#               it prints finds out), a lower rev's helper or a cancelled start could not be stopped, or the results
#               lock was not free in 5 minutes · 7 not now, nothing running: QUOTA-WAIT until=<time>
#               (ROTATION_QUOTA_CMD said wait or retry) or PANE-FULL (marspot's pane is full)
# exit, wait:   0 result collected · 1 the helper finished without a result file · 2 usage · 3 it is stopped at a prompt
#               (nothing recorded: answer it, then wait again) · 4 the helper is gone and left no whole result · 5 the round had
#               closed: the result is kept, the review does not count, or stale · 6 marspot does not answer, the start is
#               queued, the end could not be recorded, or the caller is gone and the helper at work (wait again). cancelled is 4
#               · 7 the helper was closed and its result is only a draft: read it, then wait --accept or cancel; with
#               --accept 1 is a draft that cannot be read or was changed, 2 a dispatch without one
# exit, cancel: 0 cancelled, also a work whose launch waits on quota or a full pane (that rev is then refused) · 1 nothing
#               open · 2 usage · 3 refused · 6 a helper could not be confirmed gone, or the cancel not recorded

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"

case "${1:-}" in
  launch|wait|cancel) verb=$1; shift ;;
  *) echo "usage: agent_helper.sh launch <type> --task-file FILE [options] | wait <dispatch id> [--interval SECONDS] [--accept] | cancel <work>" >&2; exit 2 ;;
esac
if [ -z "$ROTATION_LANE" ] && in_lane=$(autorun_lane_of_cwd) && [ -n "$in_lane" ]; then
  echo "agent $verb: $PWD is lane $in_lane's tree: run it with hardev --lane $in_lane" >&2
  exit 2
fi
export ROTATION_PROJECT_DIR="$PROJECT_DIR"
export AUTORUN_EVENT_INTENT="$INTENT_FILE" AUTORUN_EVENT_ROTATIONS="$ROTATIONS_LOG" AUTORUN_EVENT_INITIAL="$STATE_DIR/rotation.current"
PYTHONDONTWRITEBYTECODE=1 exec python3 "$SCRIPT_DIR/helper_$verb.py" "$EVENTS_LOG" "$STATE_DIR" "$@"
