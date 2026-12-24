"""Which source files the Rust files of a commit may compile in as text: there a comment is content, not wording."""

import re
from functools import cached_property
from pathlib import PurePosixPath

from comment_lexer import Unclear, rust_code, rust_strings

# macros that compile the text of another file in; a derive of a template or an embedded directory does too
INCLUDES = re.compile(r"\binclude\w*\s*(?:!|as\b)|[Ee]mbed|\bTemplate\b")
# a macro that takes a directory, or may take one; the other three take a file, whose name is looked up in every string
DIRECTORY = re.compile(r"\b(?!include(?:_str|_bytes)?\b)\w*(?:include|embed)\w*\s*!\s*[(\[{]\s*|#\s*!?\s*\[[^\]]*?\bfolder\s*=\s*")
DERIVE = re.compile(r"\bderive\s*\([^)]*Embed\w*[^)]*\)(.*?)\b(?:struct|enum|union)\b", re.S)
FOLDER = re.compile(r"\bfolder\s*=")
LITERAL = re.compile(r'(?:r(#*))?"([^"\\]*)"(?(1)\1)\s*[,)\]}]')
RENAMED = re.compile(r"\b\w*(?:include|[Ee]mbed)\w*\s+as\s+\w")
# the name of the file is put together from parts; `include!` compiles code in, where a comment does not count
JOINED_NAME = re.compile(r'\binclude_(?:str|bytes)\s*!\s*[(\[{]\s*concat\s*!(?:[^;](?!\binclude))*?"\.rs"')


def directories(text):
    """the names of the directories a Rust file embeds; None when one of them cannot be read from the file"""
    if not (DIRECTORY.search(text) or DERIVE.search(text) or RENAMED.search(text) or JOINED_NAME.search(text)):
        return set()
    try:
        code = rust_code(text)
    except Unclear:
        return None
    if RENAMED.search(code) or JOINED_NAME.search(code) or any(not FOLDER.search(m[1]) for m in DERIVE.finditer(code)):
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
        """the names of the embedded directories; None when one is not known"""
        found = [directories(text) for text in self.sources if INCLUDES.search(text)]
        return None if None in found else set().union(*found)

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
