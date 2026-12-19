# shellcheck shell=bash
# Check the tables a role's model comes from and the way the best-tier roles run.
#   tables        where tiers.tsv and tasks.tsv are read from (~/.config/rotation/, else the kernel) and their checksums
#   agents.model  WARN for each type whose shipped agents/<type>.md runs on another model or effort than the tables in
#                 force say (a Claude subagent takes both from the definition: the plugin needs a release)
#   best.via      when this machine's worker implementation is helper: the marspot-peer that worker-backend named, or
#                 one on PATH

if tables_out=$(ROTATION_PROJECT_DIR="$PROJECT_DIR" python3 -B "$SCRIPT_DIR/tables_lib.py" source "${SCRIPT_DIR%/*}" 2>&1); then
  pass tables "$tables_out"
  while IFS= read -r row; do
    [ -z "$row" ] || warn agents.model "$row"
  done <<DRIFT
$(ROTATION_PROJECT_DIR="$PROJECT_DIR" python3 -B "$SCRIPT_DIR/tables_lib.py" drift "${SCRIPT_DIR%/*}" 2>&1)
DRIFT
else
  fail tables "$tables_out"
fi
if [ "${ROTATION_WORKER_BACKEND:-helper}" = helper ]; then
  peer=${ROTATION_MARSPOT_PEER:-$(command -v marspot-peer 2>/dev/null)}
  if [ -n "$peer" ] && ! { [ -f "$peer" ] && [ -x "$peer" ]; }; then
    fail best.via "this machine's worker implementation is helper, and the marspot-peer worker-backend names is no executable file: $peer"
  elif [ -n "$peer" ]; then
    pass best.via "helper, $peer"
  else
    fail best.via "this machine's worker implementation is helper, and worker-backend names no marspot-peer and none is on PATH: hardev agent launch cannot start a helper"
  fi
fi
