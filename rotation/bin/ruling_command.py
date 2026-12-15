"""Recognize ordinary shell invocations of the manager's ruling commands."""

import json
import os
import re
import shlex
import sys

ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
SHELL_PART = re.compile(r"""'[^']*'|"(?:\\.|[^"\\])*"|\\.|(?<![^\s;&|()])#[^\n]*|(?P<separator>[;&|()\n]+)""", re.S)


def hardev_ruling(args):
    words = []
    args = iter(args)
    for arg in args:
        if arg == "--":
            if not words:
                return False
            words.extend(args)
            break
        if arg in ("--lane", "--project"):
            next(args, None)
        elif arg != "--json" and not arg.startswith(("--lane=", "--project=")):
            words.append(arg)
    return words[:2] == ["step", "rule"] or words[:3] == ["event", "add", "step.ruling"]


def command_ruling(words):
    while words and (ASSIGNMENT.match(words[0]) or words[0] in ("env", "command", "if", "then", "do", "!", "time")):
        words = words[1:]
    if not words:
        return False
    command, *args = words
    if os.path.basename(command) in ("bash", "sh"):
        while args and args[0] in ("--", "-e", "-u", "-eu", "-x"):
            args = args[1:]
        if not args:
            return False
        command, *args = args
    name = os.path.basename(command)
    if name == "hardev":
        return hardev_ruling(args)
    return (name == "step.sh" and args[:1] == ["rule"]
            or name == "event.sh" and args[:1] == ["step.ruling"])


def is_ruling(command):
    # split unquoted separators before shlex removes the distinction between ';' and ;
    start = 0
    try:
        for part in SHELL_PART.finditer(command):
            if part.lastgroup == "separator":
                if command_ruling(shlex.split(command[start:part.start()], comments=True)):
                    return True
                start = part.end()
        return command_ruling(shlex.split(command[start:], comments=True))
    except ValueError:
        return False


if __name__ == "__main__":
    call = json.load(sys.stdin)
    command = (call.get("tool_input") or {}).get("command")
    if call.get("agent_id") and isinstance(command, str) and is_ruling(command):
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                          "permissionDecision": "deny",
                          "permissionDecisionReason": "step rulings belong to the manager session"}}))
