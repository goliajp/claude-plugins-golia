"""Check dispatch through the configured Bash handlers and the actual ruling hook."""

from fnmatch import fnmatchcase
import json
from pathlib import Path
import subprocess
import sys


bin_dir = Path(sys.argv[1]).resolve()
rules = json.loads((bin_dir.parent / "hooks" / "hooks.json").read_text())["hooks"]["PreToolUse"]
handlers = [hook for rule in rules if rule["matcher"] == "Bash" for hook in rule["hooks"]]
commands = (
    "bash .claude/rotation/step.sh rule s1 abandon --reason x",
    "bash .claude/rotation/event.sh step.ruling step.id=s1",
    "hardev step rule s1 abandon --reason x",
    "hardev event add step.ruling step.id=s1",
    "hardev --project . step rule held abandon --reason x",
    "hardev step -- rule held abandon --reason x",
    "hardev --lane main event add step.ruling step.id=s1",
    "FOO=1 hardev step rule held abandon --reason x",
    f'bash "{bin_dir}/step.sh" rule held abandon --reason x',
    "hardev step --lane=main rule held abandon --reason x",
    "true && hardev --project . step rule held abandon --reason x",
)
other_commands = (
    "git grep 'step.ruling'",
    "hardev step note s1 'as a rule keep this documented'",
    "hardev event add harness.note note.text=step.ruling",
    'printf "%s" "hardev step rule held abandon --reason x"',
    "printf '%s' ';' hardev step rule held abandon --reason x",
    "true # ; hardev step rule held abandon --reason x",
    f'bash "{bin_dir}/step.sh" note s1 "rule notes"',
)
for command, ruling in [(c, True) for c in commands] + [(c, False) for c in other_commands]:
    matching = [h for h in handlers if fnmatchcase(command, h["if"].removeprefix("Bash(").removesuffix(")"))]
    assert matching, command
    for hook in matching:
        invocation = hook["command"].replace("${CLAUDE_PLUGIN_ROOT}", str(bin_dir.parent))
        for agent in ("child", None):
            payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash",
                       "tool_input": {"command": command}, "session_id": "s1"}
            if agent:
                payload["agent_id"] = agent
            result = subprocess.run(["bash", "-c", invocation], input=json.dumps(payload),
                                    capture_output=True, text=True, check=True)
            if agent and ruling:
                assert json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"] == "deny", result
            else:
                assert not result.stdout, result
