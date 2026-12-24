"""The lines of a source file without its ordinary whole-line comments, to tell a change of wording from one of code.

Only `//` lines in Rust and `#` lines in Python and TOML are left out. Every other comment (documentation, a block
comment, one behind code) stays, and a file that cannot be read with certainty raises Unclear: taking wording for code
costs one more review, the other mistake lets a change of code pass unreviewed.
"""

import ast
import io
import re
import tokenize

SUFFIXES = {".rs": "rust", ".py": "python", ".toml": "toml"}
# a comment with one of these anywhere is read by a compiler, a linter, a test runner or another tool
WORDS = re.compile(
    r"[@#]\w|#:|-\*-|%%|<reference|//[@~]|\b(?:no ?qa|nosec|no ?lint|no ?inspection|pragma|coding|type:|fmt:|isort|mypy|"
    r"pyright|pylint|flake8|ruff|yapf|black:|doctest|eslint|oxlint|biome|prettier|js[hl]int|tslint|deno-|istanbul|"
    r"[cv]8 ignore|webpack|globals?\b|fall\W*through|[lg]cov|grcov|llvm-cov|tarpaulin|coverage|no\W*cover|cov:|"
    r"swift-?lint|swift-?format|swift-|clang-|rustfmt|clippy|codegen|carve-out|(?:code|auto)\W*generated|"
    r"do not (?:edit|modify)|(?:end)?region\b|anchor|spdx|copyright|licen[sc]e|safety|run:|check-pass|run-pass|cspell|"
    r"spell-?check|codespell|typos|taplo|renovate|dependabot|cargo-|semgrep|sonar|codeql|lgtm|gitleaks|skipcq)|__pure__|"
    r"_(?:excl|start|stop|end)_", re.I)
# `word: …` and `word=…` at the start of a comment, or of a second one behind it, is the form of a setting
SETTING = re.compile(r"(?:^\s*|#|//)\W*[a-z][\w-]*\s?[:=](?![:=])", re.M)
# a comment line more or less changes what these return
LINE_NUMBERS = re.compile(r"\bline!|Location::caller|\.line\(\)|lineno|currentframe|getsource")
TOML = re.compile(r'''(?P<comment>\#[^\n]*) | """(?:[^\\]|\\.)*?"{3,5} | \'\'\'.*?'{3,5}
                      | "(?!"")(?:[^"\\\n]|\\.)*" | '(?!\'\')[^'\n]*' | [^"'\#]+''', re.X | re.S)
RUST = re.compile(r'''(?P<comment>//[^\n]*) | (?P<block>/\*) | (?:b|c)?r(?P<hashes>\#*)"(?:.*?)"(?P=hashes)
                      | "(?:[^"\\]|\\.)*" | '(?:\\.[^'\n]*|[^\\'\n])' | \w+ | [^"\w]''', re.X | re.S)


class Unclear(Exception):
    """the file cannot be split into code and comments, or code blocks and prose, with certainty"""


def block_end(text, at):
    """the end of the Rust block comment that begins at `at`; they nest"""
    depth = 0
    for mark in re.compile(r"/\*|\*/").finditer(text, at):
        depth += 1 if mark[0] == "/*" else -1
        if not depth:
            return mark.end()
    raise Unclear("a block comment is not closed")


def comments(pattern, text):
    """the offsets at which the line comments of a Rust or TOML file begin"""
    at = 0
    while at < len(text):
        if not (found := pattern.match(text, at)):
            raise Unclear("a string is not closed")
        if found["comment"]:
            yield at
        at = block_end(text, at) if found.groupdict().get("block") else found.end()


def whole_lines(pattern, text):
    """the numbers of the lines that hold nothing but a line comment"""
    line = last = 0
    for at in comments(pattern, text):
        line, last = line + text.count("\n", last, at), at
        if not text[text.rfind("\n", 0, at) + 1:at].strip():
            yield line


def python_lines(text):
    if re.search(r"^\s*#\s*///", text, re.M):
        raise Unclear("comments hold the metadata of a script")
    if any(re.match(r"\s*#.*coding[:=]", line) for line in text.split("\n")[:2]):
        raise Unclear("a comment names the encoding of the file")
    try:
        ast.parse(text)  # an older interpreter would split newer syntax wrongly instead of refusing it
        tokens = list(tokenize.generate_tokens(io.StringIO(text).readline))
    except (SyntaxError, ValueError, tokenize.TokenError) as error:
        raise Unclear(f"python3 cannot parse it: {error}") from error
    inside = 0  # an f-string can print the text between its braces, comments included
    for token in tokens:
        name = tokenize.tok_name[token.type]
        inside += name in ("FSTRING_START", "TSTRING_START")
        inside -= name in ("FSTRING_END", "TSTRING_END")
        if name == "COMMENT" and not inside and not token.line[:token.start[1]].strip():
            yield token.start[0] - 1


def rust_lines(text):
    if re.match(r"\s*---|#!(?!\[)", text):
        raise Unclear("it is a script with a header")
    if re.search(r"//~|^\s*//@", text, re.M):
        raise Unclear("comments hold what a compiler test expects")
    lines = text.split("\n")
    for at in whole_lines(RUST, text):
        if not lines[at].lstrip().startswith(("///", "//!")):
            yield at


def blocks(numbers):
    """runs of neighbouring lines: a comment for tools may apply to the line below it, or go over several"""
    run = []
    for at in numbers:
        if run and at != run[-1] + 1:
            yield run
            run = []
        run.append(at)
    if run:
        yield run


def code_of(suffix, text):
    """what is left of a source file without its whole-line comments, comparable with another version of it"""
    if "\0" in text or re.search("\r(?!\n)", text):
        raise Unclear("a NUL byte or an unusual line ending")
    lang, lines = SUFFIXES[suffix], text.split("\n")
    numbers = {"rust": rust_lines, "python": python_lines, "toml": lambda source: whole_lines(TOML, source)}[lang](text)
    dropped = set()
    for run in blocks(numbers):
        # the line above the comment is looked at too
        if any(line.rstrip().endswith("\\") for line in lines[max(run[0] - 1, 0):run[-1] + 1]):
            raise Unclear("a line next to a comment ends in a backslash")
        body = "\n".join(lines[at] for at in run)
        if not WORDS.search(body) and not SETTING.search(body):
            dropped.update(run)
    kept = [line for at, line in enumerate(lines) if at not in dropped]
    # a shebang works on the first line only
    return lines[0] if lines[0].startswith("#!") else "", len(lines) if LINE_NUMBERS.search(text) else 0, kept
