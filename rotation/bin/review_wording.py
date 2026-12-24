"""A review whose findings are all about wording: which one is, and whether the changes made for it are only that.

Such a review does not count towards a redesign. The executor records what it changed (step.reword); the kernel compares
the reviewed commit with the new one, and a change of code sends the step to another code review."""

import json
import os
import re
import subprocess
from pathlib import PurePosixPath

from comment_lexer import SUFFIXES, Unclear, code_of
from review_identity import fields

DOCUMENTS = {".md", ".markdown", ".rst", ".adoc"}
# a document under these names is the input of a program or a test, not text for a reader
READ_BY_PROGRAMS = {"agents", "commands", "expected", "fixtures", "golden", "prompts", "roles", "skills", "snapshots",
                    "templates", "test", "testdata", "tests"}
INSTRUCTIONS = {"agents.md", "claude.md", "gemini.md", "skill.md"}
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


def front_matter(text):
    found = re.match(r"---\r?\n.*?\n---\r?(?:\n|$)", text, re.S)
    return found[0] if found else ""


def file_problem(path, before, after):
    """why the change of one file is not only one of wording, None when it is"""
    name = PurePosixPath(path)
    suffix = name.suffix.lower()
    if suffix in DOCUMENTS:
        if name.name.lower() in INSTRUCTIONS or READ_BY_PROGRAMS & {part.lower() for part in name.parts[:-1]}:
            return "programs or tests read this document"
        return "its front matter changed" if front_matter(before) != front_matter(after) else None
    if suffix not in SUFFIXES:
        return "the kernel cannot tell comments from code in this kind of file"
    try:
        if code_of(suffix, before) != code_of(suffix, after):
            return "more than comments changed (a comment that tools read counts as code)"
    except Unclear as why:
        return f"comments and code cannot be told apart: {why}"
    return None


def commits_problem(commits, old, new):
    """why the changes from the reviewed commit to the new one are not only wording; None when they are. The commits
    need not follow each other: an amended commit is compared by its files"""
    try:
        for path, plain, was, now in commits.changed(old, new):
            why = "it was added, removed, or changed its type or mode" if not plain else \
                file_problem(path, commits.text(was), commits.text(now))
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
            problem = f"not only wording changed since the review: {problem}. Have {sha[:9]} reviewed again"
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
    return changes_problem(step.get("changes"), state.wording["points"])
