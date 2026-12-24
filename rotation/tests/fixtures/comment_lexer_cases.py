"""review_wording.file_problem on pairs of file versions: usage: comment_lexer_cases.py <bin dir>"""
import sys

sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
from review_wording import changes_problem, file_problem, wording_only  # noqa: E402

FENCE = "```"
RUST = "let a = r#\"\n// \"in\" \"#; let b = '\"'; let c: &'a str = \"x\n// in\n\";\n/* a /* b */\n// in\n*/\n"
# path, before, after: only whole-line comments or prose differ
WORDING = [
    ("a.rs", "// one\nfn a() {}\n", "// two\n// more\nfn a() {}\n"),
    ("a.rs", "fn a() {\n    // one\n    b();\n}\n", "fn a() {\n    b();\n}\n"),
    ("a.rs", RUST + "// one\nf();\n", RUST + "// two\nf();\n"),
    ("a.rs", "#![allow(x)]\n/// doc\n// calls foo::bar\nfn a() {}\n", "#![allow(x)]\n/// doc\n// foo::bar is called\nfn a() {}\n"),
    ("Cargo.toml", "# one\na = '#'\nb = \"\"\"\n# in\"\"\"\"\n# x\n", "# two\na = '#'\nb = \"\"\"\n# in\"\"\"\"\n# y\n"),
    ("a.py", "#!/bin/x\n# one\ndef f():\n    # two\n    return '#'\n", "#!/bin/x\ndef f():\n    # 2\n    # 3\n    return '#'\n"),
    ("tests/a.py", "# one\nf()\n", "# two\nf()\n"),
    ("docs/guide.md", "---\ntitle: a\n---\nold\n", "---\ntitle: a\n---\nnew\n\nmore\n"),
    ("docs/guide.md", f"old\n{FENCE}sh\nrun\n\nit\n{FENCE}\n- old\n  {FENCE}\n  x\n  {FENCE}\n", f"new\n{FENCE}sh\nrun\n\nit\n{FENCE}\n- new\n  {FENCE}\n  x\n  {FENCE}\n"),
    ("docs/guide.md", "| a | b |\n|---|---|\n| old | `x` |\n", "| a | b |\n|---|---|\n| new | `x` |\n"),
    ("docs/guide.rst", "Old\n\n.. code-block:: sh\n\n   run\n", "New\n\n.. code-block:: sh\n\n   run\n"),
    ("docs/guide.adoc", "== Old\n\ntext\n", "== New\n\ntext\n"),
]
# code, or nothing that can be told apart from it
CODE = [
    ("a.rs", "// x\nfn a() { 1 }\n", "// x\nfn a() { 2 }\n"),
    ("a.rs", "let a = \"\n// x\n\";\n", "let a = \"\n// y\n\";\n"),
    ("a.rs", "let a = r#\"\"\n// x\n\"#;\n", "let a = r#\"\"\n// y\n\"#;\n"),
    ("a.rs", "let q = '\"'; let a = \"\n// x\n\";\n", "let q = '\"'; let a = \"\n// y\n\";\n"),
    ("a.rs", "/* a /* b */\n// x\n*/\n", "/* a /* b */\n// y\n*/\n"),
    ("a.rs", "f();\n// g();\n", "f();\ng();\n"),
    ("a.rs", "f();\n\ng();\n", "f();\ng();\n"),
    ("a.rs", "// x\nlet l = line!();\n", "// x\n// y\nlet l = line!();\n"),
    ("a.rs", "f(); // one\n", "f(); // two\n"),
    ("a.rs", "/* one */\nf();\n", "/* two */\nf();\n"),
    ("a.rs", "let a = \"\0\";\n// one\n", "let a = \"\0\";\n// two\n"),
    ("a.rs", "// SAFETY: held\nunsafe { f() }\n", "unsafe { f() }\n"),
    ("a.rs", "// compile-flags: -O\nfn a() {}\n", "// compile-flags: -C\nfn a() {}\n"),
    ("tests/ui/a.rs", "// one\nf();\n", "f();\n"),
    ("templates/a.rs", "// one\nf();\n", "// two\nf();\n"),
    # doc comments: help and schema text, tests that rustdoc collects
    ("a.rs", "#[derive(JsonSchema)]\n/// one\nstruct A;\n", "#[derive(JsonSchema)]\n/// two\nstruct A;\n"),
    ("a.rs", "/// one\nfn a() {}\n", "/// two\nfn a() {}\n"),
    ("a.rs", "//! one\n", "//! two\n"),
    ("a.rs", "/**\n    assert!(a);\n*/\nfn a() {}\n", "/**\n    assert!(b);\n*/\nfn a() {}\n"),
    ("a.rs", "/// x\n///\n///    assert!(a);\nfn a() {}\n", "/// x\n///\n///    assert!(b);\nfn a() {}\n"),
    ("a.rs", f"/// {FENCE}x{FENCE}\n/// {FENCE}\n/// assert!(a);\n/// {FENCE}\n/// {FENCE}x{FENCE}\nfn a() {{}}\n",
     f"/// {FENCE}x{FENCE}\n/// {FENCE}\n/// assert!(b);\n/// {FENCE}\n/// {FENCE}x{FENCE}\nfn a() {{}}\n"),
    # languages whose comments the kernel does not read
    ("a.h", "#define A \\\n  b \\\n// x\nint c;\n", "#define A \\\n  b \\\nint c;\n"),
    ("a.c", "/* a *\\\n/ int b; /* */\n", "/* a *\\\n/ int c; /* */\n"),
    ("a.c", "// a ??/\nint b;\n", "// a\nint b;\n"),
    ("a.c", "#include <x//a.h>\n", "#include <x//b.h>\n"),
    ("a.ts", "if (a) /[//]/.exec(b);\n", "if (a) /[//]/.exec(c);\n"),
    ("a.js", "export default /[//]/.exec(b);\n", "export default /[//]/.exec(c);\n"),
    ("a.js", "i++ / 2; // x\n", "i++ / 2; // y\n"),
    ("a.js", "/* global foo */\n", "/* global bar */\n"),
    ("a.ts", "f(); // oxlint-disable-line\n", "f();\n"),
    ("a.tsx", "// one\n", "// two\n"),
    ("a.swift", "// one\n", "// two\n"),
    ("a.cpp", "// one\n", "// two\n"),
    ("a.m", "// one\n", "// two\n"),
    ("a.sh", "# one\n", "# two\n"),
    ("a.json", "{}\n", "{ }\n"),
    ("Cargo.toml", "a = \"1\"\n", "a = \"2\"\n"),
    ("Cargo.toml", "a = 1 # x\n", "a = 1 # y\n"),
    ("a.toml", "a = '''\n# x\n'''\n", "a = '''\n# y\n'''\n"),
    ("a.toml", "a = \"\"\"\\\"\"\"\n# x\n\"\"\"\n", "a = \"\"\"\\\"\"\"\n# y\n\"\"\"\n"),
    ("a.py", "# /// script\n# dependencies = [\n#   \"requests<3\",\n# ]\n# ///\n", "# /// script\n# dependencies = [\n#   \"requests<4\",\n# ]\n# ///\n"),
    ("a.py", "def f():\n    \"\"\"doc\"\"\"\n", "def f():\n    \"\"\"other\"\"\"\n"),
    ("a.py", "a = '''\n# x\n'''\n", "a = '''\n# y\n'''\n"),
    ("a.py", "a = f'''{\n# x\nb=}'''\n", "a = f'''{\n# y\nb=}'''\n"),
    ("a.py", "if a:\n    b()\n    c()\n", "if a:\n    b()\nc()\n"),
    ("a.py", "def f(:\n  # a\n", "def f(:\n  # b\n"),
    ("a.py", "#!/bin/x\nf()\n", "# one\n#!/bin/x\nf()\n"),
    ("a.py", "# coding: utf-7\n# one\n", "# coding: utf-7\n# two\n"),
    ("a.py", "a = 1  # one\n", "a = 1  # two\n"),
    ("a.py", "# one \\\nf()\n", "# two \\\nf()\n"),
    ("a.py", "# pylint: disable-next=x\nf()\n", "# pylint: disable-next=x\n# one\nf()\n"),
    ("docs/guide.md", "---\nmodel: a\n---\nx\n", "---\nmodel: b\n---\nx\n"),
    ("docs/guide.md", "---\nmodel: a\n...\nx\n", "---\nmodel: b\n...\nx\n"),
    ("docs/guide.md", "one\0\n", "two\0\n"),
    ("docs/guide.md", f"{FENCE}\na\n{FENCE}\n", f"{FENCE}\nb\n{FENCE}\n"),
    ("docs/guide.md", f"{FENCE}x{FENCE}\n{FENCE}\na\n{FENCE}\n", f"{FENCE}x{FENCE}\n{FENCE}\nb\n{FENCE}\n"),
    ("docs/guide.md", f"- x\n  {FENCE}\n  a\n\ny\n{FENCE}\nb\n{FENCE}\n", f"- x\n  {FENCE}\n  a\n\ny\n{FENCE}\nc\n{FENCE}\n"),
    ("docs/guide.md", f"> {FENCE}\n> a\n> {FENCE}\n", f"> {FENCE}\n> b\n> {FENCE}\n"),
    ("docs/guide.md", f"<!--\n{FENCE}\n-->\n{FENCE}\na\n{FENCE}\n", f"<!--\n{FENCE}\n-->\n{FENCE}\nb\n{FENCE}\n"),
    ("docs/guide.md", "x\n\n    a\n", "x\n\n    b\n"),
    ("docs/guide.md", "x\n\n\ta\n", "x\n\n\tb\n"),
    ("docs/guide.md", "x\n    a\n", "x\n\n    a\n"),
    ("docs/guide.md", ">>> f(1)\n", ">>> f(2)\n"),
    ("docs/guide.md", "<!-- toc -->\n", "<!-- no-toc -->\n"),
    ("docs/guide.rst", "Run::\n\n   a\n", "Run::\n\n   b\n"),
    ("docs/guide.rst", "Run::\n\n   a\n", "Run:\n\n   a\n"),
    ("docs/guide.adoc", "----\na\n----\n", "----\nb\n----\n"),
    ("docs/guide.adoc", "[source,sh]\na\n", "[source,sh]\nb\n"),
    ("skills/x/notes.md", "one\n", "two\n"),
    ("tests/fixtures/in.md", "one\n", "two\n"),
    ("CLAUDE.md", "one\n", "two\n"),
    ("CLAUDE.local.md", "one\n", "two\n"),
    (".claude/rules/x.md", "one\n", "two\n"),
    ("output-styles/x.md", "one\n", "two\n"),
    (".github/copilot-instructions.md", "one\n", "two\n"),
    ("copilot-instructions.md", "one\n", "two\n"),
]
# a comment that tools read, at the start of a comment line or behind other text; `was` is the comment without it
TOOLS = [("a.py", mark) for mark in (
    "noqa: F401", "pragma: no cover", "type: ignore", "fmt: off", "NOLINT(x)", "swiftlint:disable:this x", "oxlint-disable-line",
    "eslint-disable-line", "global foo", "fall through", "LCOV_EXCL_LINE", "RUN: x", "@generated", "%%", "check-pass")]
TOOLS += [("a.rs", mark) for mark in ("rustfmt::skip", "//@ check-pass", "//~ ERROR x", "RUN: x", "LCOV_EXCL_LINE", "NOLINT", "ANCHOR: x")]
for path, mark in TOOLS:
    sign = "#" if path == "a.py" else "//"
    for lead in ("", "why ", f"why  {sign} ", f"why\n{sign} "):
        CODE.append((path, f"{sign} {lead}{mark}\nf()\n", f"{sign} why\nf()\n"))
REVIEWS = [  # verdict, points, categories, wording only
    ("fail", 2, ["wording", "wording"], True), ("fail", 2, ["wording", "code"], False), ("fail", 2, ["wording"], False),
    ("fail", 1, ["wording", "wording"], False), ("fail", 1, ["Wording"], False), ("fail", 1, ["doc"], False),
    ("fail", 1, None, False), ("fail", 0, [], False), ("fail", None, ["wording"], False), ("fail", True, ["wording"], False),
    ("fail", 1, "wording", False), ("pass", 1, ["wording"], False),
]
CHANGES = [  # changes, findings, recorded
    ([{"finding": 1, "before": "a", "after": "b"}], 1, True), ([{"finding": 1, "before": "a", "after": ""}], 1, True),
    ([{"finding": 1, "before": "a", "after": "b"}], 2, False), ([{"finding": 2, "before": "a", "after": "b"}], 1, False),
    ([{"finding": 1, "before": "a b", "after": "a\n b"}], 1, False), ([{"finding": 1, "before": "a"}], 1, False),
    ([{"finding": "1", "before": "a", "after": "b"}], 1, False), ([], 1, False), ("a", 1, False), (["a"], 1, False),
]
wrong = []
for path, before, after in WORDING:
    if why := file_problem(path, before, after):
        wrong.append(f"wording taken for code: {path} {before!r}: {why}")
for path, before, after in CODE:
    for old, new in ((before, after), (after, before)):
        if not file_problem(path, old, new):
            wrong.append(f"code taken for wording: {path} {old!r} -> {new!r}")
for verdict, points, categories, want in REVIEWS:
    if wording_only({"verdict": verdict, "points": points, "categories": categories}) != want:
        wrong.append(f"wording_only {verdict} {points} {categories}: not {want}")
for changes, points, want in CHANGES:
    if (changes_problem(changes, points) is None) != want:
        wrong.append(f"changes_problem {changes} of {points}: {changes_problem(changes, points)}")
print("\n".join(wrong) or f"{len(WORDING) + len(CODE) + len(REVIEWS) + len(CHANGES)} cases")
sys.exit(bool(wrong))
