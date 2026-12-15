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
)
for command in commands:
    matching = [h for h in handlers if fnmatchcase(command, h["if"].removeprefix("Bash(").removesuffix(")"))]
    assert len(matching) == 1, (command, matching)
    invocation = matching[0]["command"].replace("${CLAUDE_PLUGIN_ROOT}", str(bin_dir.parent))
    for agent in ("child", None):
        payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash",
                   "tool_input": {"command": command}, "session_id": "s1"}
        if agent:
            payload["agent_id"] = agent
        result = subprocess.run(["bash", "-c", invocation], input=json.dumps(payload),
                                capture_output=True, text=True, check=True)
        if agent:
            assert json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"] == "deny", result
        else:
            assert not result.stdout, result
