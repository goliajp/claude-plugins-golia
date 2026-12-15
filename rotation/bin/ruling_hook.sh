#!/usr/bin/env bash
# refuse ordinary subagent calls to the manager's ruling command
python3 -c '
import json, sys
call = json.load(sys.stdin)
if call.get("agent_id"):
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                      "permissionDecision": "deny",
                      "permissionDecisionReason": "step rulings belong to the manager session"}}))
'
