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

# (agent_log.sh itself: kernel.path now names the legacy kernel above)
# a start without ROTATION_AGENT_TYPE is checked against every tier its kernel role allows, and hints at the type
events=.claude/rotation-state/events.jsonl
register() {
  local name=$1 role=$2 model=$3
  before=$(wc -l < "$events")
  CLAUDE_CODE_SESSION_ID=manager ROTATION_AGENT_ID="$name-id" bash "$BIN/agent_log.sh" start "$name" "$role" "$model" >/dev/null 2>"$name.err" \
    || { cat "$name.err" >&2; return 1; }
}
new_events() {
  tail -n "+$((before + 1))" "$events"
}
hinted() {
  grep -Fq "register $1 with ROTATION_AGENT_TYPE=" "$1.err"
}
untyped_deviation() {
  new_events | python3 -c '
import json, sys
start, deviation = map(json.loads, sys.stdin.read().splitlines())
assert start["kind"] == "agent.start" and "type" not in start["agent"]
c = deviation["check"]
assert deviation["kind"] == "agent.deviation" and c["source"] == "registration" and c["inferred"] is True
assert c["diff"] == ["model"] and c["type"] is None and c["agentId"] == sys.argv[1] + "-id"
assert c["expected"] == {"model": sys.argv[2]} and c["actual"] == {"model": sys.argv[3]}, c
' "$@"
}
only_start() {
  new_events | python3 -c '
import json, sys
(start,) = map(json.loads, sys.stdin.read().splitlines())
assert start["kind"] == "agent.start"
'
}
register research-best research claude-fable-5-2
untyped_deviation research-best claude-sonnet-5-6 claude-fable-5-2
hinted research-best
register research-lean research claude-sonnet-5-6
only_start
hinted research-lean
register research-alias research sonnet
only_start
register research-codex research gpt-6.3-astra
untyped_deviation research-codex gpt-6.2-sol gpt-6.3-astra
register research-unknown research -
only_start
hinted research-unknown
register worker-best worker claude-fable-5-2
only_start
hinted worker-best
register executor-best rotation gpt-6.3-astra
new_events | python3 -c '
import json, sys
deviation = json.loads(sys.stdin.read().splitlines()[-1])
assert deviation["kind"] == "agent.deviation" and deviation["check"]["inferred"] is True
assert deviation["check"]["expected"] == {"model": "gpt-6.2-sol"}
'
hinted executor-best
register manager-part manager claude-fable-5-2
only_start
if hinted manager-part; then echo "procedure_self_test: manager-part got the type hint" >&2; exit 1; fi
before=$(wc -l < "$events")
CLAUDE_CODE_SESSION_ID=manager ROTATION_AGENT_TYPE=research ROTATION_AGENT_ID=typed-lean-id bash "$BIN/agent_log.sh" start typed-lean research claude-sonnet-5-6 \
  >/dev/null 2>typed-lean.err
only_start
if hinted typed-lean; then echo "procedure_self_test: typed-lean got the type hint" >&2; exit 1; fi
before=$(wc -l < "$events")
CLAUDE_CODE_SESSION_ID=manager ROTATION_AGENT_TYPE=research ROTATION_AGENT_ID=typed-best-id bash "$BIN/agent_log.sh" start typed-best research claude-fable-5-2 \
  >/dev/null 2>typed-best.err
new_events | python3 -c '
import json, sys
start, deviation = map(json.loads, sys.stdin.read().splitlines())
c = deviation["check"]
assert start["agent"]["type"] == "research" and "inferred" not in c and c["type"] == "research"
assert c["expected"] == {"model": "claude-sonnet-5-6"}
'
if hinted typed-best; then echo "procedure_self_test: typed-best got the type hint" >&2; exit 1; fi
# the allowed models of a kernel role whose types span several tiers are joined with |
register worker-off worker haiku
untyped_deviation worker-off 'claude-opus-5-6|claude-sonnet-5-6|claude-fable-5-2' haiku
hinted worker-off
register reviewer-off reviewer claude-sonnet-5-6
untyped_deviation reviewer-off 'claude-opus-5-6|claude-fable-5-2' claude-sonnet-5-6
register reviewer-best reviewer claude-fable-5-2
only_start
# a tier lookup that fails, from a table or from anything else, warns, logs a hook error and registers without a deviation
lookup_failed() {
  local name=$1 hook_errors=.claude/rotation-state/hook-errors.log
  local logged
  logged=$( (cat "$hook_errors" 2>/dev/null || true) | wc -l)
  shift
  "$@"
  only_start
  grep -q "registered without its tier" "$name.err"
  hinted "$name"
  [ "$(wc -l < "$hook_errors")" -eq $((logged + 1)) ]
  tail -n 1 "$hook_errors" | grep -q "	agent_log	$name: "
}
tiers="$HOME/.config/rotation/tiers.tsv"
mv "$tiers" "$tiers.away"
lookup_failed tiers-gone register tiers-gone research claude-fable-5-2
mv "$tiers.away" "$tiers"
broken="$scratch/broken-tables"
mkdir "$broken"
cat > "$broken/sitecustomize.py" <<'PY'
import importlib.machinery, sys


class BreakTables:
    """loads tables_lib, then makes building its Tables raise an error that is not a TableError"""

    def find_spec(self, name, path, target=None):
        if name != "tables_lib":
            return None
        spec = importlib.machinery.PathFinder.find_spec(name, path)
        load = spec.loader.exec_module

        def exec_module(module):
            load(module)

            def broken(*args, **kwargs):
                raise KeyError("tier")

            module.Tables = broken

        spec.loader.exec_module = exec_module
        return spec


sys.meta_path.insert(0, BreakTables())
PY
PYTHONPATH="$broken" lookup_failed tables-raise register tables-raise research claude-fable-5-2
# the error's type and reason reach the hook error, and the warning comes without a traceback
tail -n 1 .claude/rotation-state/hook-errors.log | grep -q "	agent_log	tables-raise: KeyError: 'tier'$"
if grep -q Traceback tables-raise.err; then echo 'procedure_self_test: tables-raise printed a traceback' >&2; exit 1; fi
echo 'procedure_self_test: pinned procedure and family briefs passed'
