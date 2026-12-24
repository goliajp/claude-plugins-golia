"""Which source files the Rust files of a commit may compile in as text: there a comment is content, not wording."""

import re
from functools import cached_property
from pathlib import PurePosixPath

from comment_lexer import Unclear, rust_code, rust_parts, rust_strings

# macros that compile the text of another file in; a derive of a template or an embedded directory does too
INCLUDES = re.compile(r"\binclude\w*\s*(?:!|as\b)|[Ee]mbed|\bTemplate\b|\bflate\s*!|#\s*\[\s*files\s*\(")
# a macro that takes a directory, or may take one; the other three take a file, whose name is looked up in every string
DIRECTORY = re.compile(r"\b(?!include(?:_str|_bytes)?\b)\w*(?:include|embed)\w*\s*!\s*[(\[{]\s*|#\s*!?\s*\[[^\]]*?\bfolder\s*=\s*")
DERIVE = re.compile(r"\bderive\s*\([^)]*Embed\w*[^)]*\)(.*?)\b(?:struct|enum|union)\b", re.S)
FOLDER = re.compile(r"\bfolder\s*=")
LITERAL = re.compile(r'(?:r(#*))?"([^"\\]*)"(?(1)\1)\s*[,)\]}]')
RENAMED = re.compile(r"\b\w*(?:include|[Ee]mbed)\w*\s+as\s+\w")
STRING = re.compile(r'(?:b|c)?r?(#*)"(.*)"\1', re.S)
# `include!` compiles code in, where a comment does not count; what is directly inside it, up to the `concat!`
IN_INCLUDE = re.compile(r"(?<!\S)include ! [(\[{] (?:(?:: : )?(?:std|core) : : )?$")


def joins_rust_name(text):
    """whether a `concat!` puts the name of a Rust file together, wherever its result goes: a macro may hand it on"""
    if not re.search(r"\bconcat\b", text):
        return False
    try:
        parts = [part for _, part in rust_parts(text) if not part.isspace() and not part.startswith("//")]
    except Unclear:
        return True
    for at, part in enumerate(parts):
        if part != "concat" or parts[at + 1:at + 2] != ["!"] or IN_INCLUDE.search(" ".join(parts[max(at - 8, 0):at]) + " "):
            continue
        depth, strings = 0, []
        for inner in parts[at + 2:]:
            depth += (inner in ("(", "[", "{")) - (inner in (")", "]", "}"))
            if not depth:
                break
            if string := STRING.fullmatch(inner):
                strings.append(string[2])
        # a string with a slash before the name holds all of it, and is looked up like any other string
        for end, string in enumerate(strings, 1):
            if "/" not in string and "".join(strings[:end]).lower().endswith(".rs"):
                return True
    return False


def directories(text):
    """the names of the directories a Rust file embeds; None when one of them cannot be read from the file"""
    if not (DIRECTORY.search(text) or DERIVE.search(text) or RENAMED.search(text)):
        return set()
    try:
        code = rust_code(text)
    except Unclear:
        return None
    if RENAMED.search(code) or any(not FOLDER.search(m[1]) for m in DERIVE.finditer(code)):
        return None
    names = set()
    for found in DIRECTORY.finditer(code):
        literal = LITERAL.match(code, found.end())
        path = literal[2].removeprefix("$CARGO_MANIFEST_DIR") if literal else "$"
        name = PurePosixPath(path).name
        if "$" in path or "{" in path or name in ("", ".."):  # the last two stand for the package or what is above it
            return None
        names.add(name.lower())
    return names


class Included:
    """the files that the Rust files of a commit may compile in as text"""

    def __init__(self, commits, sha):
        self.commits, self.sha, self.strings = commits, sha, {}

    @cached_property
    def sources(self):
        """every Rust file when one of them can compile in other files, else none"""
        texts = self.commits.rust_sources(self.sha)
        return texts if any(map(INCLUDES.search, texts)) else []

    @cached_property
    def embedded(self):
        """the names of the embedded directories; None when one, or the name of a file, is not known"""
        found = [directories(text) for text in self.sources if INCLUDES.search(text)]
        return None if None in found or any(map(joins_rust_name, self.sources)) else set().union(*found)

    def named(self, name):
        """whether a string of a Rust file names the file: a macro may get the name from another file"""
        wanted = re.compile(r"(?<!\w)" + re.escape(name) + r"(?!\w)", re.I)
        for at, text in enumerate(self.sources):
            if wanted.search(text):
                if at not in self.strings:
                    self.strings[at] = rust_strings(text)
                if wanted.search(self.strings[at]):
                    return True
        return False

    def problem(self, path):
        name = PurePosixPath(path)
        if not self.sources:
            return None
        if name.suffix.lower() != ".rs":
            return "a Rust file of this commit compiles in the text of other files"
        if self.embedded is None:
            return "a Rust file compiles in files whose names or directory the kernel cannot read"
        if self.embedded & {part.lower() for part in name.parts[:-1]}:
            return "a Rust file embeds a directory of this name"
        if self.named(name.name):
            return "a Rust file may compile its text in: a string names the file"
        return None
