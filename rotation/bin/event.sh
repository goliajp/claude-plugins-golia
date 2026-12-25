#!/usr/bin/env bash
#
# Append one event to events.jsonl. The general entry for the kinds that
# have no script of their own; recover.sh and watchdog.sh read them back.
#
# usage: event.sh <kind> [key=value ...]
#   a dotted key nests:   remote.log=/tmp/x.log  →  {"remote": {"log": "/tmp/x.log"}}
#   value prefixes:       int:<n> · list:a,b,c · raw:<json>   (anything else is a string)
#
# The kinds the recovery tools read, and what each must carry:
#   remote.start      remote.kind= remote.log=  [remote.sha= remote.marker=<regexp of the terminal line> remote.host=]
#                     [remote.platforms=list:<p>,<p>  — a multi-platform gate's summary row: the platforms it expects]
#                     [remote.pid=int: remote.pidStart= remote.launcher=int:]  — remote_run.sh adds these three
#                     when an earlier run of the same local log has ended, the kernel adds remote.logFrom, where
#                     this run begins in it: recovery looks for the marker from there on. Record it before the job
#                     starts to write. A log on another host has none: give each run its own log there
#   remote.end        remote.log= (or remote.kind= + remote.sha=)  [remote.status=ok|fail|abandoned|timeout|no-result remote.rc=int:]
#                     remote.rc 75 or 124 (a wait that ran out, `timeout`'s code) with remote.status=ok is not
#                     recorded as ok: the status is written as timeout and a line on stderr says so.
#                     no-result: no check of the job failed, and at least one had no runner or lost it. Only the
#                     job's own script knows that; derived from remote.rc in one case: a close.<segment> with
#                     remote.rc 75 and status fail got no machine. Any other status is recorded with a warning
#   remote.lost       remote.kind= remote.log= remote.reason=ssh-255|no-marker  [remote.sha= remote.marker= remote.host=
#                     remote.pid=int: remote.platform= remote.rc=int:]  — adapter_run.sh gate: the job's end was not
#                     obtained; it is not an end, and `adapter_run.sh gate --collect <sha>` records the end
#   remote.abandon    remote.log= (or remote.kind= + remote.sha=) remote.reason=<why>  — the manager gives up a lost
#                     job (one with a remote.lost and no end; refused otherwise): it is not an end, and the next
#                     close's reaper ends its registered pid, which it spares while the job is lost
#   executor.waiting  remote.log= remote.marker= [remote.host=]   or   workers=list:<name>,<name>
#                     and/or waiting.window=<name>: held while that window is open (window.sh); refused when no
#                     lane's events log has a window.open of that name
#                     and/or waiting.process=int:<pid>: held while that registered shell (process.start) runs, for a
#                     local queue or build such as `studio-build …`; refused when it is not registered or not running
#   window.open / window.extend   window.name= window.until=int:<epoch> window.untilAt=<ISO> [window.host= window.reason=]
#   window.close      window.name= [window.reason=]          — window.sh writes these three; call it, not this
#   quota.hit         quota.resets=<epoch | ISO time | HH:MM local>  [quota.agent=<name or id>]
#   process.start     process.pid=int:<pid> [process.what=<label>]  — a shell this round started
#                     (`process.pid=int:$$` at the top of a background command); the trigger's
#                     reaper ends every registered pid still alive, and nothing it was not told about
#   process.end       process.pid=int:<pid>  — that shell finished on its own
#   manager.start / manager.spawn / manager.resume / manager.verify / manager.stop
#                     every one carries managerSession= (the session id, or raw:null when unknown);
#                     spawn and resume need manager.agent=raw:{"id":…[,"name":…]}; resume needs
#                     manager.reason=quota|restart|wake; verify needs manager.checks=raw:{"1":"pass",…}
#                     and manager.result=pass|fail. manager_log.sh builds these; call it, not this.
#   permit.issue      permit.id=<[A-Za-z0-9._-], not issued before in this log> permit.type=<a type of roles.tsv> permit.model=<full name>
#                     permit.effort= permit.step=<the step of the dispatch it allows> [permit.attempt=int: permit.tier=]
#                     — one escalated dispatch of that type and step, in the round it is issued in (the event's
#                     rotationId). Anyone who can run this script can issue one: who may is not checked yet
#   review.result     review.step= review.sha=<commit> review.verdict=pass|fail review.points=int: review.reviewer=
#                     review.dispatch= [review.files=list:<path>,<path>] [review.categories=list:<code|wording>,…]
#                     [review.filesChanged=<text>] [review.design=<clearance event>]
#                     review.categories has one word per finding, in the order of the findings. A fail whose findings
#                     are all wording does not count towards a redesign; with none, another word or a number of words
#                     other than review.points, every finding counts as code. step.sh reword records the changes
#                     review.files names reviewed files that are in no commit (paths from the project directory); the
#                     kernel stores their sha256. After a design clearance a pass on an old commit counts only when
#                     these files changed since the reviews before it. review.filesChanged says what
#                     changed in them, only for when the last review before the clearance recorded no content.
#                     review.design goes with a pass on a commit made before the step's design clearance: the id of
#                     that clearance, when the reviewer says the commit was judged against the cleared design
#   design.review     design.step= design.try=int: design.verdict=pass|fail design.reviewer= design.dispatch=
#                     a qualifying pass clears the first redesign. Two effective code failures record step.redesign;
#                     a repeated redesign needs a manager ruling.
#                     With ROTATION_DESIGN_REVIEW_LIMIT=<n> in rotation.conf, n design reviews of one step in a row
#                     that do not pass also record a step.redesign with cause design (schema 3, hold observe) and a
#                     line on stderr: a record only, nothing is held and the manager has nothing to do for it. A pass
#                     or a step.ruling starts the count again. A step.redesign without cause is the code reviews' one.
#   step.branch       step.id= step.branch=<branch or commit> [step.base=<commit>] — step.sh branch; call it, not this
#   step names        a dispatch names its step and try as <step>#<try> (review.step / design.step, agent.review.step
#                     with agent.review.attempt). With ROTATION_DISPATCH_STEP=require every dispatch but a review's
#                     names one, work outside any step taking the reserved step round (round#<n>); a review never
#                     takes round, and a reviewer's agent.start under it is refused. The try is the one the
#                     dispatcher names, not a count of reviews: the kernel records its own count as tryCount
#
# With ROTATION_LANE unset, a call from inside a lane's tree is refused (autorun_lane_of_cwd: under
# .claude/lanes/<lane>/, or a worktree on a lane's branch): there the first lane's log is what the links resolve
# to, and the event would land in the wrong lane's chain. The lane's shim sets ROTATION_LANE.
#
# A kind is one of kinds.tsv (its own row, or a `<prefix>.*` row), or one the project names in ROTATION_EVENT_KINDS
# (rotation.conf). Any other is recorded with a warning on stderr that names the nearest kind; in a project that sets
# ROTATION_EVENT_KINDS, also to nothing, it is refused.
#
# exit: 0 recorded · 2 usage, a refused kind, a required key missing, or a lane's tree without ROTATION_LANE

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"
. "$SCRIPT_DIR/review_effects.sh"

[ "$#" -ge 1 ] || { echo "usage: event.sh <kind> [key=value ...]" >&2; exit 2; }
if [ -z "$ROTATION_LANE" ]; then
  in_lane=$(autorun_lane_of_cwd)
  if [ -n "$in_lane" ]; then
    echo "event.sh: $PWD is lane $in_lane's tree and ROTATION_LANE is unset — run it through the lane's shim .claude/rotation-lanes/$in_lane/event.sh" >&2
    exit 2
  fi
fi
refuse_options "$1"
KIND=$1
shift
case "$KIND" in review.rejected|review.unlinked|step.redesign|step.rejected|step.carry|step.reopen) echo "event.sh: $KIND is recorded by review submission" >&2; exit 2 ;; esac

# a wait on a window is checked against every lane's log (a lane waits on a window another lane opened)
[ "$KIND" != executor.waiting ] || export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
case "$KIND" in
  review.result|design.review|agent.start|agent.end|step.done|step.drop|step.replan|step.ruling|step.add|step.reword|step.branch) export ROTATION_REVIEW_ROUND="$(autorun_current_rotation_id)" ;;
esac
ref=HEAD
[ -z "$ROTATION_LANE" ] || ref="${ROTATION_BASE_BRANCH:-HEAD}"
pairs=$(AUTORUN_EVENT_PROJECT="$PROJECT_DIR" AUTORUN_EVENT_REF="$ref" python3 "$SCRIPT_DIR/event_request.py" "$SCRIPT_DIR/../roles.tsv" "$EVENTS_LOG" "$KIND" "$@") || exit 2
args=()
while IFS= read -r line; do
  [ -n "$line" ] && args+=("$line")
done <<EOF
$pairs
EOF
rec_rc=0
autorun_record_with_review_receipt "$KIND" ${args[@]+"${args[@]}"} || rec_rc=$?
if [ "$rec_rc" -eq 5 ]; then exit 3; fi
if [ "$rec_rc" -eq 3 ]; then
  autorun_after_write
  exit 2
fi
if [ "$rec_rc" -eq 4 ]; then
  autorun_after_write
  echo "event: review.unlinked → $EVENTS_LOG (received without a dispatch step/try)"
  exit 0
fi
if [ "$rec_rc" -ne 0 ]; then
  case "$KIND" in
    gate.*|remote.*)
      if [[ ${ROTATION_GATE_RUN:-} =~ ^[0-9a-f]{32}$ ]]; then
        live="$STATE_DIR/gate-run/$ROTATION_GATE_RUN.live"
        python3 "$SCRIPT_DIR/gate_live.py" write-error "$live" "$KIND" || rm -f "${live:?}"
      fi ;;
  esac
  echo "event.sh: could not append $KIND to $EVENTS_LOG" >&2
  exit 2
fi
echo "event: $KIND → $EVENTS_LOG"
autorun_arbitrate_review
[ "$KIND" != debug.result ] || autorun_arbitrate_debug_result ${args[@]+"${args[@]}"}
