#!/usr/bin/env bash
# Resolve the role document and launch settings for the calling session.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KDIR="$(dirname "$SCRIPT_DIR")"

[ "$#" -eq 1 ] || { echo 'usage: hardev agent brief TYPE' >&2; exit 2; }
type=$1
tier=$(awk -F '\t' -v type="$type" '!/^#/ && NR > 1 && $1 == type && $1 != "type" {print $3; exit}' "$KDIR/roles.tsv")
[ -n "$tier" ] || { echo "agent brief: unknown role type '$type'" >&2; exit 2; }

family=${ROTATION_AGENT_FAMILY:-}
if [ -z "$family" ]; then
  case "${CLAUDE_CODE_SESSION_ID:+claude}:${CODEX_THREAD_ID:+codex}" in
    claude:) family=claude ;;
    :codex) family=codex ;;
    *) echo 'agent brief: set ROTATION_AGENT_FAMILY=claude or codex when the session family is absent or ambiguous' >&2; exit 2 ;;
  esac
fi
case "$family" in
  claude) subagent_type=$(bash "$SCRIPT_DIR/agent_type.sh" "$type") || exit "$?" ;;
  codex) subagent_type= ;;
  *) echo 'agent brief: ROTATION_AGENT_FAMILY must be claude or codex' >&2; exit 2 ;;
esac
role_prompt=$type
[ "$type" != worker-sonnet ] || role_prompt=worker
row=$(awk -F '\t' -v tier="$tier" -v family="$family" '
  $2 == tier && $3 == family && ($6 == "active" || $6 == "canary") {model = $4; effort = $5}
  END {if (model != "") print model "\t" effort}
' "$KDIR/tiers.tsv")
[ -n "$row" ] || { echo "agent brief: no $family model for tier '$tier'" >&2; exit 2; }

exec python3 - "$type" "$family" "$tier" "${row%%$'\t'*}" "${row#*$'\t'}" "$KDIR/roles/$role_prompt.md" "$subagent_type" <<'PY'
import json
import sys

role_type, family, tier, model, effort, role_file, subagent_type = sys.argv[1:]
brief = dict(type=role_type, family=family, tier=tier, model=model, effort=effort, role_file=role_file)
if family == "claude":
    brief["subagent_type"] = subagent_type
else:
    brief["spawn_agent"] = dict(model=model, reasoning_effort=effort, fork_turns="none")
print(json.dumps(brief))
PY
