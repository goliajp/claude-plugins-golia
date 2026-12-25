"""The lines of a source file without its ordinary whole-line comments, to tell a change of wording from one of code.

Only `//` lines in Rust and `#` lines in Python are left out. Every other comment (documentation, a block
comment, one behind code) stays, and a file that cannot be read with certainty raises Unclear: taking wording for code
costs one more review, the other mistake lets a change of code pass unreviewed.
"""

import ast
import io
import re
import tokenize
from difflib import SequenceMatcher

SUFFIXES = {".rs": "rust", ".py": "python"}
# a comment with one of these anywhere is read by a compiler, a linter, a test runner or another tool
WORDS = re.compile(
    r"[@#]\w|#:|-\*-|%%|<reference|//[@~]|\b(?:no-?)?(?:pragma|coding|type:|fmt:|"
    r"isort|mypy|pyright|pyre-|pyrefly|pytype|pylint|flake8|ruff|yapf|autopep8|black:|bandit|sourcery|doctest|eslint|oxlint|"
    r"biome|dprint|prettier|js[hl]int|tslint|deno-|istanbul|[cv]8 ignore|webpack|globals?\b|fall\W*through|[lg]cov|grcov|"
    r"llvm-cov|tarpaulin|coverage|cov:|swift-?lint|swift-?format|swift-|clang-|rustfmt|clippy|miri|kani|cbindgen|bindgen|"
    r"codegen|carve-out|(?:code|auto)\W*generated|do not (?:edit|modify)|(?:end)?region\b|anchor|spdx|copyright|licen[sc]e|"
    r"safety|run:|cspell|spell-?check|codespell|typos|taplo|tidy-|keep-sorted|renovate|dependabot|release-please|"
    r"bump-?(?:my-)?version|cargo-|reuse-ignore(?:start|end)|semgrep|sonar|codeql|lgtm|gitleaks|trufflehog|checkov|trivy|snyk|skipcq|"
    r"(?:build|check|run)-(?:pass|fail|flags|rustfix)|(?:ignore|only|needs|disable|enable|allow|skip|suppress|expect)-\w)|"
    r"\bno[ -]?(?:qa|sec|lint|pep8|inspection|pycln|sort|reorder)\b|\bnolint|\bno\W*cover|\w-(?:ignore|disable|enable|skip|suppress)\b|__pure__|"
    r"_(?:excl|start|stop|end)_", re.I)
# `word: …` and `word=…` at the start of a comment, or of a second one behind it, is the form of a setting
SETTING = re.compile(r"(?:^\s*|#|//)\W*[a-z][\w-]*\s?[:=](?![:=])", re.M)
# a comment line more or less changes what these return
LINE_NUMBERS = re.compile(r"\bline!|Location::caller|\.line\(\)|lineno")
# a program with one of these may read its own source, comments included
READS_ITSELF = {"rust": re.compile(r"\bfile!"),
                "python": re.compile(r"__file__|argv\[0\]|\binspect\b|linecache|currentframe|getsource|getcomments|get_source")}
RUST = re.compile(r'''(?P<comment>//[^\n]*) | (?P<block>/\*) | (?:b|c)?r(?P<hashes>\#*)"(?:.*?)"(?P=hashes)
                      | "(?:[^"\\]|\\.)*" | '(?:\\.[^'\n]*|[^\\'\n])' | \w+ | [^"\w]''', re.X | re.S)


class Unclear(Exception):
    """the file cannot be split into code and comments with certainty"""


def block_end(text, at):
    """the end of the Rust block comment that begins at `at`; they nest"""
    depth = 0
    for mark in re.compile(r"/\*|\*/").finditer(text, at):
        depth += 1 if mark[0] == "/*" else -1
        if not depth:
            return mark.end()
    raise Unclear("a block comment is not closed")


def rust_parts(text):
    """[(offset, token)] of a Rust file; a block comment is left out"""
    at = 0
    while at < len(text):
        if not (found := RUST.match(text, at)):
            raise Unclear("a string is not closed")
        if found["block"]:
            at = block_end(text, at)
            continue
        yield at, found[0]
        at = found.end()


def rust_code(text):
    """a Rust file without its comments"""
    return "".join(" " if part.startswith("//") else part for _, part in rust_parts(text))


def rust_strings(text):
    """the string literals of a Rust file, one per line; all of its text when it cannot be split"""
    try:
        return "\n".join(part for _, part in rust_parts(text) if re.match(r'(?:b|c)?r?#*"', part))
    except Unclear:
        return text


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
    line = last = 0
    for at, part in rust_parts(text):
        if part.startswith("//"):
            line, last = line + text.count("\n", last, at), at
            if not part.startswith(("///", "//!")) and not text[text.rfind("\n", 0, at) + 1:at].strip():
                yield line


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


def split(suffix, text):
    """(code, remarks): what is left of a source file without its whole-line comments, comparable with another version of
    it, and for each line left, and the end, the comment lines that were above it"""
    if "\0" in text or re.search("\r(?!\n)", text):
        raise Unclear("a NUL byte or an unusual line ending")
    lang, lines = SUFFIXES[suffix], text.split("\n")
    if READS_ITSELF[lang].search(text):
        raise Unclear("the program may read its own source")
    dropped = set()
    for run in blocks({"rust": rust_lines, "python": python_lines}[lang](text)):
        # the line above the comment is looked at too
        if any(line.rstrip().endswith("\\") for line in lines[max(run[0] - 1, 0):run[-1] + 1]):
            raise Unclear("a line next to a comment ends in a backslash")
        body = "\n".join(lines[at] for at in run)
        if not WORDS.search(body) and not SETTING.search(body):
            dropped.update(run)
    kept, remarks = [], [[]]
    for at, line in enumerate(lines):
        if at in dropped:
            remarks[-1].append(line)
        else:
            kept.append(line)
            remarks.append([])
    # a shebang works on the first line only
    first = lines[0] if lines[0].startswith("#!") else ""
    return (first, len(lines) if LINE_NUMBERS.search(text) else 0, kept), remarks


def short_change(before, after):
    """the first comment line that differs between the remarks of two versions with the same code and has fewer than
    three words separated by spaces: a comment for a tool is mostly that short"""
    for old, new in zip(before, after):
        for tag, i, j, k, m in SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
            for line in old[i:j] + new[k:m] if tag != "equal" else ():
                if sum(any(c.isalnum() for c in word) for word in line.split()) < 3:
                    return line.strip()
    return None
