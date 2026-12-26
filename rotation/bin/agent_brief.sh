#!/usr/bin/env bash
# Resolve the role document and launch settings for the calling session.
#
# usage: agent_brief.sh <type>       (a type of roles.tsv; the family is the session's, or ROTATION_AGENT_FAMILY)
# exit: 0 · 2 usage, no family, or a table error
set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KDIR="$(dirname "$SCRIPT_DIR")"

[ "$#" -eq 1 ] || { echo 'usage: hardev agent brief TYPE' >&2; exit 2; }
type=$1

family=${ROTATION_AGENT_FAMILY:-}
if [ -z "$family" ]; then
  case "${CLAUDE_CODE_SESSION_ID:+claude}:${CODEX_THREAD_ID:+codex}" in
    claude:) family=claude ;;
    :codex) family=codex ;;
    *) echo 'agent brief: set ROTATION_AGENT_FAMILY=claude or codex when the session family is absent or ambiguous' >&2; exit 2 ;;
  esac
fi
case "$family" in
  claude|codex) ;;
  *) echo 'agent brief: ROTATION_AGENT_FAMILY must be claude or codex' >&2; exit 2 ;;
esac
row=$(python3 -B "$SCRIPT_DIR/tables_lib.py" resolve "$KDIR" "$type" "$family" 2>&1) || { echo "agent brief: $row" >&2; exit 2; }
IFS=$'\t' read -r _ task tier model effort row_id <<<"$row"
subagent_type=
if [ "$family" = claude ]; then subagent_type=$(bash "$SCRIPT_DIR/agent_type.sh" "$type") || exit "$?"; fi
role_prompt=$type
[ "$type" != worker-sonnet ] || role_prompt=worker

exec python3 - "$type" "$family" "$task" "$tier" "$row_id" "$model" "$effort" "$KDIR/roles/$role_prompt.md" "$subagent_type" <<'PY'
import json
import sys

role_type, family, task, tier, row, model, effort, role_file, subagent_type = sys.argv[1:]
brief = dict(type=role_type, family=family, task=task, tier=tier, row=row, model=model, effort=effort, role_file=role_file)
if family == "claude":
    brief["subagent_type"] = subagent_type
else:
    brief["spawn_agent"] = dict(model=model, reasoning_effort=effort, fork_turns="none")
print(json.dumps(brief))
PY
