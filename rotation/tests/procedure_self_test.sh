#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
ROOT="$(dirname "$BIN")"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
export HOME="$scratch/home"
mkdir "$HOME"
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
unset ROTATION_PROJECT_DIR CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
mkdir "$scratch/project"
cd "$scratch/project"
git init -q
bash "$BIN/init.sh" >/dev/null

"$BIN/hardev" manager procedure | cmp - "$ROOT/docs/manager.md"
"$BIN/hardev" manager procedure executor | cmp - "$ROOT/docs/executor.md"
bash .claude/rotation/manager_log.sh procedure | cmp - "$ROOT/docs/manager.md"

check_codex_model() {
  local role=$1 want=$2
  [ "$("$BIN/hardev" agent codex-model "$role")" = "$want" ]
}
check_codex_model fable '{"model":"gpt-6.3-astra","reasoning_effort":"medium"}'
check_codex_model opus '{"model":"gpt-6.2-sol","reasoning_effort":"medium"}'
check_codex_model lean '{"model":"gpt-6.2-sol","reasoning_effort":"low"}'
check_codex_model executor '{"model":"gpt-6.2-sol","reasoning_effort":"medium"}'
check_codex_model designer '{"model":"gpt-6.3-astra","reasoning_effort":"medium"}'
check_codex_model worker-sonnet '{"model":"gpt-6.2-sol","reasoning_effort":"medium"}'
check_codex_model collector '{"model":"gpt-6.2-sol","reasoning_effort":"low"}'
rc=0
"$BIN/hardev" agent codex-model unknown >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ]

printf '\nROTATION_AGENT_TYPE_DESIGNER=local-designer\n' >> .claude/rotation/rotation.conf
CLAUDE_CODE_SESSION_ID=manager "$BIN/hardev" agent brief designer > claude.json
CODEX_THREAD_ID=manager "$BIN/hardev" agent brief designer > codex.json
CODEX_THREAD_ID=manager "$BIN/hardev" agent codex-model designer > codex-model.json
python3 - "$ROOT" <<'PY'
import json
import pathlib
import sys

claude, codex, codex_model = [json.loads(pathlib.Path(f"{name}.json").read_text())
                            for name in ("claude", "codex", "codex-model")]
assert claude["family"] == "claude" and codex["family"] == "codex"
assert claude["subagent_type"] == "local-designer"
assert "spawn_agent" not in claude and "subagent_type" not in codex
assert claude["tier"] == codex["tier"] == "best"
assert claude["role_file"] == codex["role_file"] == sys.argv[1] + "/roles/designer.md"
assert codex["spawn_agent"] == dict(codex_model, fork_turns="none")
PY
rc=0
"$BIN/hardev" agent brief designer > /dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ]
rc=0
CLAUDE_CODE_SESSION_ID=manager CODEX_THREAD_ID=manager "$BIN/hardev" agent brief designer > /dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ]
remote=$(CLAUDE_CODE_SESSION_ID=manager CODEX_THREAD_ID=manager ROTATION_AGENT_FAMILY=codex "$BIN/hardev" agent brief designer)
[ "$remote" = "$(cat codex.json)" ]
ROTATION_AGENT_FAMILY=claude "$BIN/hardev" agent brief worker-sonnet | grep -Fq "/roles/worker.md"
CODEX_THREAD_ID=manager ROTATION_AGENT_TYPE=designer ROTATION_AGENT_BUNDLE=tools ROTATION_AGENT_ID=design-id \
  "$BIN/hardev" agent start design worker claude-fable-5-2 >/dev/null
CLAUDE_CODE_SESSION_ID=manager ROTATION_AGENT_TYPE=reviewer-plan ROTATION_AGENT_BUNDLE=tools ROTATION_AGENT_ID=review-id \
  "$BIN/hardev" agent start review manager gpt-6.2-sol >/dev/null
python3 - <<'PYTHON'
import json
from pathlib import Path

design, review, deviation = map(json.loads, Path(".claude/rotation-state/events.jsonl").read_text().splitlines())
assert design["kind"] == review["kind"] == "agent.start"
assert design["agent"]["role"] == "manager" and review["agent"]["role"] == "reviewer"
assert design["agent"]["type"] == "designer" and review["agent"]["type"] == "reviewer-plan"
assert design["agent"]["family"] == "claude" and review["agent"]["family"] == "codex"
assert design["agent"]["bundle"] == review["agent"]["bundle"] == "tools"
assert deviation["kind"] == "agent.deviation" and deviation["check"]["agentId"] == "review-id"
assert deviation["check"]["source"] == "registration"
assert deviation["check"]["actual"]["model"] == "gpt-6.2-sol"
PYTHON
git commit -q --allow-empty -m 'Fixture for the lane worktree'
git worktree add -q --detach "$scratch/lane"
old="$scratch/old kernel"
for skill in rotation rotation-manager; do
  mkdir -p "$old/skills/$skill"
  printf '%s\n' "legacy $skill" > "$old/skills/$skill/SKILL.md"
  fallback=$(sed -n '/^```sh$/,/^```$/p' "$ROOT/skills/$skill/SKILL.md" | sed '1d;$d')
  printf '%s\n' "$old" > .claude/rotation/kernel.path
  [ "$(cd "$scratch/lane" && bash -c "$fallback")" = "legacy $skill" ]
done
echo 'procedure_self_test: pinned procedure and family briefs passed'
