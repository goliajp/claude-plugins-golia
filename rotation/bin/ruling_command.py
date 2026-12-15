"""Keep subagent Bash calls mentioning a ruling within a read-only shell subset."""

import json
import re
import shlex
import sys

RULING = re.compile(r"step\.ruling|step\.sh[\s\S]*?\brule\b|hardev[\s\S]*?\bstep\b[\s\S]*?\brule\b|\bstep\s+rule\b")
TOKEN = re.compile(
    r"""'[^']*'|"(?:[^"\\$`]|\\["\\])*"|[^\s"'$`<>(){};&|\\#!~*?\[\]]+|(?P<join>&&|\|\||[;|\n])|[ \t]+"""
)
READERS = {"grep", "cat", "head", "tail", "wc", "jq"}
SEARCH_FLAGS = re.compile(
    r"-(?:[A-CeFfHhilnNoqrsSuvwxz0-9]+)|--(?:line-number|fixed-strings|ignore-case|smart-case|"
    r"no-heading|with-filename|files-with-matches|count|hidden|no-ignore|glob=.+|type=.+|regexp=.+)"
)
GIT_FLAGS = re.compile(
    r"-(?:[A-CeFGilnSpqwvx0-9]+)|--(?:all|stat|oneline|no-patch|name-only|name-status|no-ext-diff|"
    r"no-textconv|cached|staged|full-index|fixed-strings|line-number|ignore-case|format=.+|pretty(?:=.+)?|max-count=\d+)"
)
SED_PRINT = re.compile(r"(?:\d+(?:,\d+)?|/[^/\n]*/)?p")
AWK_VALUE = r'(?:\$\d+|\d+|"[^"\\]*")'
AWK_PRINT = re.compile(rf"(?:/[^/\n]*/\s*)?\{{\s*print(?:\s+{AWK_VALUE}(?:\s*,\s*{AWK_VALUE})*)?\s*\}}")


def literal_options(args, flags):
    for arg in args:
        if arg == "--":
            return True
        if arg.startswith("-") and arg != "-" and not flags.fullmatch(arg):
            return False
    return True


def reader(words):
    name, *args = words
    if name in READERS:
        return True
    if name == "rg":
        return literal_options(args, SEARCH_FLAGS)
    if name == "git":
        return bool(args and args[0] in ("log", "show", "diff", "grep") and literal_options(args[1:], GIT_FLAGS))
    if name == "sed":
        return len(args) >= 2 and args[0] == "-n" and SED_PRINT.fullmatch(args[1]) and files(args[2:])
    if name == "awk":
        return bool(args and AWK_PRINT.fullmatch(args[0]) and files(args[1:]))
    if name == "less":
        return not any(arg.startswith("+") for arg in args) and literal_options(args, re.compile(r"-[FRXSNi]+"))
    return False


def files(args):
    return all(not arg.startswith("-") and "=" not in arg for arg in args)


def read_only(command):
    # keep each unquoted shell separator, and reject syntax outside the literal token set
    start = end = 0
    try:
        for token in TOKEN.finditer(command):
            if token.start() != end:
                return False
            end = token.end()
            if token.lastgroup == "join":
                words = shlex.split(command[start:token.start()])
                if words and not reader(words):
                    return False
                start = end
        words = shlex.split(command[start:])
        return end == len(command) and (not words or reader(words))
    except ValueError:
        return False


if __name__ == "__main__":
    call = json.load(sys.stdin)
    command = (call.get("tool_input") or {}).get("command")
    if call.get("agent_id") and isinstance(command, str):
        command = re.sub(r"\\\r?\n", "", command)
        if RULING.search(command) and not read_only(command):
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                              "permissionDecision": "deny",
                              "permissionDecisionReason": "step rulings belong to the manager session"}}))
