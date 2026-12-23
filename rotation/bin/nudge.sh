#!/usr/bin/env bash
#
# The watch outside sessions: `hardev watch add | rm | pause | resume | list | report-to` (nudge_store.py) and
# `hardev watch pass` (nudge_pass.py). It reads projects and writes only its own directory.
#
# exit: 0 · 1 not on the watch list, or a pass that could not judge every lane · 2 usage

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# launchd's PATH holds no marspot-peer: take the program worker-backend names, as lib.sh does
line=$(sh "$HOME/.config/rotation/worker-backend" 2>/dev/null)
case "${line%%$'\n'*}" in helper$'\t'/*) export ROTATION_MARSPOT_PEER="${line#*$'\t'}" ;; esac
VERB=${1:-}
case "$VERB" in
  pass)
    shift
    exec python3 -B "$SCRIPT_DIR/nudge_pass.py" "$@" ;;
  *) exec python3 -B "$SCRIPT_DIR/nudge_store.py" "$@" ;;
esac
