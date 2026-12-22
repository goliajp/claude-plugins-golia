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

from review_identity import fields

# the list is one argument of a process: Linux takes at most 128 KiB for one
LIST_BYTES = 100_000


class Unreadable(Exception):
    """a reviewed path whose content cannot be recorded in full"""


def digest(path):
    """sha256 of a file, or of the target text of a link that leads nowhere"""
    total = hashlib.sha256()
    if path.is_symlink() and not os.path.exists(path):
        total.update(b"link\0" + os.fsencode(os.readlink(path)))
        return total.hexdigest()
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
            full = Path(os.path.normpath(self.root / name))
            full = as_on_disk(Path(os.path.realpath(full.parent)) / full.name)
            if self.root.is_relative_to(full) or self.root.is_relative_to(os.path.realpath(full)):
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
        paths = (self.key(path) for top in roots for path in files_under(self.root / top))
        return next((path for path in paths if path not in files and not self.committed(path)), None)

    def changed(self, files, old):
        """whether `files` shows a change since the review `old`; a file at another path keeps its content"""
        before = old["files"]
        absent = {path: content for path, content in before.items() if path not in files}
        added = {path: content for path, content in files.items() if path not in before}
        if any(files.get(path, content) != content for path, content in before.items()):
            return Counter(before.values()) != Counter(files.values())
        gone = Counter(absent.values()) - Counter(added.values())
        if any(content in gone and not self.committed(path) for path, content in absent.items()):
            return True
        # only under a directory the old review answered for is a further file known to be new
        fresh = Counter(added.values()) - Counter(absent.values())
        return any(content in fresh and any(Path(top) in Path(path).parents for top in old["fileRoots"])
                   for path, content in added.items())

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


def reviews_of(ledger, step):
    """[(position in the log, review.result body)] of the step, oldest first; a carried step's reviews are in the
    round it came from, a split child's are its parent's. None when the log lacks the split a child came from"""
    log = [(i, e) for i, e in enumerate(ledger.log) if isinstance(e, dict)]
    found, seen, todo = {}, set(), [(ledger.rid, step)]
    while todo:
        subject = todo.pop()
        if subject in seen:
            continue
        seen.add(subject)
        rid, ident = subject
        parent = None
        for i, event in log:
            body = fields(event.get("step"))
            if event.get("kind") == "step.ruling" and body.get("action") == "split" and ident in body.get("into", ()):
                parent = event.get("rotationId"), body.get("id")
            if event.get("rotationId") != rid:
                continue
            if event.get("kind") == "review.result" and fields(event.get("review")).get("step") == ident:
                found[i] = event["review"]
            elif event.get("kind") == "step.carry" and body.get("id") == ident:
                todo.append((body.get("originRound"), ident))
            elif event.get("kind") == "step.add" and body.get("id") == ident and body.get("from"):
                if parent is None:
                    return None
                todo.append(parent)
    return sorted(found.items())


def content_problem(reader, ledger, release, verdict, old_commit):
    """why the review.files of a pass after the clearance event `release` do not count; None when they do, and the
    pass then answers for every path the step's reviews named"""
    reviews = reviews_of(ledger, verdict["step"])
    if reviews is None:
        return "the split this step came from is not in the event log, so its earlier reviews are unknown"
    roots = set(verdict["fileRoots"]).union(*(review["fileRoots"] for _, review in reviews if recorded(review)))
    try:
        missing = reader.left_out(sorted(roots), verdict["files"])
    except Unreadable as problem:
        return f"review.files: {problem} (an earlier review of the step named it)"
    if missing:
        return f"review.files leaves out {missing}, which is among the paths a review of this step named"
    if old_commit:
        cleared = next(i for i, event in enumerate(ledger.log) if event is release)
        earlier = [review for i, review in reviews if i < cleared]
        if not earlier or not recorded(earlier[-1]):
            return ("the last review before design clearance recorded no review.files, so nothing shows that the "
                    "reviewed files changed")
        if not all(reader.changed(verdict["files"], old) for old in earlier if recorded(old)):
            return "the reviewed files have the same content as in a review recorded before design clearance"
    verdict["fileRoots"] = sorted(roots)
    return None
