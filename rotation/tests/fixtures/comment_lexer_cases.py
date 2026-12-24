"""review_wording.file_problem on pairs of file versions: usage: comment_lexer_cases.py <bin dir>"""
import sys

sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
from compiled_in import Included  # noqa: E402
from review_wording import changes_problem, file_problem, wording_only  # noqa: E402

RUST = "let a = r#\"\n// \"in\" \"#; let b = '\"'; let c: &'a str = \"x\n// in\n\";\n/* a /* b */\n// in\n*/\n"
# comment lines long enough to be wording, so that a case below is refused for its own reason
ONE, TWO = "why this is here", "why that is there"
# path, before, after: only whole-line comments differ
WORDING = [
    ("a.rs", f"// {ONE}\nfn a() {{}}\n", f"// {TWO}\n// {ONE}\nfn a() {{}}\n"),
    ("a.rs", f"fn a() {{\n    // {ONE}\n    b();\n}}\n", "fn a() {\n    b();\n}\n"),
    ("a.rs", RUST + f"// {ONE}\nf();\n", RUST + f"// {TWO}\nf();\n"),
    ("a.rs", "#![allow(x)]\n/// doc\n// calls foo::bar here\nfn a() {}\n", "#![allow(x)]\n/// doc\n// foo::bar is called\nfn a() {}\n"),
    ("a.rs", f"// {ONE}\n// short\nfn a() {{}}\n", f"// {TWO}\n// short\nfn a() {{}}\n"),
    ("a.py", f"#!/bin/x\n# {ONE}\ndef f():\n    # {ONE}\n    return '#'\n", f"#!/bin/x\ndef f():\n    # {TWO}\n    # {ONE}\n    return '#'\n"),
    ("tests/a.py", f"# {ONE}\nf()\n", f"# {TWO}\nf()\n"),
    ("a.py", "# the second section is sorted\nf()\n", "# the third section is sorted\nf()\n"),
]
# code, or nothing that can be told apart from it
CODE = [
    ("a.rs", "// x\nfn a() { 1 }\n", "// x\nfn a() { 2 }\n"),
    ("a.rs", f"let a = \"\n// {ONE}\n\";\n", f"let a = \"\n// {TWO}\n\";\n"),
    ("a.rs", f"let a = r#\"\"\n// {ONE}\n\"#;\n", f"let a = r#\"\"\n// {TWO}\n\"#;\n"),
    ("a.rs", f"let q = '\"'; let a = \"\n// {ONE}\n\";\n", f"let q = '\"'; let a = \"\n// {TWO}\n\";\n"),
    ("a.rs", f"/* a /* b */\n// {ONE}\n*/\n", f"/* a /* b */\n// {TWO}\n*/\n"),
    ("a.rs", "f();\n// g(a, b, c);\n", "f();\ng(a, b, c);\n"),
    ("a.rs", "f();\n\ng();\n", "f();\ng();\n"),
    ("a.rs", f"// {ONE}\nlet l = line!();\n", f"// {ONE}\n// {TWO}\nlet l = line!();\n"),
    ("a.rs", f"// {ONE}\nlet s = read(file!());\n", f"// {TWO}\nlet s = read(file!());\n"),
    ("a.rs", f"f(); // {ONE}\n", f"f(); // {TWO}\n"),
    ("a.rs", f"/* {ONE} */\nf();\n", f"/* {TWO} */\nf();\n"),
    ("a.rs", f"let a = \"\0\";\n// {ONE}\n", f"let a = \"\0\";\n// {TWO}\n"),
    ("a.rs", "// SAFETY: held by the caller\nunsafe { f() }\n", "unsafe { f() }\n"),
    ("a.rs", "// compile-flags: -O -g -v\nfn a() {}\n", "// compile-flags: -C -g -v\nfn a() {}\n"),
    ("tests/ui/a.rs", f"// {ONE}\nf();\n", "f();\n"),
    ("templates/a.rs", f"// {ONE}\nf();\n", f"// {TWO}\nf();\n"),
    # doc comments: help and schema text, tests that rustdoc collects
    ("a.rs", f"#[derive(JsonSchema)]\n/// {ONE}\nstruct A;\n", f"#[derive(JsonSchema)]\n/// {TWO}\nstruct A;\n"),
    ("a.rs", f"//! {ONE}\n", f"//! {TWO}\n"),
    ("a.rs", "/**\n    assert!(a);\n*/\nfn a() {}\n", "/**\n    assert!(b);\n*/\nfn a() {}\n"),
    ("a.rs", "/// x\n///\n///    assert!(a);\nfn a() {}\n", "/// x\n///\n///    assert!(b);\nfn a() {}\n"),
    # a changed line of fewer than three words, whatever stands next to it
    ("a.rs", "// unknown-tool\nfn a() {}\n", "fn a() {}\n"),
    ("a.rs", "// unknown-tool: off-for-this\nfn a() {}\n", f"// {ONE}\nfn a() {{}}\n"),
    ("a.rs", f"// {ONE}\n// two words\nfn a() {{}}\n", f"// {ONE}\n// more words\nfn a() {{}}\n"),
    ("a.rs", "// two words\nf();\ng();\n", "f();\n// two words\ng();\n"),
    ("a.rs", "// - two words\nf();\n", "// - other words\nf();\n"),
    ("a.rs", f"// {ONE}\nf();\n", f"// {ONE}\n//\nf();\n"),
    ("a.py", "# unknown-tool\nf()\n", "f()\n"),
    ("a.py", "# unknown-tool(a, b)\nf()\n", "# unknown-tool(a, c)\nf()\n"),
    # kinds of file the kernel does not read
    *((path, f"{ONE}\n", f"{TWO}\n") for path in (
        "README.md", "docs/guide.markdown", "docs/guide.rst", "docs/guide.adoc", "rotation/docs/manager.md",
        "rotation/docs/executor.md", "src/global/language.md", "src/packs/base.head.md", "dist/global/principles.md",
        "CLAUDE.md", "skills/x/notes.md", "notes.txt", "LICENSE")),
    ("docs/guide.md", "text <!-- markdownlint-disable-line MD013 -->\n", "text\n"),
    ("docs/guide.md", "1. -     run a\n", "1. -     run b\n"),
    ("Cargo.toml", f"# {ONE}\na = 1\n", f"# {TWO}\na = 1\n"),
    *((path, f"// {ONE}\n", f"// {TWO}\n") for path in ("a.c", "a.h", "a.cpp", "a.m", "a.js", "a.ts", "a.tsx", "a.swift", "a.go")),
    ("a.sh", f"# {ONE}\n", f"# {TWO}\n"),
    ("a.yml", f"# {ONE}\n", f"# {TWO}\n"),
    ("a.json", "{}\n", "{ }\n"),
    ("a.py", "# /// script\n# dependencies = [\n#   \"requests<3\",\n# ]\n# ///\n", "# /// script\n# dependencies = [\n#   \"requests<4\",\n# ]\n# ///\n"),
    ("a.py", "def f():\n    \"\"\"doc\"\"\"\n", "def f():\n    \"\"\"other\"\"\"\n"),
    ("a.py", f"a = '''\n# {ONE}\n'''\n", f"a = '''\n# {TWO}\n'''\n"),
    ("a.py", f"a = f'''{{\n# {ONE}\nb=}}'''\n", f"a = f'''{{\n# {TWO}\nb=}}'''\n"),
    ("a.py", "if a:\n    b()\n    c()\n", "if a:\n    b()\nc()\n"),
    ("a.py", f"def f(:\n  # {ONE}\n", f"def f(:\n  # {TWO}\n"),
    ("a.py", "#!/bin/x -a b c\nf()\n", f"# {ONE}\n#!/bin/x -a b c\nf()\n"),
    ("a.py", f"# coding: utf-7\n# {ONE}\n", f"# coding: utf-7\n# {TWO}\n"),
    ("a.py", f"a = 1  # {ONE}\n", f"a = 1  # {TWO}\n"),
    ("a.py", f"# {ONE} \\\nf()\n", f"# {TWO} \\\nf()\n"),
    ("a.py", "# pylint: disable-next=x\nf()\n", f"# pylint: disable-next=x\n# {ONE}\nf()\n"),
    # a program that reads its own source
    *(("a.py", f"# {ONE}\n{line}\n", f"# {TWO}\n{line}\n") for line in (
        "print(open(__file__).read())", "print(open(sys.argv[0]).read())", "inspect.getcomments(f)", "a = inspect.stack()",
        "from inspect import stack", "linecache.getline(a, 1)")),
]
# a comment that tools read, at the start of a comment line or behind other text; the other version is without it
TOOLS = [("a.py", mark) for mark in (
    "noqa: F401", "pragma: no cover", "type: ignore", "fmt: off", "NOLINT(x)", "swiftlint:disable:this x", "oxlint-disable-line",
    "eslint-disable-line", "global foo", "fall through", "LCOV_EXCL_LINE", "RUN: x", "@generated", "%%", "check-pass",
    "nosemgrep", "nosemgrep: x", "NOSONAR", "nosec", "pyre-ignore", "pyre-fixme", "pyre-strict", "sourcery skip",
    "dprint-ignore", "REUSE-IgnoreStart", "REUSE-IgnoreEnd", "nopep8", "x-release-please-start-version", "x-release-please-version", "nopycln")]
TOOLS += [("a.rs", mark) for mark in (
    "rustfmt::skip", "//@ check-pass", "//~ ERROR x", "RUN: x", "LCOV_EXCL_LINE", "NOLINT", "ANCHOR: x", "NOSONAR", "nosemgrep",
    "ignore-tidy-linelength", "tidy-alphabetical-start", "build-pass", "check-fail", "run-rustfix", "ignore-windows",
    "only-x86_64", "needs-asm-support")]
for path, mark in TOOLS:
    sign = "#" if path == "a.py" else "//"
    for lead in ("", "why ", f"why  {sign} ", f"{ONE}\n{sign} "):
        CODE.append((path, f"{sign} {lead}{mark} and three more words\nf()\n", f"{sign} {ONE}\nf()\n"))


class Sources:
    """a commit with these Rust files"""

    def __init__(self, texts):
        self.texts = texts

    def rust_sources(self, _sha):
        return self.texts


WRAPPER = ["macro_rules! page { ($p:literal) => { include_str!($p) } }\n", 'page!("../help/usage.rs");\n']
EMBED = ['#[derive(RustEmbed)]\n#[folder = "scripts/"]\nstruct A;\n']
CONFIG = ['static C: Dir = include_dir!("$CARGO_MANIFEST_DIR/config");\n', 'f("src");\n']
INCLUDED = [  # the Rust files of the commit, a path, whether its text may be compiled in
    (WRAPPER, "help/usage.rs", True), (WRAPPER, "other/usage.rs", True), (WRAPPER, "help/more.rs", False), (WRAPPER, "src/a.py", True),
    (CONFIG, "config/deep/a.rs", True), (CONFIG, "crates/x/Config/a.rs", True), (CONFIG, "src/a.rs", False),
    (['include_dir!(r#"../a/config/"#);\n'], "config/a.rs", True), (['include_dir!(r#"../a/config/"#);\n'], "a/a.rs", False),
    (EMBED, "scripts/r.py", True), (EMBED, "scripts/r.rs", True), (EMBED, "src/r.rs", False), (EMBED, "src/r.py", True),
    (["include_bytes!(r#\"a.rs\"#);\n"], "src/a.rs", True), (['let q = \'"\'; include_str!("a.rs");\n'], "src/a.rs", True),
    (["include_str!(p); // src/a.rs\n"], "src/a.rs", False), (['f("src/a.rs");\n'], "src/a.rs", False),
    (['// include_dir!(path)\ninclude_str!("b");\n'], "src/a.rs", False), (["let folder = embed(x);\n"], "src/a.rs", False),
    (['include!(concat!("../src/", stringify!($n), ".rs"));\n'], "src/a.rs", False),
    (['f("scripts/r.py");\n'], "scripts/r.py", False), ([], "a.py", False),
    (['include!(\n    // why\n    ::std::concat!("../src/", stringify!($n), ".rs")\n);\ninclude_str!("b");\n'], "src/a.rs", False),
    (['include_str!(concat!(env!("OUT_DIR"), "/gen.rs"));\n'], "src/a.rs", False), (['include_str!(concat!(env!("OUT_DIR"), "/gen.rs"));\n'], "src/gen.rs", True),
    (['include_str!("b"); // concat!("a", ".rs")\n'], "src/a.rs", False), (['include_str!("b"); f(concat!("a", ".txt"), ".rs");\n'], "src/a.rs", False),
    (['f(concat!("../src/", $n, ".rs"));\n'], "src/a.rs", False),
    (WRAPPER[:1] + ['page!(concat!("../src/", stringify!(a), ".rs"));\n'], "src/a.rs", True),
    (['flate!(static X: str from "scripts/x.py");\n'], "scripts/x.py", True), (['flate!(static X: str from "src/x.rs");\n'], "src/x.rs", True),
    (['fn t(#[files("scripts/*.py")] #[mode = str] s: &str) {}\n'], "scripts/x.py", True),
    # the path of a directory, or the name of a file, that cannot be read
    *(([text], "src/a.rs", True) for text in (
        'macro_rules! dir { ($p:literal) => { include_dir!($p) } }\ndir!("src");\n', "include_dir!(PATH);\n",
        'include_dir!(concat!(env!("CARGO_MANIFEST_DIR"), "/config"));\n', 'include_dir!("$OUT_DIR/config");\n',
        'include_dir!("$CARGO_MANIFEST_DIR/$NAME");\n', 'include_dir!("$CARGO_MANIFEST_DIR");\n', 'include_dir!("config/..");\n',
        '#[derive(Embed)]\n#[folder = "."]\nstruct A;\n', '#[derive(RustEmbed)]\n#[folder = $p]\nstruct A;\n',
        '#[derive(rust_embed::Embed, Debug)]\n#[folder = concat!("a", "b")]\nstruct A;\n', "#[derive(RustEmbed)]\nstruct A;\n",
        'use include_dir::include_dir as d;\nd!("src");\n', 'embed_dir!(P);\n', 'include_dir!("a" /* " */ P);\n',
        'include_str!(concat!("../src/", stringify!($n), ".rs"));\n', 'include_str!(concat!("../src/", stringify!($n), "_impl.rs"));\n',
        'include_str!(concat!("../src/", "a.rs"));\n', 'include_str!(std::concat!("../src/", $n, ".rs"));\n',
        'include_str!(::core::concat!["../src/", $n, ".rs"]);\n', 'include_str!(concat!("../src/", f!(g!(a), "(;"), ".rs"));\n',
        'include_str!(concat!("../src/a", ".", "rs"));\n', 'include_str!(concat!("../src/a", /* ( */ r#".rs"#));\n', 'include_dir!("config"); let a = "\n')),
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
for texts, path, want in INCLUDED:
    if bool(Included(Sources(texts), "").problem(path)) != want:
        wrong.append(f"compiled in: {path} by {texts}: not {want}")
for verdict, points, categories, want in REVIEWS:
    if wording_only({"verdict": verdict, "points": points, "categories": categories}) != want:
        wrong.append(f"wording_only {verdict} {points} {categories}: not {want}")
for changes, points, want in CHANGES:
    if (changes_problem(changes, points) is None) != want:
        wrong.append(f"changes_problem {changes} of {points}: {changes_problem(changes, points)}")
print("\n".join(wrong) or f"{len(WORDING) + len(CODE) + len(INCLUDED) + len(REVIEWS) + len(CHANGES)} cases")
sys.exit(bool(wrong))
