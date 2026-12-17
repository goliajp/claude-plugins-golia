# shellcheck shell=bash
# Check the tables a role's model comes from and the way the best-tier roles run.
#   tables        where tiers.tsv and tasks.tsv are read from (~/.config/rotation/, else the kernel) and their checksums
#   agents.model  WARN for each type whose shipped agents/<type>.md runs on another model or effort than the tables in
#                 force say (a Claude subagent takes both from the definition: the plugin needs a release)
#   best.via      with ROTATION_BEST_VIA=helper: marspot-peer is on PATH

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
if [ "${ROTATION_BEST_VIA:-}" = helper ]; then
  if command -v marspot-peer >/dev/null 2>&1; then
    pass best.via "helper, $(command -v marspot-peer)"
  else
    fail best.via "ROTATION_BEST_VIA=helper, and marspot-peer is not on PATH: hardev agent launch cannot start a helper"
  fi
fi
