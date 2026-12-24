"""The code of a source file without its comments, to tell a change of wording from a change of code.

Where a file cannot be read with certainty, or a comment is one that tools read, the answer is that it is code: that
costs one more review, the other mistake lets a change of code pass unreviewed.
"""

import ast
import io
import re
import tokenize

SUFFIXES = {".rs": "rust", ".ts": "js", ".mts": "js", ".cts": "js", ".js": "js", ".mjs": "js", ".cjs": "js",
            ".swift": "swift", ".c": "c", ".h": "c", ".cc": "c", ".cpp": "c", ".hpp": "c", ".m": "c", ".mm": "c",
            ".toml": "toml", ".py": "python"}
NESTED = ("rust", "swift")
MULTILINE = ("rust",)  # an ordinary "…" string may go over several lines
# a comment line that starts like this is read by a compiler, a linter or a test runner: `noqa`, `@ts-expect-error`,
# `#region`, `eslint-disable-line`, and outside doc comments, whose prose may wrap before such a word, `type: ignore`
# or `compile-flags: -O`
HEADER = re.compile(r"^\W*[a-z][\w-]*\s?[:=](?![:=])")
DOC = ("///", "//!", "/**", "/*!")
DIRECTIVE = re.compile(r"^\W*(?:[@#]\w|-\*-|<reference|(?i:code generated|noqa|noinspection|"
                       r"nolint|nosec|pragma|eslint|prettier|biome|deno-|istanbul|[cv]8 ignore|webpack|jshint|swiftlint|"
                       r"swiftformat|swift-|clang-|rustfmt|codegen|carve-out|__pure__))")
KEYWORDS = {"return", "typeof", "case", "in", "of", "delete", "void", "throw", "new", "else", "do", "instanceof",
            "yield", "await"}
WORD = re.compile(r"[^\W\d][\w$]*|\$[\w$]*")
NUMBER = {"c": re.compile(r"\d(?:'?[\w.])*")}
PLAIN_NUMBER = re.compile(r"\d\w*")
SWIFT_QUOTE = re.compile(r'(#*)("""|")')
RAW = {"rust": re.compile(r'(?:b|c)?r(#*)"'), "c": re.compile(r'(?:u8|u|U|L)?R"([^()\\\s]{0,16})\(')}


class Unclear(Exception):
    """the file cannot be split into code and comments with certainty"""


class Lexer:
    def __init__(self, text, lang):
        self.text, self.lang = text, lang
        self.out = []
        self.previous = ""   # the last token of code: tells a division from a regular expression
        self.fenced = False  # inside the code block of a Rust doc comment, which `cargo test` runs
        self.help = lang == "rust" and "clap" in text  # doc comments may be the program's own help text

    def run(self):
        at = 0
        while at < len(self.text):
            at = self.step(at)
        if self.fenced:
            raise Unclear("a code block in a doc comment is not closed")
        return "".join(self.out)

    def step(self, at):
        """take the token at `at`; returns where the next one begins"""
        text, lang = self.text, self.lang
        char = text[at]
        if lang == "toml":
            if char == "#":
                return self.line_comment(at)
        elif text.startswith("//", at):
            return self.line_comment(at)
        elif text.startswith("/*", at):
            return self.block_comment(at)
        if (raw := RAW.get(lang)) and (found := raw.match(text, at)):
            close = '"' + found[1] if lang == "rust" else ")" + found[1] + '"'
            return self.code(at, self.find(close, found.end()))
        if found := WORD.match(text, at) or NUMBER.get(lang, PLAIN_NUMBER).match(text, at):
            return self.code(at, found.end())
        if lang == "swift" and (found := SWIFT_QUOTE.match(text, at)):
            return self.code(at, self.quoted(found.end(), found[2] + found[1], "\\" + found[1]))
        if lang == "toml" and text[at:at + 3] in ('"""', "'''"):
            return self.code(at, self.quoted(at + 3, text[at:at + 3], "\\" if char == '"' else None))
        if char == "`" and lang == "js":
            return self.code(at, self.quoted(at + 1, "`", "\\"))
        if char == "'" and lang == "rust":
            return self.code(at, self.rust_char(at))
        if char == '"' or char == "'" and lang in ("js", "c", "toml"):
            return self.code(at, self.quoted(at + 1, char, None if lang == "toml" and char == "'" else "\\"))
        if char == "/" and lang == "js" and self.regex_here():
            return self.code(at, self.regex(at), ")")
        if (char == "\\" and not (lang == "c" or lang == "swift" and re.match(r"\\[\w.(]", text[at:at + 2]))
                or lang == "swift" and text.startswith("#/", at)):
            raise Unclear("a regular expression or an escape outside a string")
        if char.isspace():
            self.out.append(char)
            return at + 1
        return self.code(at, at + 1)

    def code(self, start, end, previous=None):
        token = self.text[start:end]
        self.previous = previous or token
        self.out.append(token.replace("\n", "\0"))  # a line of a string is no line of code: blank ones count
        return end

    def find(self, what, at):
        end = self.text.find(what, at)
        if end < 0:
            raise Unclear(f"no closing {what}")
        return end + len(what)

    def rust_char(self, at):
        if self.text[at + 1:at + 2] == "\\":
            return self.find("'", at + 3)
        return at + 3 if self.text[at + 2:at + 3] == "'" else at + 1  # else a lifetime

    def quoted(self, at, close, escape):
        """the end of a string whose content begins at `at`; what an interpolation holds is part of the string"""
        text, several = self.text, len(close.strip("#")) == 3 or close == "`" or self.lang in MULTILINE
        while at < len(text):
            if text.startswith(close, at):
                return at + len(close)
            if escape and text.startswith(escape, at):
                at += len(escape)
                if self.lang == "swift" and text.startswith("(", at):
                    at = self.interpolation(at + 1, "(", ")")
                else:
                    at += 1
            elif close == "`" and text.startswith("${", at):
                at = self.interpolation(at + 2, "{", "}")
            elif text[at] == "\n" and not several:
                raise Unclear("a string runs over the end of its line")
            else:
                at += 1
        raise Unclear("a string is not closed")

    def interpolation(self, at, opening, closing):
        inner, depth = Lexer(self.text, self.lang), 1
        while at < len(self.text):
            char = self.text[at]
            depth += (char == opening) - (char == closing)
            if not depth:
                return at + 1
            at = inner.step(at)
        raise Unclear("an interpolation is not closed")

    def regex_here(self):
        last = self.previous
        if last == "}":
            raise Unclear("a / after } may begin a regular expression")
        return last in KEYWORDS or not (last and (last[-1].isalnum() or last[-1] in "_$)]\"'`"))

    def regex(self, at):
        inside, at = False, at + 1
        while at < len(self.text) and self.text[at] != "\n":
            char = self.text[at]
            if char == "/" and not inside:
                return at + 1
            inside = char == "[" or inside and char != "]"
            at += 2 if char == "\\" else 1
        raise Unclear("a / that is neither a division nor a regular expression")

    def line_comment(self, at):
        end = at
        while True:
            end = self.text.find("\n", end)
            if end < 0:
                end = len(self.text)
            if self.lang == "c" and self.text[at:end].rstrip("\r").endswith("\\") and end < len(self.text):
                end += 1  # a backslash carries the comment on to the next line
                continue
            return self.comment(at, end)

    def block_comment(self, at):
        end, depth = at + 2, 1
        while depth:
            closing = self.text.find("*/", end)
            if closing < 0:
                raise Unclear("a comment is not closed")
            opening = self.text.find("/*", end, closing) if self.lang in NESTED else -1
            depth += 1 if opening >= 0 else -1
            end = (opening if opening >= 0 else closing) + 2
        return self.comment(at, end)

    def comment(self, start, end):
        body = self.text[start:end]
        if self.read_by_tools(body):
            self.out.append(body)
        else:
            self.out.append(" \n" if "\n" in body else " ")
        return end

    def read_by_tools(self, body):
        doc = body.startswith(DOC)
        if any(DIRECTIVE.match(line) or not doc and HEADER.match(line) for line in body.split("\n")):
            return True
        if self.lang != "rust" or not doc:
            return False
        if body.startswith("//"):
            fence = "```" in body or "~~~" in body
            kept = self.fenced or fence or body[3:].startswith(" " * 5)
            self.fenced ^= fence
            return kept or self.help
        return self.help or "```" in body or "~~~" in body


def python_code(text):
    """the tokens of a Python file with their columns; a docstring is code, programs print it"""
    try:
        ast.parse(text)  # an older interpreter would split newer syntax wrongly instead of refusing it
        tokens = list(tokenize.generate_tokens(io.StringIO(text).readline))
    except (SyntaxError, ValueError, tokenize.TokenError) as error:
        raise Unclear(f"python3 cannot parse it: {error}") from error
    kept = []
    for token in tokens:
        if token.type == tokenize.COMMENT:
            if token.string.startswith("#!") or "coding" in token.string or DIRECTIVE.match(token.string) \
                    or HEADER.match(token.string):
                kept.append(token.string)
        elif token.type == tokenize.NEWLINE:
            kept.append("\n")
        elif token.type != tokenize.NL:
            kept.append((token.type, token.string, token.start[1]))
    return kept


def code_of(suffix, text):
    """what is left of a source file without its comments, comparable with another version of it; raises Unclear"""
    lang = SUFFIXES[suffix]
    if re.search("\r(?!\n)", text) or lang == "js" and re.search("[\u2028\u2029]", text):
        raise Unclear("an unusual line ending")
    if lang == "python":
        return python_code(text)
    if suffix == ".js" and re.search(r"</[A-Za-z>]|/>", text):
        raise Unclear("it may hold JSX")
    lines = Lexer(text, lang).run().split("\n")
    return [line.rstrip() for line in lines if line.strip()]
