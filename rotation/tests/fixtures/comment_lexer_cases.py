"""comment_lexer and review_wording.file_problem on pairs of file versions: usage: comment_lexer_cases.py <bin dir>"""
import sys

sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
from review_wording import changes_problem, file_problem, wording_only  # noqa: E402

FENCE = "```"
# path, before, after: only comments or prose differ
WORDING = [
    ("a.rs", "// one\nfn a() {} // x\n", "// two\n// more\nfn a() {} // y\n"),
    ("a.rs", "/* a /* b */ c */ fn a() {}\n", "/* z */ fn a() {}\n"),
    ("a.rs", "/// Str cell\n/// # Safety\nfn a<'a>(x: &'a str) -> char { '\"' } // x\n",
     "/// Str or a view\n/// # Safety\nfn a<'a>(x: &'a str) -> char { '\"' } // y\n"),
    ("a.rs", "// SAFETY: held\nlet a = r#\"// \"no\" \"#; // a\n", "// SAFETY: kept\nlet a = r#\"// \"no\" \"#; // b\n"),
    ("a.rs", "// calls foo::bar\nlet c = '\\''; // a\n", "// foo::bar is called\nlet c = '\\''; // b\n"),
    ("a.rs", "/// an empty slot\nfn a() {}\n", "/// not its\n/// own: the slot is empty\nfn a() {}\n"),
    ("a.ts", "const a = `x ${f(\"}//\")} //`; // a\nconst r = /[/\"]\\//g; // c\n", "const a = `x ${f(\"}//\")} //`; // b\nconst r = /[/\"]\\//g; // d\n"),
    ("a.ts", "const a = (b + c) / 2; /* a */\n", "const a = (b + c) / 2; /* b */\n"),
    ("a.swift", "let a = \"x \\(f(\"//\")) y\" // a\nlet k = \\A.b\n", "let a = \"x \\(f(\"//\")) y\" // b\nlet k = \\A.b\n"),
    ("a.swift", "let a = #\"\\(\"// \"#; /* a /* n */ */\n", "let a = #\"\\(\"// \"#; /* b */\n"),
    ("a.c", "int a = 1'000; // a \\\n still a comment\nint b;\n", "int a = 1'000; // b\nint b;\n"),
    ("a.cpp", "auto s = R\"x(// )\" )x\"; // a\n", "auto s = R\"x(// )\" )x\"; // b\n"),
    ("Cargo.toml", "# one\na = '#' # x\nb = \"\"\"\n# in\n\"\"\"\n", "# two\na = '#' # y\nb = \"\"\"\n# in\n\"\"\"\n"),
    ("a.py", "# one\ndef f():\n    # two\n    return '#'  # x\n", "def f():\n    # 2\n    # 3\n    return '#'  # y\n"),
    ("docs/guide.md", "---\ntitle: a\n---\nold\n", "---\ntitle: a\n---\nnew\n"),
]
# code, or nothing that can be told apart from it
CODE = [
    ("a.rs", "fn a() { 1 } // x\n", "fn a() { 2 } // x\n"),
    ("a.rs", "let a = \"// x\";\n", "let a = \"// y\";\n"),
    ("a.rs", "let a = r#\"\"// x\"#;\n", "let a = r#\"\"// y\"#;\n"),
    ("a.rs", "let a = \"x\n\ny\";\n", "let a = \"x\ny\";\n"),
    ("a.rs", "f();\n// g();\n", "f();\ng();\n"),
    ("a.rs", f"/// {FENCE}\n/// assert(a);\n/// {FENCE}\nfn a() {{}}\n", f"/// {FENCE}\n/// assert(b);\n/// {FENCE}\nfn a() {{}}\n"),
    ("a.rs", "use clap::Parser;\n/// help\nstruct A;\n", "use clap::Parser;\n/// other help\nstruct A;\n"),
    ("a.rs", "// compile-flags: -O\nfn a() {}\n", "// compile-flags: -C\nfn a() {}\n"),
    ("a.ts", "f(); // x\n", "f(); // eslint-disable-line\n"),
    ("a.ts", "// @ts-expect-error\nf(1);\n", "f(1);\n"),
    ("a.ts", "const a = `${b /* x */} // x`;\n", "const a = `${b /* x */} // y`;\n"),
    ("a.ts", "const a = x ? /\\/\\/ a/ : 1;\n", "const a = x ? /\\/\\/ b/ : 1;\n"),
    ("a.js", "const a = <p>// one</p>;\n", "const a = <p>// two</p>;\n"),
    ("a.tsx", "// one\n", "// two\n"),
    ("a.swift", "let a = \"\\(f(\"//\", 1))\"\n", "let a = \"\\(f(\"//\", 2))\"\n"),
    ("a.c", "// a \\\nint b;\n", "// a\nint b;\n"),
    ("Cargo.toml", "a = \"1\" # x\n", "a = \"2\" # x\n"),
    ("a.py", "def f():\n    \"\"\"doc\"\"\"\n", "def f():\n    \"\"\"other\"\"\"\n"),
    ("a.py", "if a:\n    b()\n    c()\n", "if a:\n    b()\nc()\n"),
    ("a.py", "import a  # type: ignore\n", "import a\n"),
    ("a.py", "import a  # noqa\n", "import a  # x\n"),
    ("a.py", "def f(:\n  # a\n", "def f(:\n  # b\n"),
    ("a.sh", "# one\n", "# two\n"),
    ("a.json", "{}\n", "{ }\n"),
    ("docs/guide.md", "---\nmodel: a\n---\nx\n", "---\nmodel: b\n---\nx\n"),
    ("skills/x/notes.md", "one\n", "two\n"),
    ("CLAUDE.md", "one\n", "two\n"),
    ("tests/fixtures/in.md", "one\n", "two\n"),
]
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
