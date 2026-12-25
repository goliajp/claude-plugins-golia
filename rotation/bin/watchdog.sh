#!/usr/bin/env bash
#
# Watch a running rotation from outside the model: check every --interval
# seconds, and on the first hit print one line and exit. The exit is the
# notification (the manager session starts this with run_in_background).
# It changes nothing: no file, no process, no event.
#
# usage: watchdog.sh [--all] [--interval 60] [--stale 1800] [--wake 300] [--stopped <wake>] [--dirty 600] [--once]
#
#   WAKE           (exit 10)  what the last executor.waiting waits for has happened (its remote
#                             marker is in the log, or every listed worker has an agent.end; both when
#                             a waiting names both),
#                             the executor has recorded nothing since, and --wake seconds passed
#                             — or the round's last remote.end was followed by no executor event and
#                             no commit for --wake seconds (a manager.resume restarts that clock), unless
#                             an executor.waiting is in force and its condition is not seen to hold: the
#                             executor said what it waits for, and a remote job ending is not that,
#                             or another remote.start of this round has no remote.end / gate.end yet
#                             (the other sub-jobs of a split gate or sweep are still being waited for)
#                             (a remote.end / gate.end after an executor.waiting leaves it in force, and so does a
#                             process.start, or the process.end of a shell registered before the declaration)
#                             — neither of these two while a worker / reviewer / research agent of this
#                             round still registered as running wrote its transcript within --wake
#                             seconds: the executor is polling it in a foreground call and records nothing
#                             — or a worker of this round still registered as running has a
#                             transcript not written for ROTATION_WORKER_STALE seconds (rotation.conf,
#                             default 1200): the executor would wait for a dead agent forever; one whose
#                             last tool call is still open, or that the last executor.waiting names, may only
#                             be waiting on a remote job and is reported after 3 × that, as a WAKE that asks. A
#                             manager.resume recorded after the worker went dead? silences it until its
#                             transcript is written again and then stops for that long once more
#                             — or the executor's reply has ended (its transcript ends on anything but an
#                             unanswered tool call; without a transcript, the hook's agent.stop, else its last event)
#                             and nothing of this round that could answer it is running: no registered agent whose
#                             transcript was written within --stopped seconds or that sits in an unanswered tool call,
#                             no agent written to again after the SubagentStop hook recorded its end, no remote job
#                             of the round whose local launcher is alive or unrecorded, no window it waits for still
#                             open, no shell registered with process.start still alive as that process while the last
#                             executor.waiting is not seen to hold; --stopped seconds (default --wake) after the later of the reply's end and the
#                             round's last executor event. executor.waiting waiting.manager=true (ending a reply to
#                             wait for the manager's answer) is a waiting that is satisfied at once
#   STALE          (exit 11)  no sign of life for --stale seconds: the latest of the last event, the
#                             main tree's HEAD commit, the newest commit in any worktree and the last
#                             transcript write of a running agent of this round (and never earlier than
#                             this watchdog's start). While a worker / reviewer / research agent of this
#                             round has an agent.start and no agent.end (the executor waits on it in a
#                             foreground call), not before ROTATION_OPEN_WORKER_STALE (default 7200 s) after
#                             the oldest one's start; the line then reads `STALE <role> <name> open for …`.
#                             A remote job whose registered launcher lives counts for up to 12 hours, and a declared
#                             wait for a remote log, while its marker is not seen, for 3 × ROTATION_WORKER_STALE.
#                             A lane with no executor is reported once by --all without --once: the report is
#                             recorded (stale.reported), and the next --all watches the other lanes on without
#                             repeating it until an event follows in that lane, or for ROTATION_IDLE_LANE_MAX seconds
#   QUOTA          (exit 12)  the last quota.hit's reset time has passed and neither an executor event nor a
#                             manager.resume followed it (the manager's own segments and other manager.*
#                             events do not count, for WAKE either)
#   DIRTY          (exit 13)  the main tree has an uncommitted file written --dirty seconds or more
#                             after the executor's last event, and still there --dirty seconds later
#   MANAGER-CHANGED (exit 20) a different manager registered in bundle mode; re-arm from that session.
#   FOREIGN-COMMIT (exit 14)  the manager marker is present, the base branch's HEAD moved past the
#                             round's prevHead, and no rotation executor is registered as running —
#                             or the HEAD commit is later than the last executor event and that
#                             executor is not running. Someone other than the executor committed
#                             to the main tree (the manager session, in the 2026-10-01 incident).
#   MULTI-EXECUTOR (exit 15)  more than one rotation executor of this round is registered as running; the
#                             protocol runs one at a time, the stale one has to be ended (checked first)
#   DEVIATION      (exit 17)  an agent of this round ran on another model or effort than its dispatch expected, or was
#                             dispatched as general-purpose: the agent.deviation events (the SubagentStop hook) of this
#                             round not reported yet; printing the line records deviation.reported with their dispatch
#                             ids, so no later watchdog (or --once) repeats them. Checked right after
#                             MULTI-EXECUTOR; read only when rotation.conf sets ROTATION_DISPATCH_MODE=enforce (in
#                             observe the deviation is an event and nothing more). The manager reports the line to the
#                             operator as is and re-arms
#   CLOSE-OVERDUE  (exit 18)  the round's latest close.plan is ROTATION_CLOSE_LIMIT_SEC (rotation.conf, default 10800;
#                             0 = never) old and the round has not ended, and no gate on a commit past the plan's head
#                             (a batch landed after a refused trigger) followed it; printing the line records close.overdue, so
#                             the next one comes another limit later. Checked after WINDOW-OVERDUE, before WAKE. The
#                             manager reports the line to the operator as is, with what the close waits on, and re-arms
#   WINDOW-OVERDUE (exit 16)  a window this lane opened (window.sh) is still open --wake seconds after its
#                             `until`, with no extend or close since: whoever holds it stopped saying how long
#                             (checked after QUOTA, before WAKE)
#
#   executor.waiting waiting.window=<name>: while that window is open (in any lane's log) the waiting is not
#   satisfied, so neither WAKE fires; its workers whose transcripts went silent are `waiting`, not dead?; and
#   the window counts as a sign of life up to its `until` (no STALE before then). The close satisfies it (with
#   the remote / workers condition, when the waiting names one too), and --wake then runs from the close
#
#   --once  one pass, no start floor: prints the hit, or `OK …` and exits 0
#   --all   one process watches every lane of the project (the first lane, then each
#           .claude/rotation-lanes/<lane>/): each pass checks every lane in its own environment, with one start
#           floor for all; on a hit it prints `== lane <name> ==` and the line for every lane that hit, and exits
#           with the highest of their codes. With --once every lane's line is printed under its header
#
#   UNBOUND       (exit 19)  a running bundle-mode round has no binding or declaration
#
# exit: 10–19 as above · 0 only with --once · 1 the check itself failed · 2 usage

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

export ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}"

INTERVAL=60; STALE=1800; WAKE=300; DIRTY=600; ONCE=0; STOPPED=
usage() { echo "usage: watchdog.sh [--all] [--interval 60] [--stale 1800] [--wake 300] [--stopped <wake>] [--dirty 600] [--once]" >&2; exit 2; }
ALL=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --interval|--stale|--wake|--dirty|--stopped)
      [ "$#" -ge 2 ] || usage
      case "$2" in ''|*[!0-9]*) usage ;; esac
      case "$1" in
        --interval) INTERVAL=$2 ;;
        --stale) STALE=$2 ;;
        --wake) WAKE=$2 ;;
        --dirty) DIRTY=$2 ;;
        --stopped) STOPPED=$2 ;;
      esac
      shift 2 ;;
    --once) ONCE=1; shift ;;
    --all) ALL=1; shift ;;
    *) usage ;;
  esac
done
: "${STOPPED:=$WAKE}"

watch_observations() {
  local line seen=$'\n'
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      'MANAGER OBSERVE: MANAGER-CHANGED '*)
        case "$seen" in *$'\n'"$line"$'\n'*) continue ;; esac
        seen+="$line"$'\n' ;;
    esac
    printf '%s\n' "$line" >&2
  done
}

if [ "$ONCE" -eq 0 ] && { [ "$ALL" -eq 1 ] || [ "${ROTATION_BUNDLE_MODE:-}" = observe ]; }; then
  exec 2> >(watch_observations)
fi

if [ "$ALL" -eq 1 ]; then
  . "$SCRIPT_DIR/lane_lib.sh"
  # one floor for every lane, taken now, handed to each one-pass child (ROTATION_WATCH_FLOOR)
  AUTORUN_LANE_VARS=()
  [ "$ONCE" -eq 1 ] || AUTORUN_LANE_VARS=("ROTATION_WATCH_FLOOR=$(date +%s)" ROTATION_WATCH_ALL=1)
  while :; do
    out=$(autorun_run_all "$SCRIPT_DIR/watchdog.sh" --once \
      --stale "$STALE" --wake "$WAKE" --stopped "$STOPPED" --dirty "$DIRTY")
    rc=$?
    if [ "$ONCE" -eq 1 ]; then
      printf '%s\n' "$out"
      exit "$rc"
    fi
    if [ "$rc" -ne 0 ]; then
      # only the lanes that hit: a header followed by a line that is not OK
      printf '%s\n' "$out" | awk '/^== lane / { h = $0; next } /^stale=raw:/ { next } !/^OK / { if (h != "") print h; h = ""; print }'
      # recorded once printed: a watchdog ended in between reports the lane again instead of hiding it
      while IFS='|' read -r -u 3 val name; do
        told=$(printf '%s\n' "$out" | awk -v h="== lane $name ==" '/^== lane / { on = $0 == h; next } on && /^stale=raw:/ { print; exit }')
        [ -z "$told" ] || (cd "$PROJECT_DIR" && autorun_run_lane "$val" "$SCRIPT_DIR/event.sh" stale.reported "$told") >/dev/null
      done 3< <(autorun_lanes)
      exit "$rc"
    fi
    sleep "$INTERVAL"
  done
fi

export ROTATION_REPO="${ROTATION_REPO:-$PROJECT_DIR}"
export ROTATION_EVENTS_LOG="$EVENTS_LOG"
export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
export ROTATION_ROTATIONS_LOG="$ROTATIONS_LOG"
export ROTATION_MANAGER_ACTIVE="${ROTATION_MANAGER_ACTIVE:-$MANAGER_ACTIVE_FILE}"
export ROTATION_AGENT_ORIGIN_PATTERN="$AGENT_ORIGIN_PATTERN"
FLOOR=$(date +%s)
# --once has no start floor, unless watchdog.sh --all hands its own down
[ "$ONCE" -eq 1 ] && FLOOR="${ROTATION_WATCH_FLOOR:-0}"

while :; do
  line=$(python3 "$SCRIPT_DIR/recover_lib.py" watch --stale "$STALE" --wake "$WAKE" --stopped "$STOPPED" --dirty "$DIRTY" --floor "$FLOOR")
  rc=$?
  # the deviations this line reports are reported: the next watchdog (or --once) does not repeat them. The ids are
  # the pass's own second line, so a deviation recorded after it is not marked without being counted
  if [ "$rc" -eq 17 ]; then
    autorun_record_event deviation.reported "reported=raw:${line#*$'\n'}"
    line=${line%%$'\n'*}
  fi
  # a lane nobody works on is reported once to the manager that watches every lane: the next --all does not repeat it
  if [ "$rc" -eq 11 ] && [[ $line == *$'\n'* ]]; then
    if [ -n "${ROTATION_WATCH_ALL:-}" ]; then
      # the second line is for the --all process, which records it after printing the first
      line="${line%%$'\n'*} · no executor: reported once, the next watchdog.sh --all is quiet about this lane until something is recorded in it"$'\n'"stale=raw:${line#*$'\n'}"
    else
      line=${line%%$'\n'*}
    fi
  fi
  # the close reported is reported: the next CLOSE-OVERDUE of this round waits another ROTATION_CLOSE_LIMIT_SEC
  if [ "$rc" -eq 18 ]; then
    autorun_record_event close.overdue "close=raw:${line#*$'\n'}"
    line=${line%%$'\n'*}
  fi
  case "$rc:${ROTATION_PLAN_MODE:-}/${ROTATION_BUNDLE_MODE:-}" in
    0:bundles/*|10:bundles/*|11:bundles/*)
      if [[ ${ROTATION_BUNDLE_MODE:-} =~ ^(observe|enforce)$ ]] && [ "$(bash "$SCRIPT_DIR/round.sh" next)" = UNBOUND ]; then
        if [ "$ROTATION_BUNDLE_MODE" = enforce ]; then
          printf '%s\n' 'UNBOUND running round needs a late decision; use hardev round bind BUNDLE or round bind --none'
          exit 19
        elif [ "$ONCE" -eq 1 ]; then
          line="$line · BUNDLE OBSERVE UNBOUND"
        fi
      fi ;;
  esac
  if [ "$rc" -ne 0 ] || [ "$ONCE" -eq 1 ]; then
    printf '%s\n' "$line"
    exit "$rc"
  fi
  sleep "$INTERVAL"
done
