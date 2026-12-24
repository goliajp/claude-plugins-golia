"""A review whose findings are all about wording: which one is, and whether the changes made for it are only that.

Such a review does not count towards a redesign. The executor records what it changed (step.reword); the kernel compares
the reviewed commit with the new one, and a change of code sends the step to another code review."""

import json
import os
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from functools import cached_property
from pathlib import PurePosixPath

from comment_lexer import SUFFIXES, Unclear, rust_strings, short_change, split
from review_identity import fields

# a file under these names is the input of a program or a test, comments included
FIXTURES = {"expected", "fixtures", "golden", "prompts", "snapshots", "templates", "testdata"}
# Rust macros that compile the text of another file in; a derive of a template or an embedded directory does too
INCLUDES = re.compile(r"\binclude\w*\s*!|[Ee]mbed|\bTemplate\b")
# an embedded directory without a name: the package itself, or one above it
WHOLE_PACKAGE = re.compile(r'(?:\bfolder\s*=|\binclude_dir\w*\s*!\s*[(\[{])\s*r?#*"(?:\$\{?\w+\}?)?[./]*"')
FILE_MODES = {"100644", "100755"}


def wording_only(review):
    """whether every finding of a failed code review says it is about wording. Anything else, a review without
    categories included, is a review of code"""
    named, points = review.get("categories"), review.get("points")
    return (review.get("verdict") == "fail" and isinstance(named, list) and type(points) is int
            and points == len(named) > 0 and all(name == "wording" for name in named))


def changes_problem(changes, points):
    """why the record does not say, for each finding, what was changed into what; None when it does"""
    shape = 'a list with one {"finding": <n>, "before": "<text>", "after": "<text>"} or more for each finding'
    if not isinstance(changes, list) or not all(isinstance(c, dict) for c in changes):
        return f"step.changes is {shape}"
    for change in changes:
        texts = change.get("before"), change.get("after")
        if type(change.get("finding")) is not int or not all(isinstance(text, str) for text in texts):
            return f"step.changes is {shape}"
        if texts[0].split() == texts[1].split():
            return f"finding {change['finding']}: before and after are the same text"
    recorded, wanted = {change["finding"] for change in changes}, set(range(1, points + 1))
    if missing := sorted(wanted - recorded):
        return f"no change is recorded for finding {', '.join(map(str, missing))} of {points}"
    if extra := sorted(recorded - wanted):
        return f"the review has no finding {', '.join(map(str, extra))}"
    return None


class Commits:
    """what changed between two commits of the project"""

    def __init__(self, project, vcs, kind):
        self.project, self.vcs, self.alt = project, vcs, kind == "alt"

    def run(self, *args):
        return subprocess.run([self.vcs, "-C", self.project, *args], check=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE).stdout

    def changed(self, old, new):
        """[(path, whether it is the same plain file on both sides, old blob, new blob)]"""
        if self.alt:
            return [(f["path"], f["status"] == "modified" and f["old_mode"] == f["new_mode"] in FILE_MODES,
                     f["old_oid"], f["new_oid"]) for f in json.loads(self.run("diff", "--json", old, new))["files"]]
        cells = self.run("diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--no-ext-diff", "--no-relative",
                         "--ignore-submodules=none", old, new).split(b"\0")
        rows = []
        for head, path in zip(cells[::2], cells[1::2]):
            was, now, before, after, status = head.decode().lstrip(":").split(" ")
            rows.append((os.fsdecode(path), status == "M" and was == now and was in FILE_MODES, before, after))
        return rows

    def text(self, blob):
        return self.run("cat-file", "-p", blob).decode("utf-8")

    def message(self, sha):
        return self.run("cat-file", "-p", sha).partition(b"\n\n")[2].strip()

    def rust_sources(self, sha):
        """the text of every Rust file of a commit"""
        blobs = sorted(set(self.rust_blobs(sha + "^{tree}") if self.alt else self.listed_rust_blobs(sha)))
        if not self.alt:
            return self.batch(blobs)
        with ThreadPoolExecutor(8) as pool:
            return list(pool.map(lambda oid: self.run("cat-file", "-p", oid).decode(errors="replace"), blobs))

    def listed_rust_blobs(self, sha):
        for row in self.run("ls-tree", "-r", "-z", "--full-tree", sha).split(b"\0"):
            head, _, name = row.partition(b"\t")
            if name.endswith(b".rs") and head.split()[1] == b"blob":
                yield head.split()[2].decode()

    def batch(self, blobs):
        out = subprocess.run([self.vcs, "-C", self.project, "cat-file", "--batch"], input="\n".join(blobs).encode(),
                             check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
        texts, at = [], 0
        for _ in blobs:
            start = out.index(b"\n", at) + 1
            at = start + int(out[at:start].split()[2])
            texts.append(out[start:at].decode(errors="replace"))
            at += 1
        return texts

    def rust_blobs(self, tree):
        """the blobs of the Rust files at or under a tree; alt has no command that lists a commit"""
        for row in self.run("cat-file", "-p", tree).decode(errors="replace").splitlines():
            (_, kind, oid), name = row.split("\t")[0].split(" "), row.split("\t")[1].strip('"')
            if kind == "tree":
                yield from self.rust_blobs(oid)
            elif kind == "blob" and name.endswith(".rs"):
                yield oid


class Included:
    """the files that the Rust files of a commit may compile in as text"""

    def __init__(self, commits, sha):
        self.commits, self.sha, self.strings = commits, sha, {}

    @cached_property
    def sources(self):
        """every Rust file when one of them can compile in other files, else none"""
        texts = self.commits.rust_sources(self.sha)
        return texts if any(map(INCLUDES.search, texts)) else []

    def problem(self, path):
        """a macro may get the name from another file, or name a directory only"""
        if not self.sources:
            return None
        name = PurePosixPath(path)
        if name.suffix.lower() != ".rs" or any(map(WHOLE_PACKAGE.search, self.sources)):
            return "a Rust file of this commit compiles in the text of other files"
        wanted = re.compile(r"(?<!\w)(?:" + "|".join(map(re.escape, {name.name, *name.parts[:-1]})) + r")(?!\w)", re.I)
        for at, text in enumerate(self.sources):
            if wanted.search(text):
                if at not in self.strings:
                    self.strings[at] = rust_strings(text)
                if wanted.search(self.strings[at]):
                    return "a Rust file may compile its text in: a string names the file or a directory above it"
        return None


def file_problem(path, before, after):
    """why the change of one file is not only one of wording, None when it is"""
    name = PurePosixPath(path)
    suffix, above = name.suffix.lower(), {part.lower() for part in name.parts[:-1]}
    if suffix not in SUFFIXES:
        return "only the comments of Rust and Python files count as wording"
    if FIXTURES & above or {"tests", "ui"} <= above:
        return "programs or tests read this file as it is"
    try:
        (was, old), (now, new) = split(suffix, before), split(suffix, after)
    except Unclear as why:
        return f"wording and code cannot be told apart: {why}"
    if was != now:
        return ("more than whole-line comments changed (documentation comments, block comments, comments behind code and "
                "comments that tools read count as code)")
    if line := short_change(old, new):
        return f"a changed comment line has fewer than three words and may be meant for a tool: {line}"
    return None


def commits_problem(commits, old, new):
    """why the changes from the reviewed commit to the new one are not only wording; None when they are. The commits
    need not follow each other: an amended commit is compared by its files"""
    path, included = None, Included(commits, new)
    try:
        changed = commits.changed(old, new)
        if not changed and commits.message(old) == commits.message(new):
            return "neither a file nor the commit message changed"
        for path, plain, was, now in changed:
            why = "it was added, removed, or changed its type or mode" if not plain else \
                file_problem(path, commits.text(was), commits.text(now)) \
                or included.problem(path)
            if why:
                return f"{path}: {why}"
    except UnicodeDecodeError:
        return f"{path}: not a text file"
    except subprocess.CalledProcessError as error:
        return f"the commits cannot be compared: {error.stderr.decode(errors='replace').strip()}"
    return None


def after_clearance(commits, state, ledger, shas):
    """why commits do not come after the design clearance the state rests on, None when they do or there is none"""
    if state.released < 0:
        return None
    head = ledger.events[state.released].get("head")
    for sha in shas:
        follows = head and subprocess.run([commits.vcs, "-C", commits.project, "merge-base", "--is-ancestor", head, sha],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        if not follows or sha.startswith(head) or sha in state.earlier_shas:
            return f"{sha[:9]} is no new commit after the recorded design clearance"
    return None


def check(commits, state, ledger, sha):
    """{review, problem}: whether `sha` answers the open wording review of the step; read before the log is locked"""
    review = state.wording
    if "files" in review:
        problem = ("the review names files that are in no commit, and their earlier text is not kept to compare with: "
                   "have them reviewed again")
    elif sha == review["sha"]:
        problem = "this is the reviewed commit; name the one that holds the changes"
    else:
        problem = after_clearance(commits, state, ledger, (review["sha"], sha)) \
            or commits_problem(commits, review["sha"], sha)
        if problem:
            problem = f"this does not count as a change of wording: {problem}. Have {sha[:9]} reviewed again"
    return {"review": review["id"], "problem": problem}


def reword_problem(step, state, checked):
    """why step.reword is refused under the lock, None when it is recorded"""
    if state.status != "clear":
        return f"the step is held for {state.status}"
    if state.wording is None:
        return "its last code review is not one whose findings are all wording: nothing to record"
    if fields(checked).get("review") != state.wording["id"]:
        return "a code review was recorded meanwhile; run step reword again"
    if checked["problem"]:
        return checked["problem"]
    if failed := state.code_fail(state.wording["sha"]) or state.code_fail(step["sha"]):
        return (f"review {failed['id']} has a finding of code on commit {failed['sha'][:9]} that no later pass answers: "
                "resolve it and have the new commit reviewed")
    return changes_problem(step.get("changes"), state.wording["points"])
