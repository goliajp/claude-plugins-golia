"""Keep subagent Bash calls mentioning a ruling within a read-only shell subset."""

from fnmatch import fnmatchcase
import json
import re
import shlex
import sys

RULING = re.compile(r"step\.ruling|step\.sh[\s\S]*?\brule\b|hardev[\s\S]*?\bstep\b[\s\S]*?\brule\b|\bstep\s+rule\b")
BUNDLE_VERBS = {
    "bundle": {"open", "revise", "park", "close", "bind"},
    "round": {"bind", "attribute"},
    "lane": {"accept"},
    "manager": {"verify"},
}
BUNDLE_EVENTS = {"bundle.open", "bundle.revise", "bundle.park", "bundle.close",
                 "round.unbundled", "round.attributed", "lane.accepted", "manager.verify"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
ANSI_QUOTED = re.compile(r"\$'((?:\\.|[^'\\])*)'", re.S)
ANSI_ESCAPE = re.compile(r"\\(x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}|[0-7]{1,3}|.)", re.S)
ANSI_CONTROL = dict(zip("abeEfnrtv", "\a\b\x1b\x1b\f\n\r\t\v"))
RULING_CHARS = re.compile(r"[^a-z0-9._/\s-]")
TOKEN = re.compile(
    r'''(?P<stderr>(?<![^\s;&|])2>[ \t]*/dev/null(?=$|[\s;&|]))|'[^']*'|"(?:[^"\\$`]|\\["\\])*"'''
    r"""|[^\s"'$`<>(){};&|\\#!~]+|(?P<join>&&|\|\||[;|\n])|[ \t]+"""
)
READERS = {"grep", "cat", "head", "tail", "wc", "jq"}
STEP_VERBS = {"add", "start", "retry", "note", "done", "fail", "replan", "drop", "list", "next"}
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
    return bool(RULING.search(RULING_CHARS.sub("", decoded.lower()))) or glob_ruling(command)


def command_words(words):
    parsed = []
    words = iter(words)
    for word in words:
        if word in ("--project", "--lane"):
            next(words, None)
        elif word not in ("--json", "--") and not word.startswith(("--project=", "--lane=")):
            parsed.append(word)
    return parsed


def bundle_segment(words):
    while words and ASSIGNMENT.match(words[0]):
        words = words[1:]
    if not words:
        return False
    name, *args = words
    name = name.rsplit("/", 1)[-1].lower()
    if name in ("bash", "sh", "exec", "command"):
        return bundle_segment(args[1:] if args[:1] == ["--"] else args)
    if name == "lane_accept.sh":
        return True
    scripts = {"bundle.sh": "bundle", "round.sh": "round", "manager_log.sh": "manager",
               "event.sh": "event"}
    if name in scripts:
        args = [scripts[name], *args]
    elif name == "hardev":
        args = command_words(args)
    else:
        return False
    if len(args) < 2:
        return False
    noun, verb, *rest = args
    if noun == "event":
        kind = rest[0] if verb == "add" and rest else verb
        return kind in BUNDLE_EVENTS or kind.startswith("$")
    return noun in BUNDLE_VERBS and (verb in BUNDLE_VERBS[noun] or verb.startswith("$"))


def mentions_bundle_decision(command):
    try:
        return any(bundle_segment(words) for words, _ in shell_segments(command, bundle=True))
    except ValueError:
        return False


def step_verb(words):
    if not words:
        return None
    command, *rest = words
    name = command.rsplit("/", 1)[-1].lower()
    if name in ("bash", "sh"):
        if rest and rest[0] == "--":
            rest = rest[1:]
        if not rest or rest[0].startswith("-"):
            return None
        command, *rest = rest
        name = command.rsplit("/", 1)[-1].lower()
        return rest[0] if name == "step.sh" and rest else None
    if name == "step.sh":
        return rest[0] if rest else None
    if name != "hardev":
        return None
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
            return verbs[1] if verbs[0] == "step" else None
    return None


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


def benign_segment(words, separator):
    if not words:
        return True
    if words[0] == "cd":
        return (separator == "&&" and len(words) == 2 and bool(words[1])
                and not words[1].startswith("-") and not set(words[1]) & set("*?[]"))
    return reader(words) or step_verb(words) in STEP_VERBS


BUNDLE_TOKEN = re.compile(
    r"""(?P<stderr>(?<![^\s;&|])2>[ \t]*/dev/null(?=$|[\s;&|]))|'[^']*'|"(?:[^"\\`]|\\["\\])*" """
    r"""|[^\s"'`<>(){};&|\\#!~]+|(?P<join>&&|\|\||[;|\n])|[ \t]+|[12]?>>?""", re.VERBOSE
)

def shell_segments(command, bundle=False):
    segment, end = [], 0
    for token in (BUNDLE_TOKEN if bundle else TOKEN).finditer(command):
        if token.start() != end:
            raise ValueError("unsupported shell syntax")
        end = token.end()
        if token.lastgroup == "join":
            yield shlex.split("".join(segment)), token[0]
            segment.clear()
        elif token.lastgroup != "stderr":
            segment.append(token[0])
    if end != len(command):
        raise ValueError("unsupported shell syntax")
    yield shlex.split("".join(segment)), None


def glob_ruling(command):
    if not any(char in command for char in "*?["):
        return False
    # A verb glob can create a ruling even when stripping punctuation cannot spell it.
    try:
        return any(fnmatchcase("rule", verb) for words, _ in shell_segments(command)
                   if (verb := step_verb(words)) is not None)
    except ValueError:
        decoded = ANSI_QUOTED.sub(lambda match: ANSI_ESCAPE.sub(ansi_escape, match[1]), command)
        normalized = (RULING_CHARS.sub("", text.lower()) for text in (command, decoded))
        if not any("hardev" in text or "step.sh" in text for text in normalized):
            return False
        try:
            words = shlex.split(command)
        except ValueError:
            words = command.split()
        return any(fnmatchcase("rule", word.replace("'", "").replace('"', "")) for word in words)


def permitted(command):
    try:
        return all(benign_segment(words, separator) for words, separator in shell_segments(command))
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
        if mentions_bundle_decision(command) or (mentions_ruling(command) and not permitted(command)):
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                              "permissionDecision": "deny",
                              "permissionDecisionReason": "step rulings and bundle decisions belong to the manager session"}}))
