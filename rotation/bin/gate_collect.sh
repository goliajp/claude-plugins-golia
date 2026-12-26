#!/usr/bin/env bash
#
# rotation kernel — write the gate.end a gate never got: its job ended on the runner after the launcher lost the ssh
# (remote.lost) or died, so nothing read its counts. `adapter_run.sh gate --collect <sha>` runs this.
#
# A run is its token (ROTATION_GATE_RUN, the envelope `run` of every gate.* and remote.* event it recorded). Only a
# single-platform run whose job was started through the kernel wrapper (remote_run.sh with ROTATION_GATE_WRAP=1 in
# rotation.conf) is collected: the job's file on the runner (remote.runLog) begins with that run's ROTATION-RUN line
# and ends with its ROTATION-END line, and the lines between them (the slice) are handed alone to the project's
# parse command:
#   ROTATION_GATE_COLLECT_PARSE_CMD <sha> <slice file>   → exit 0 and exactly one line
#   GATE-COLLECT sha=<7-40 hex> pass=<n> fail=<n> skip=<n>
# The file is fetched with `ssh -n <remote.host> "cat <remote.runLog>"`, or by ROTATION_GATE_COLLECT_FETCH_CMD
# <host> <remote log> <dest> when registered. The 2.6.8 ROTATION_GATE_COLLECT_CMD is never called.
# gate_collect.py holds the decision and its order; this script checks the arguments and the commands first.
#
# It appends one remote.end for the job when the run has none, and the gate.end
#   gate{sha,pass,fail,skip,log,host,via:"collect"} collect{run,jobs[{platform,remoteStart,rc,copy,sha256,slice,sliceSha256}]}
# (all with the run's token), prints `N pass / F fail / S skip`, and on stderr `gate --collect: collected <sha>
# run=<token>`. The copy and the slice stay under <state>/gate-collect/ as the evidence.
#
# usage: gate_collect.sh <sha>     (4 to 40 lowercase hex digits)
#
# exit: 0 collected, F = 0 · 1 collected, F > 0 · 2 usage, a sha naming more than one commit, an internal error, the
#       append failed · 3 ROTATION_GATE_COLLECT_PARSE_CMD not registered or not a file (also when only the 2.6.8
#       ROTATION_GATE_COLLECT_CMD is), ROTATION_GATE_COLLECT_FETCH_CMD registered and not a file · 4 nothing on record
#       for the sha · 6 a gate.end of the sha or of the run exists · 7 the fetch or the parse command failed or timed
#       out · 8 the parse output is not exactly one GATE-COLLECT line · 9 the job's file does not prove one finished
#       run of the token · 10 the file or the counts disagree with the run (another sha, no test counted, a non-zero
#       exit with no failure) · 11 the run is not complete or not unambiguous on record, or the record changed during
#       the collect · 12 the run is not lost or not proven lost (gate.exit 0/1/2, an end that is not ok, an abandon,
#       its launcher alive or on another machine) · 13 not collectable by contract (no token, the job not started
#       through the kernel wrapper, the multi-platform shape) · 14 another collect of this lane is running.
#       (5 is retired.) Nothing is appended on any exit but 0 and 1, and a failed append (2).

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
unset ROTATION_GATE_RUN

refuse() { echo "gate --collect: $2" >&2; exit "$1"; }
[ "$#" -eq 1 ] || refuse 2 "usage: adapter_run.sh gate --collect <sha>"
[[ $1 =~ ^[0-9a-f]{4,40}$ ]] || refuse 2 "'$1' is not a sha: 4 to 40 lowercase hex digits"

PARSE=${ROTATION_GATE_COLLECT_PARSE_CMD:-}
if [ -z "$PARSE" ]; then
  [ -z "${ROTATION_GATE_COLLECT_CMD:-}" ] || refuse 3 "ROTATION_GATE_COLLECT_CMD is the 2.6.8 contract (copy and count in one command) and is no longer called; register ROTATION_GATE_COLLECT_PARSE_CMD <sha> <slice file> (docs/configuration.md, the gate collect command)"
  refuse 3 "ROTATION_GATE_COLLECT_PARSE_CMD is not registered in project.sh: the kernel has no parser for this project's gate log (docs/configuration.md, the gate collect command)"
fi
[ -f "$PARSE" ] || refuse 3 "ROTATION_GATE_COLLECT_PARSE_CMD=$PARSE is not a file"
[ -z "${ROTATION_GATE_COLLECT_FETCH_CMD:-}" ] || [ -f "$ROTATION_GATE_COLLECT_FETCH_CMD" ] \
  || refuse 3 "ROTATION_GATE_COLLECT_FETCH_CMD=$ROTATION_GATE_COLLECT_FETCH_CMD is not a file"
[ -z "${ROTATION_GATE_COLLECT_CMD:-}" ] \
  || echo "gate --collect: ROTATION_GATE_COLLECT_CMD (the 2.6.8 contract) is registered beside ROTATION_GATE_COLLECT_PARSE_CMD and is ignored" >&2
export ROTATION_GATE_COLLECT_PARSE_CMD ROTATION_GATE_COLLECT_FETCH_CMD ROTATION_GATE_COLLECT_TIMEOUT

python3 "$SCRIPT_DIR/gate_collect.py" "$EVENTS_LOG" "$STATE_DIR" "${PROJECT_DIR:-}" "${ROTATION_VCS_BIN:-git}" "$1" \
  "$(hostname)" "$(autorun_current_rotation_id)" "$(autorun_git_head)" "${ROTATION_LANE:-${ROTATION_LANE_NAME:-}}"
exit "$?"
