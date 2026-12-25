#!/usr/bin/env bash
#
# The watch outside sessions: `hardev watch add | rm | pause | resume | list | report-to` (nudge_store.py) and
# `hardev watch pass` (nudge_pass.py). It reads projects and writes only its own directory.
#
# usage: nudge.sh add --owner PANE [--manager PANE] [--send]
#        nudge.sh rm | resume
#        nudge.sh pause [--until ISO|+SECONDS|EPOCH] [--for quota|reservation|other]
#        nudge.sh list [--json]
#        nudge.sh report-to PANE
#        nudge.sh pass [--dry-run]     --dry-run prints what the next pass would do, and sends and writes nothing
#
# exit: 0 · 1 not on the watch list, or a pass that could not judge every lane · 2 usage

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# launchd's PATH holds no marspot-peer: take the program worker-backend names, as lib.sh does
line=$(sh "$HOME/.config/rotation/worker-backend" 2>/dev/null)
case "${line%%$'\n'*}" in helper$'\t'/*) export ROTATION_MARSPOT_PEER="${line#*$'\t'}" ;; esac
VERB=${1:-}
case "$VERB" in
  pass)
    shift
    exec python3 -B "$SCRIPT_DIR/nudge_pass.py" "$@" ;;
  add|rm|pause|resume|list|report-to) exec python3 -B "$SCRIPT_DIR/nudge_store.py" "$@" ;;
  *) echo "nudge.sh: unknown verb '$VERB' (add, rm, pause, resume, list, report-to, pass; --help prints the usage)" >&2; exit 2 ;;
esac
