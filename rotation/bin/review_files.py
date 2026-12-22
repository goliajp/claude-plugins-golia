"""The content of reviewed files that are in no commit: the commit id says nothing about them."""

import hashlib
import os
import re
import subprocess
from pathlib import Path

from review_identity import fields


def digest(path):
    """sha256 of a file, or of the names and digests of every file under a directory; None when there is neither"""
    if path.is_file():
        return hashlib.sha256(path.read_bytes()).hexdigest()
    if not path.is_dir():
        return None
    total = hashlib.sha256()
    for item in sorted(p for p in path.rglob("*") if p.is_symlink() or p.is_file()):
        content = digest(item) if item.is_file() else os.readlink(item)
        total.update(f"{item.relative_to(path)}\0{content}\n".encode("utf-8", "surrogateescape"))
    return total.hexdigest()


def in_commit(vcs, path, sha):
    found = subprocess.run([vcs, "-C", str(path.parent), "rev-parse", "--verify", f"{sha}:./{path.name}"],
                           text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return found.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", found.stdout.strip()) is not None


def read_files(root, paths, vcs, sha):
    """({path: sha256}, problem) for the paths a review.result names, relative to the project where they are in it"""
    if not isinstance(paths, list) or not paths or not all(isinstance(p, str) and p for p in paths):
        return None, "review.files is a list of paths: review.files=list:<path>,<path>"
    root = Path(os.path.realpath(root))
    found = {}
    for given in paths:
        full = Path(os.path.normpath(root / given))
        full = Path(os.path.realpath(full.parent)) / full.name
        if root.is_relative_to(full):
            return None, f"review.files: {given} holds the whole project; name the reviewed files"
        content = digest(full)
        if content is None:
            return None, f"review.files: no file or directory {given}"
        if in_commit(vcs, full, sha):
            return None, f"review.files: {given} is in the reviewed commit; name only files that are in no commit"
        found[str(full.relative_to(root) if full.is_relative_to(root) else full)] = content
    return found, None


def unchanged_since(root, files):
    return all(digest(Path(root) / path) == content for path, content in files.items())


def earlier_reviews(ledger, step, release):
    """the review.result bodies recorded for the step before the clearance event, oldest first; a carried step's
    reviews are in the round it came from, a split child's are its parent's"""
    log = [e for e in ledger.log if isinstance(e, dict)]
    log = log[:next(i for i, e in enumerate(log) if e is release)]
    found, seen, todo = {}, set(), [(ledger.rid, step)]
    while todo:
        subject = todo.pop()
        if subject in seen:
            continue
        seen.add(subject)
        rid, ident = subject
        for i, event in enumerate(log):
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
                todo.append(parent)
    return [found[i] for i in sorted(found)]


def content_problem(root, files, earlier):
    """why these files do not show a change since the earlier reviews; None when they do"""
    if earlier and not isinstance(earlier[-1].get("files"), dict):
        return ("the last review before design clearance recorded no review.files, so nothing shows that the "
                "reviewed files changed")
    for old in (review["files"] for review in earlier if isinstance(review.get("files"), dict)):
        for path in old:
            if path not in files and (Path(root) / path).exists():
                return f"review.files leaves out {path}, which a review before design clearance recorded"
        # a file moved to another path keeps its content
        if all(files.get(path) == content or (path not in files and content in files.values())
               for path, content in old.items()):
            return "the reviewed files have the same content as in a review recorded before design clearance"
    return None
