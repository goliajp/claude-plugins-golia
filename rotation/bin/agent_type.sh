#!/usr/bin/env bash
#
# rotation kernel — the subagent_type to dispatch for a rotation agent type.
#
# usage: agent_type.sh <type> | agent_type.sh --list
#   <type>   prints the project's own type when rotation.conf names one (ROTATION_AGENT_TYPE_<TYPE>, TYPE
#            upper-cased with - as _: ROTATION_AGENT_TYPE_WORKER_MECH=mech), else rotation:<type>
#   --list   one line per type of roles.tsv: `<type> <subagent_type> tier=<tier> model=<model> effort=<effort>`
#            (model and effort are the plugin definition's; an override's are the project's own)
#
# exit: 0 · 2 usage or a type roles.tsv does not have

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

resolve() {
  local key val
  key="ROTATION_AGENT_TYPE_$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"
  val=$(printenv "$key")
  printf '%s\n' "${val:-rotation:$1}"
}

case "$#:${1:-}" in
  1:--list)
    bash "$SCRIPT_DIR/gen_agents.sh" --list | while read -r ty role tier model effort row; do
      printf '%s %s %s %s %s\n' "$ty" "$(resolve "$ty")" "$tier" "$model" "$effort"
    done ;;
  1:-*|0:) echo "usage: agent_type.sh <type> | agent_type.sh --list" >&2; exit 2 ;;
  1:*)
    bash "$SCRIPT_DIR/gen_agents.sh" --list | grep -q "^$1 " \
      || { echo "agent_type.sh: no type '$1' in roles.tsv" >&2; exit 2; }
    resolve "$1" ;;
  *) echo "usage: agent_type.sh <type> | agent_type.sh --list" >&2; exit 2 ;;
esac
