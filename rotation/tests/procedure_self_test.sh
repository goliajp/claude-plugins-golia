#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
ROOT="$(dirname "$BIN")"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
unset ROTATION_PROJECT_DIR CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
cd "$scratch"
git init -q
bash "$BIN/init.sh" >/dev/null

"$BIN/hardev" manager procedure | cmp - "$ROOT/docs/manager.md"
"$BIN/hardev" manager procedure executor | cmp - "$ROOT/docs/executor.md"
bash .claude/rotation/manager_log.sh procedure | cmp - "$ROOT/docs/manager.md"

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
echo 'procedure_self_test: pinned procedure and family briefs passed'
