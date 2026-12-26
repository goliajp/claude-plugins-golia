"""The content of reviewed files that are in no commit: the commit id says nothing about them."""

import errno
import hashlib
import os
import re
import stat
import subprocess
import unicodedata
from collections import Counter
from pathlib import Path

from review_accounting import Reviews
from review_identity import fields
from review_wording import wording_only

# the list is one argument of a process: Linux takes at most 128 KiB for one
LIST_BYTES = 100_000
UNUSED = "review.filesChanged does not apply, leave it out"


class Unreadable(Exception):
    """a reviewed path whose content cannot be recorded in full"""


def digest(path):
    """sha256 of a file, or of the target text of a link that leads nowhere"""
    total = hashlib.sha256()
    if path.is_symlink() and not os.path.exists(path):
        total.update(b"link\0" + os.fsencode(os.readlink(path)))
        return total.hexdigest()
    if not stat.S_ISREG(path.stat().st_mode):
        raise OSError(errno.EINVAL, "not a regular file")  # opening a pipe would wait for a writer
    with path.open("rb") as source:
        while block := source.read(1 << 20):
            total.update(block)
    return total.hexdigest()


def files_under(top):
    """every file at or under a path, links followed; raises Unreadable rather than leave one out"""
    found, todo, room = [], [(top, ())], LIST_BYTES
    while todo:
        path, above = todo.pop()
        room -= len(os.fsencode(path)) + 72
        if room < 0:
            raise Unreadable(f"{top} holds too many files to record; name the reviewed files")
        try:
            mode = path.stat().st_mode
            if stat.S_ISDIR(mode):
                real = os.path.realpath(path)
                if real in above:
                    raise Unreadable(f"{path} links back to a directory that holds it")
                todo += [(path / name, (*above, real)) for name in os.listdir(path)]
            elif stat.S_ISREG(mode):
                found.append(path)
            else:
                raise Unreadable(f"{path} is neither a file nor a directory")
        except OSError as error:
            if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP):
                raise Unreadable(f"cannot read {path}: {error.strerror}") from error
            if path.is_symlink():
                found.append(path)
    return found


def as_on_disk(path):
    """the path with the names its directories hold: a case-insensitive disk opens a file under other spellings"""
    def plain(name):
        return unicodedata.normalize("NFC", name).casefold()
    exact = Path(path.anchor)
    for name in path.parts[1:]:
        try:
            names = os.listdir(exact)
        except OSError:
            names = [name]
        if name not in names and os.path.exists(exact / name):
            name = next((other for other in names if plain(other) == plain(name)), name)
        exact /= name
    return exact


class ReviewedFiles:
    """reads the reviewed files of one project at one reviewed commit. A review keeps `files`, {path: sha256} for
    every file, and `fileRoots`, the paths it answers for: a file that appears under one later is not covered"""

    def __init__(self, project, vcs, sha):
        self.root = Path(os.path.realpath(project))
        self.vcs = vcs
        self.sha = sha

    def key(self, full):
        return str(full.relative_to(self.root) if full.is_relative_to(self.root) else full)

    def place(self, name):
        """where a path a review was given leads, with the names on disk"""
        full = Path(os.path.normpath(self.root / name))
        return as_on_disk(Path(os.path.realpath(full.parent)) / full.name)

    def holds_project(self, full):
        return self.root.is_relative_to(full) or self.root.is_relative_to(os.path.realpath(full))

    def named(self, review):
        """the paths a recorded review answers for, also when an older kernel kept their names only"""
        if recorded(review):
            return set(review["fileRoots"])
        given = review.get("files")
        places = [self.place(name) for name in (given if isinstance(given, list) else [given])
                  if name and isinstance(name, str)]
        # no pass can name the whole project, so none is asked to
        return {self.key(full) for full in places if not self.holds_project(full)}

    def in_commit(self, full):
        inside = full.is_relative_to(self.root)
        base, name = (self.root, full.relative_to(self.root)) if inside else (full.parent, full.name)
        found = subprocess.run([self.vcs, "-C", str(base), "rev-parse", "--verify", f"{self.sha}:./{name}"],
                               text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return found.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", found.stdout.strip()) is not None

    def committed(self, path):
        full = self.root / path
        real = Path(os.path.realpath(full))
        return self.in_commit(full) or (real != full and self.in_commit(real))

    def read(self, given):
        """(files, fileRoots) for the paths a review.result names; raises Unreadable"""
        if not isinstance(given, list) or not given or not all(isinstance(p, str) and p for p in given):
            raise Unreadable("it is a list of paths: review.files=list:<path>,<path>")
        files, roots = {}, set()
        for name in given:
            full = self.place(name)
            if self.holds_project(full):
                raise Unreadable(f"{name} holds the whole project; name the reviewed files")
            if not os.path.exists(full):
                raise Unreadable(f"no file or directory {name}")
            if self.committed(full):
                raise Unreadable(f"{name} is in the reviewed commit; name only files that are in no commit")
            roots.add(self.key(full))
            for path in files_under(full):
                if os.path.realpath(path) != str(path) and self.committed(path):
                    raise Unreadable(f"{self.key(path)} leads to a file of the reviewed commit; "
                                     "name only files that are in no commit")
                try:
                    str(path).encode()
                    files[self.key(path)] = digest(path)
                except UnicodeEncodeError as error:
                    raise Unreadable(f"{ascii(str(path))} has a name that is not UTF-8") from error
                except OSError as error:
                    raise Unreadable(f"cannot read {path}: {error.strerror}") from error
        if not files:
            raise Unreadable("the named directories hold no file")
        if sum(len(os.fsencode(path)) + 72 for path in [*files, *roots]) > LIST_BYTES:
            raise Unreadable("too many files to record; name the reviewed files")
        return files, sorted(roots)

    def left_out(self, roots, files):
        """a file under these paths that is neither in `files` nor in the commit, or None; raises Unreadable"""
        paths = (self.key(path) for top in roots for path in files_under(as_on_disk(self.root / top)))
        return next((path for path in paths if path not in files and not self.committed(path)), None)

    def gone(self, files, old):
        """whether content of the review `old` is at none of the paths in `files`"""
        kept = Counter(files.values())
        for path, content in old["files"].items():
            if path not in files and self.committed(path):
                # a commit is no change of the files outside it, but one of them may have traded names with it
                try:
                    kept.update({content, digest(self.root / path)})
                except OSError:
                    kept.update({content})
        return bool(Counter(old["files"].values()) - kept)

    def changed(self, files, earlier):
        """whether `files` shows a change since every one of the reviews `earlier`, oldest first. Content that only
        sits at another path is none, and neither is a file at a path no review answered for"""
        here = Counter(content for path, content in files.items() if any(covers(old, path) for old in earlier))
        last = {}
        for at, old in enumerate(earlier, 1):
            last = {path: content for path, content in last.items() if not covers(old, path)} | old["files"]
            # a file first named by a later review may have been there already, so its content is not new since `old`
            later = {(path, content) for after in earlier[at:] for path, content in after["files"].items()
                     if not any(covers(seen, path) for seen in earlier[:at])}
            known = Counter(last.values()) + Counter(content for _, content in later)
            if not here - known and not self.gone(files, old):
                return False
        return True

    def pass_problem(self, review):
        """why the files on disk are not the ones this recorded pass covers; None when they are"""
        stale = "the reviewed files changed after their code review pass"
        for path, content in review["files"].items():
            try:
                if digest(self.root / path) != content:
                    return f"{stale}: {path}"
            except OSError as error:
                return f"{stale}: {path}: {error.strerror}"
        try:
            extra = self.left_out(review["fileRoots"], review["files"])
        except Unreadable as problem:
            return f"{stale}: {problem}"
        return f"{stale}: {extra} is not in the pass" if extra else None


def recorded(review):
    # an older kernel stores the list as it was given, with no content
    return isinstance(review.get("files"), dict) and isinstance(review.get("fileRoots"), list)


def covers(review, path):
    """whether a review answers for a path: it recorded the file, or named it or a directory above it"""
    files, roots = review["files"], review["fileRoots"]
    return path in files or path in roots or any(str(up) in roots and str(up) not in files
                                                 for up in Path(path).parents)


def split_source(log, rid, ident):
    """(whether a split reserved the id `ident` for round `rid`, the (round, step) that was split). A child not added
    yet passes from round to round, and its parent's id may name another step by then, so the round of the split counts.
    The second is None when the log does not hold that split"""
    carried = False
    while True:
        for event in log:
            body = fields(event.get("step"))
            if (event.get("rotationId") == rid and event.get("kind") == "step.ruling" and body.get("action") == "split"
                    and ident in body.get("into", ())):
                return True, (rid, body.get("id"))
        before = next((e for e in reversed(log) if e.get("kind") == "rotation.end" and e.get("next") == rid), {})
        if ident not in fields(before.get("splitCarry")) or before.get("rotationId") in (None, rid):
            return carried, None
        carried, rid = True, before["rotationId"]


def reviews_of(ledger, step):
    """[(position in the log, review.result body)] of the step, oldest first; a carried step's reviews are in the
    round it came from, a split child's are its parent's, and a step added in place of another has that one's too.
    None when the log does not show which step a child or a replacement came from"""
    log = [(i, e) for i, e in enumerate(ledger.log) if isinstance(e, dict)]
    found, seen, todo = {}, set(), [(ledger.rid, step)]
    while todo:
        subject = todo.pop()
        if subject in seen:
            continue
        seen.add(subject)
        rid, ident = subject
        planned = set()
        for i, event in log:
            if event.get("rotationId") != rid:
                continue
            body = fields(event.get("step"))
            if event.get("kind") == "review.result" and fields(event.get("review")).get("step") == ident:
                found[i] = event["review"]
            elif event.get("kind") == "step.carry" and body.get("id") == ident:
                todo.append((body.get("originRound"), ident))
            elif event.get("kind") == "step.add" and body.get("id") == ident and body.get("from"):
                child, source = split_source([e for _, e in log], rid, ident)
                if not child and body["from"] in planned:
                    source = rid, body["from"]
                if source is None or source[1] != body["from"]:
                    return None
                todo.append(source)
            if event.get("kind") in ("step.add", "step.carry"):
                planned.add(body.get("id"))
    return sorted(found.items())


def counted(ledger, step):
    """the step's code reviews, oldest first, without the passes that do not count: one no hook confirmed, or of an
    older rev"""
    rounds, found = {ledger.rid: ledger}, []
    for at, review in reviews_of(ledger, step) or ():
        event = ledger.log[at]
        rid = event.get("rotationId")
        if rid not in rounds:
            rounds[rid] = Reviews(ledger.log, rid)
        if review.get("verdict") != "pass" or any(event is one for one in rounds[rid].effective):
            found.append(review)
    return found


def refused_files(reader, ledger, step):
    """the reviews that refused files none passed later"""
    kept = [review for review in counted(ledger, step) if recorded(review)]
    return [old for at, old in enumerate(kept) if old.get("verdict") == "fail" and not wording_only(old)
            and all(new.get("verdict") != "pass" or reader.changed(new["files"], [old]) for new in kept[at + 1:])]


def still_refused(reader, ledger, verdict):
    """whether the files are what a review refused and none passed later"""
    refused = refused_files(reader, ledger, verdict["step"])
    return bool(refused) and not reader.changed(verdict["files"], refused)


def unnamed_problem(reader, ledger, verdict, remade):
    """why a pass without review.files does not count on a commit made anew: a file a review refused is as it was"""
    for old in refused_files(reader, ledger, verdict["step"]):
        for path, content in old["files"].items():
            try:
                same = digest(reader.root / path) == content and not reader.committed(path)
            except OSError:
                continue
            if same:
                return (f"the commit makes the change of {remade[:9]}, from before the clearance, and {path} is as a review "
                        "refused it: name the reviewed files in review.files")
    return None


def content_problem(reader, ledger, release, verdict, old_commit, on_branch=False, remade=None):
    """why the review.files of a pass after the clearance event `release` do not count; None when they do, and the
    pass then answers for every path the step's reviews named. `on_branch`: the commit was judged by the step's branch,
    where files refused after the clearance are old as well. `remade`: the commit from before the clearance whose change
    the reviewed one makes again"""
    reviews = reviews_of(ledger, verdict["step"])
    if reviews is None:
        return "the event log does not show which step this one came from, so its earlier reviews are unknown"
    roots = set(verdict["fileRoots"]).union(*(reader.named(review) for _, review in reviews))
    try:
        missing = reader.left_out(sorted(roots), verdict["files"])
    except Unreadable as problem:
        return (f"review.files: {problem} (an earlier review of the step named it, so every file there is checked: "
                "take out logs and other output)")
    if missing:
        return f"review.files leaves out {missing}, which is among the paths a review of this step named"
    stated = "filesChanged" in verdict
    cleared = next(i for i, event in enumerate(ledger.log) if event is release)
    earlier = [(i, review) for i, review in reviews if i < cleared
               or on_branch and review.get("verdict") == "fail" and not wording_only(review)]
    # `old_commit` knows this round only; a carried step or a split child was reviewed in an earlier one
    if old_commit or any(i < cleared and review.get("sha") == verdict["sha"] for i, review in earlier):
        after = bool(earlier) and earlier[-1][0] > cleared
        if earlier and recorded(earlier[-1][1]):
            if stated:
                return (f"{UNUSED}: the last review {'after' if after else 'before'} design clearance recorded the "
                        "content, and the kernel compares it")
        elif after:
            return ("the last review after design clearance recorded no review.files, so nothing shows that the files "
                    "changed, and review.filesChanged does not stand in for it. Add review.again=<the commit it "
                    "refused>; for a commit from before the clearance both are needed: amend it once (commit --amend "
                    "--no-edit), then review.again")
        elif not stated and not earlier:
            return ("no code review of this step is recorded before design clearance, so the kernel has no content to "
                    "compare the files with. If they were made or changed for the cleared design, record this pass "
                    "again with review.filesChanged=<what was made or changed in them>")
        elif not stated:
            return ("the last review before design clearance recorded no content of the reviewed files, so the kernel "
                    "cannot tell whether they changed. If they did, record this pass again with "
                    "review.filesChanged=<what changed in them since that review>")
        for kept, until in (("recorded before", cleared), ("that failed after", len(ledger.log))):
            # with those before it: a file renamed in between is no change
            if not reader.changed(verdict["files"], [old for i, old in earlier if i < until and recorded(old)]):
                return f"the reviewed files have the same content as in a review {kept} design clearance"
    elif stated:
        return f"{UNUSED}: the reviewed commit is a new one"
    elif remade and still_refused(reader, ledger, verdict):
        return (f"the commit makes the change of {remade[:9]}, from before the clearance, and the reviewed files have the "
                "same content as in a review that refused them. When the review passes them all the same, because the fix "
                f"went into an earlier commit of the branch, it names that commit: add review.again={remade}")
    verdict["fileRoots"] = sorted(roots)
    return None
