"""What step_branch.py asks the version control, git or alt: ancestry, first-parent lines, and what a commit changes."""

import hashlib
import os
import re
import subprocess

TRUNKS = ("develop", "main", "master")
HUNK = re.compile(rb"@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@")
# what the caller's git configuration would change in the text of a diff
PLAIN = ("-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false")
EXACT = ("--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--full-index")


class Vcs:
    def __init__(self, project=None, binary=None):
        self.git = (os.environ.get("ROTATION_VCS_KIND") or "git") == "git"
        self.command = [binary or os.environ.get("ROTATION_VCS_BIN") or "git", "-C",
                        project or os.environ["AUTORUN_EVENT_PROJECT"]]
        self.round_ref = os.environ.get("AUTORUN_EVENT_REF") or "HEAD"
        self.answers = {}

    def once(self, key, compute):
        if key not in self.answers:
            self.answers[key] = compute()
        return self.answers[key]

    def run(self, *args):
        command = [self.command[0], *PLAIN, *self.command[1:]] if self.git else self.command
        found = subprocess.run([*command, *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return found.stdout if found.returncode == 0 else None

    def ask(self, *args):
        found = self.once(args, lambda: self.run(*args))
        return None if found is None else found.decode(errors="replace").strip()

    def commit(self, name):
        if not isinstance(name, str) or not name or name.startswith(("-", "^")):
            return None
        found = self.ask("rev-parse", "--verify", name + "^{commit}")
        return found if found and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", found) else None

    def branch(self, name):
        return self.commit(f"refs/heads/{name}") if name else None

    def ancestor(self, old, new):
        """whether `new` is `old` or descends from it"""
        return bool(old and new) and self.ask("merge-base", "--is-ancestor", old, new) is not None

    def fork(self, one, other):
        return self.commit(self.ask("merge-base", one, other))

    def times(self, sha):
        """(author time, commit time) of `sha`, None for one the version control does not tell"""
        found = (self.ask("log", "-n", "1", "--format=%at %ct", sha) or "").split()
        return tuple(int(when) for when in found) if len(found) == 2 and all(map(str.isdigit, found)) else (None, None)

    def tree(self, sha):
        return self.ask("rev-parse", "--verify", sha + "^{tree}")

    def parents(self, sha):
        rows = (self.ask("rev-list", "-n", "1", "--parents", sha) or "").split()
        return rows[1:]

    def line(self, tip, base=None):
        """{commit: its first parent or None} from `tip` back along first parents, newest first, without what leads to
        `base`: the commits made on a branch, not those a merge brought in"""
        def read():
            rows = (self.ask("rev-list", "--first-parent", "--parents", tip, *([f"^{base}"] if base else [])) or "").split("\n")
            return {row[0]: row[1] if len(row) > 1 else None for row in map(str.split, rows) if row}
        return self.once(("line", tip, base), read)

    def round_branch(self):
        """the branch of the round's own tree, None on a detached head"""
        if self.round_ref != "HEAD":
            return self.round_ref
        found = self.ask("rev-parse", "--abbrev-ref", "HEAD")
        return None if found in (None, "", "HEAD") else found

    def trunks(self):
        """{name: head} of the branches others land their work on, the round's own among them"""
        def read():
            found = {name: self.branch(name) for name in (self.round_branch(), *TRUNKS) if name}
            for name in ("HEAD", *TRUNKS):
                found[f"origin/{name}"] = self.commit(f"refs/remotes/origin/{name}")
            return {name: head for name, head in found.items() if head}
        return self.once("trunks", read)

    def forks(self, sha):
        """where `sha` last left each trunk: the newest commit made on the trunk that leads to `sha`, `sha` left out"""
        found = []
        for head in dict.fromkeys(self.trunks().values()):
            ahead = self.line(head, sha)
            at = list(ahead.values())[-1] if ahead else head
            if at and at != sha and at not in found:
                found.append(at)
        return found

    def files(self, old, new):
        """{file: rows} of what `new` changes in `old`: the modes of the file and its removed and added lines, or the new
        content of a binary one"""
        def read():
            return changed(self.run("diff", *(EXACT if self.git else ()), old, new) or b"")
        return self.once(("files", old, new), read)

    def change(self, old, new):
        """a digest of what `new` changes in `old`, the same wherever the change is applied. None for no change or no
        answer"""
        digests = [hashlib.sha256(b"\n".join([name, *rows])).digest() for name, rows in self.files(old, new).items()]
        return hashlib.sha256(b"\0".join(sorted(digests))).hexdigest() if digests else None


def changed(text):
    """{file: rows} of a unified diff, without line numbers, context and the ids of text blobs"""
    files, kept, index, left, right = {}, None, b"", 0, 0
    for row in text.split(b"\n"):
        if left > 0 or right > 0:
            if row[:1] in (b"-", b"+"):
                kept.append(row)
            left -= row[:1] in (b"-", b" ", b"")
            right -= row[:1] in (b"+", b" ", b"")
        elif row.startswith(b"diff --"):
            kept, index = files.setdefault(row, []), b""
        elif kept is None or not row:
            continue
        elif hunk := HUNK.match(row):
            left, right = (int(count) if count is not None else 1 for count in hunk.groups())
        elif row.startswith(b"index "):
            index = row.split()[1].rpartition(b"..")[2]
        elif row.startswith(b"Binary files "):
            kept.append(index)
        elif row.startswith((b"old mode", b"new mode", b"new file", b"deleted file", b"rename ", b"\\ No newline")):
            kept.append(row)
    return files
