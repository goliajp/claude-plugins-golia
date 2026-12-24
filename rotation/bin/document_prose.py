"""The lines of a document that are not prose: code blocks, front matter, markup that programs read.

A document whose blocks cannot be told apart with certainty raises Unclear."""

import re

from comment_lexer import Unclear

SUFFIXES = {".md": "markdown", ".markdown": "markdown", ".rst": "rst", ".adoc": "adoc"}
FRONT_MATTER = re.compile(r"(---|\+\+\+)[ \t]*\r?\n.*?\n\1[ \t]*\r?(?:\n|$)", re.S)
FENCE = re.compile(r"(\s*(?:(?:[-*+]|\d{1,9}[.)])\s+)*)(?:(`{3,})[^`]*|(~{3,}).*)")
INDENTED = re.compile(r" {4}| {0,3}\t|[\s>]*(?:>|[-*+]|\d{1,9}[.)])(?: {5}| *\t)")
# includes, templates and markers of site generators and test extractors
MARKUP = re.compile(r"\{\{|\{%|:::|^\s*!!!|^\s*\[//\]|(?:^|\s)@[\w~./]")
HTML = re.compile(r"[\s>*+-]*<")
UNCLEAR_HTML = re.compile(r"<(?:pre|script|style|textarea|!\[|\?)|<!--(?!.*-->)", re.I)
ADOC_BLOCK = re.compile(r"(?:-{2,}|\.{4,}|\+{4,}|={4,}|/{4,}|\*{4,}|_{4,}|`{3,}.*|[|,:!]===.*|"
                        r"\[\W*(?:source|listing|literal|verse|stem|pass|subs|,).*)\s*$")
ADOC_KEPT = re.compile(r"\s|//|:[^:\s][^:]*:|\w+::|\[|\+\s*$")


def markdown(lines):
    kept, fence, html, blank = [], None, False, True
    for line in lines:
        text = line.strip()
        indent = len(line) - len(line.lstrip())
        if fence:
            mark, column = fence
            kept.append(line)
            closing = len(text) >= len(mark) and set(text) == {mark[0]}
            if closing and indent != column or text and (indent < column or column and "\t" in line[:indent]):
                raise Unclear("the end of a code block is not certain")
            fence = None if closing else fence
            continue
        if not text:
            html, blank = False, True
            continue
        if ">>>" in line or UNCLEAR_HTML.search(line):
            raise Unclear("it holds an interpreter session or raw HTML")
        if "```" in line or "~~~" in line:
            found = FENCE.fullmatch(line.rstrip("\r"))
            if not found or html:
                raise Unclear("the start of a code block is not certain")
            fence = found[2] or found[3], len(found[1])
            kept.append(line)
        elif (html := html or bool(HTML.match(line))) or INDENTED.match(line) or MARKUP.search(line):
            kept.append((line, blank))  # after a blank line it begins a code block, else it may go on with a paragraph
        blank = False
    if fence:
        raise Unclear("a code block is not closed")
    return kept


def rst(lines):
    kept, blank, literal = [], True, False
    for line in lines:
        if not line.strip():
            blank = True
            continue
        if ">>>" in line or literal and not line[0].isspace():
            raise Unclear("it holds an interpreter session or a literal block without indentation")
        literal = line.rstrip().endswith("::") and not line.lstrip().startswith("..")
        if line[0].isspace() or line.startswith(("..", ":", "__")) or literal:
            kept.append((line, blank))
        blank = False
    return kept


def adoc(lines):
    if any(ADOC_BLOCK.match(line) for line in lines):
        raise Unclear("it holds delimited blocks")
    return [(line, not above.strip()) for above, line in zip(["", *lines], lines) if ADOC_KEPT.match(line)]


def code_of_document(suffix, text):
    """what is left of a document without its prose, comparable with another version of it"""
    if "\0" in text or re.search("\r(?!\n)", text):
        raise Unclear("a NUL byte or an unusual line ending")
    front = FRONT_MATTER.match(text)
    if not front and text.startswith(("---", "+++", "{", ";;;", "\ufeff")):
        raise Unclear("the end of its front matter is not certain")
    start = front.end() if front else 0
    return text[:start], {"markdown": markdown, "rst": rst, "adoc": adoc}[SUFFIXES[suffix]](text[start:].split("\n"))
