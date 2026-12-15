"""Keep subagent Bash calls mentioning a ruling within a read-only shell subset."""

import json
import re
import shlex
import sys

RULING = re.compile(r"step\.ruling|step\.sh[\s\S]*?\brule\b|hardev[\s\S]*?\bstep\b[\s\S]*?\brule\b|\bstep\s+rule\b")
ANSI_QUOTED = re.compile(r"\$'((?:\\.|[^'\\])*)'", re.S)
ANSI_ESCAPE = re.compile(r"\\(x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}|[0-7]{1,3}|.)", re.S)
ANSI_CONTROL = dict(zip("abeEfnrtv", "\a\b\x1b\x1b\f\n\r\t\v"))
RULING_CHARS = re.compile(r"[^a-z0-9._/\s-]")
TOKEN = re.compile(
    r'''(?P<stderr>(?<![^\s;&|])2>[ \t]*/dev/null(?=$|[\s;&|]))|'[^']*'|"(?:[^"\\$`]|\\["\\])*"'''
    r"""|[^\s"'$`<>(){};&|\\#!~]+|(?P<join>&&|\|\||[;|\n])|[ \t]+"""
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


def ansi_escape(match):
    escape = match[1]
    if len(escape) > 1 and escape[0] in "xuU":
        value = int(escape[1:], 16)
        return chr(value) if value <= 0x10FFFF else ""
    if escape[0] in "01234567":
        return chr(int(escape, 8) % 256)
    return ANSI_CONTROL.get(escape, escape)


def mentions_ruling(command):
    if RULING.search(RULING_CHARS.sub("", command.lower())):
        return True
    decoded = ANSI_QUOTED.sub(lambda match: ANSI_ESCAPE.sub(ansi_escape, match[1]), command)
    return RULING.search(RULING_CHARS.sub("", decoded.lower())) is not None


def non_ruling_verb(verb):
    return bool(verb) and verb.lower() != "rule"


def ordinary_step(words):
    command, *rest = words
    name = command.rsplit("/", 1)[-1].lower()
    if name in ("bash", "sh"):
        if rest and rest[0] == "--":
            rest = rest[1:]
        if not rest or rest[0].startswith("-"):
            return False
        command, *rest = rest
        name = command.rsplit("/", 1)[-1].lower()
        return name == "step.sh" and bool(rest) and non_ruling_verb(rest[0])
    if name == "step.sh":
        return bool(rest) and non_ruling_verb(rest[0])
    if name != "hardev":
        return False
    args = iter(rest)
    verbs = []
    options = True
    for arg in args:
        if options and arg == "--":
            options = False
        elif options and arg in ("--project", "--lane"):
            next(args, None)
        elif not options or (arg != "--json" and not arg.startswith(("--project=", "--lane="))):
            verbs.append(arg)
        if len(verbs) == 2:
            return verbs[0] == "step" and non_ruling_verb(verbs[1])
    return False


def literal_options(args, flags):
    for arg in args:
        if arg == "--":
            return True
        if arg.startswith(("*", "?", "[")):
            return False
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
    return all(not arg.startswith(("-", "*", "?", "[")) and "=" not in arg for arg in args)


def benign_segment(segment, separator=None):
    words = shlex.split("".join(segment))
    if not words:
        return True
    if words[0] == "cd":
        return (separator == "&&" and len(words) == 2 and bool(words[1])
                and not words[1].startswith("-") and not set(words[1]) & set("*?[]"))
    return reader(words) or ordinary_step(words)


def permitted(command):
    # Use the original shell text to check exceptions. Normalization is only for detecting ruling text.
    segment, end = [], 0
    try:
        for token in TOKEN.finditer(command):
            if token.start() != end:
                return False
            end = token.end()
            if token.lastgroup == "join":
                if not benign_segment(segment, token[0]):
                    return False
                segment.clear()
            elif token.lastgroup != "stderr":
                segment.append(token[0])
        return end == len(command) and benign_segment(segment)
    except ValueError:
        return False


if __name__ == "__main__":
    call = json.load(sys.stdin)
    tool_input = call.get("tool_input") if isinstance(call, dict) else None
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str):
        sys.exit(1)
    if call.get("agent_id"):
        command = re.sub(r"\\\r?\n", "", command)
        if mentions_ruling(command) and not permitted(command):
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                              "permissionDecision": "deny",
                              "permissionDecisionReason": "step rulings belong to the manager session"}}))
