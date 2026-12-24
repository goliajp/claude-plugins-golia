"""The commits of a step that is worked on another branch than the round's own tree.

The log knows such a step's branch from step.start / step.try --branch, or from a step.branch event:
  step.branch {id, branch, base, head, cause, basis}
    cause=registered   step.sh branch; base is checked against the commits the step's reviews named
    cause=clearance    written by the kernel with the design clearance: where the branch stood at that moment; with no
                       branch registered and the last reviewed commit outside the round's tree, that commit
    branch             null when a commit was named in place of a branch
"""

import os
import re
import subprocess

from review_files import reviews_of
from review_identity import fields

GENERIC = "review.sha must identify a commit after the recorded design clearance"
HINT = "for a step worked on another branch than the round's tree, record it: step.sh branch <id> --branch <branch>"


class Vcs:
    def __init__(self, project=None, binary=None):
        self.command = [binary or os.environ.get("ROTATION_VCS_BIN") or "git", "-C",
                        project or os.environ["AUTORUN_EVENT_PROJECT"]]

    def ask(self, *args):
        found = subprocess.run([*self.command, *args], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return found.stdout.strip() if found.returncode == 0 else None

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

    def made(self, sha):
        when = self.ask("log", "-1", "--format=%ct", sha)
        return int(when) if when and when.isdigit() else None


def lines(events, step):
    """[(index, {event, cause, branch, base, head})] of the step's recorded branches, oldest first"""
    found = []
    for at, event in enumerate(events):
        body = fields(event.get("step"))
        if body.get("id") != step:
            continue
        if event.get("kind") == "step.branch":
            line = {key: body.get(key) for key in ("cause", "branch", "base", "head")}
        elif event.get("kind") in ("step.start", "step.try") and body.get("branch") and body.get("base"):
            # step.base is where the branch stood when the try began: the step's own base is the first one
            base = next((old["base"] for _, old in reversed(found) if old["branch"] == body["branch"]), body["base"])
            line = {"cause": "try", "branch": body["branch"], "base": base, "head": body["base"]}
        else:
            continue
        found.append((at, {"event": event.get("id"), **line}))
    return found


def reviewed(vcs, ledger, step, before=None):
    """[(event id, commit)] of the step's code reviews, oldest first, those of an earlier round or a split included"""
    rows = [(ledger.log[at].get("id"), vcs.commit(review.get("sha"))) for at, review in reviews_of(ledger, step) or ()
            if before is None or at < before]
    return [row for row in rows if row[1]]


def register(vcs, ledger, step, name, base):
    """(problem, body of the step.branch event) for the branch or commit `name` and the base given, if any"""
    head = vcs.commit(name)
    if vcs.branch(name):
        branch, head = name, vcs.branch(name)
    else:
        branch = None
    if head is None:
        return f"step.branch: '{name}' is neither a branch nor a commit", None
    forks = {}  # where the branch left each reviewed commit: the event that names it, the latest review's last
    for ident, sha in reviewed(vcs, ledger, step):
        if fork := vcs.fork(sha, head):
            forks.pop(fork, None)
            forks[fork] = ident
    basis = "declared"
    if base is not None:
        given, base = base, vcs.commit(base)
        if base is None or not vcs.ancestor(base, head):
            return f"step.base: '{given}' is not a commit the branch descends from", None
        if forks:
            basis = next((ident for fork, ident in reversed(forks.items()) if vcs.ancestor(fork, base)), None)
            if basis is None:
                return (f"step.base: {base[:9]} lies before the point where the branch left the commits this step's "
                        f"reviews named ({', '.join(fork[:9] for fork in forks)})"), None
    elif forks:
        base, basis = list(forks.items())[-1]
    else:
        base = head
    return None, {"id": step, "branch": branch, "base": base, "head": head, "cause": "registered", "basis": basis}


def at_clearance(vcs, ledger, step, release):
    """body of the step.branch event that goes with the clearance event `release`, None for a step on the round's tree"""
    tree = vcs.commit(release.get("head"))
    line = next((line for _, line in reversed(lines(ledger.events, step))), None)
    if line and line["branch"]:
        head = vcs.branch(line["branch"]) or line["head"]
        # a branch with nothing the tree lacks is the tree's own, or one not begun: the tree's head judges both
        if not vcs.ancestor(head, tree):
            return {"id": step, "branch": line["branch"], "base": line["base"], "head": head, "cause": "clearance",
                    "basis": line["event"]}
    before = next(i for i, event in enumerate(ledger.log) if event is release)
    rows = reviewed(vcs, ledger, step, before)
    if line and line["branch"] is None:
        rows.insert(0, (line["event"], line["head"]))
    if not rows or not tree:
        return None
    ident, sha = rows[-1]
    if vcs.ancestor(sha, tree) or vcs.ancestor(tree, sha):
        return None
    return {"id": step, "branch": None, "base": sha, "head": sha, "cause": "clearance", "basis": ident}


def judge(vcs, ledger, state, step, sha, with_files):
    """what the version control says of a pass on `sha` after the step's design clearance: {ok, old, why, line}. `old`
    is a commit from before the clearance, which counts only by the content of review.files"""
    release = ledger.events[state.released]
    tree = release.get("head")
    if tree and vcs.ancestor(tree, sha) and (with_files or not sha.startswith(tree)):
        return {"ok": True}
    after = [line for at, line in lines(ledger.events, step) if at > state.released]
    # a branch recorded by hand replaces what was recorded before it; a try adds its own
    known = after[max((i for i, line in enumerate(after) if line["cause"] == "registered"), default=0):]
    if not known:
        return {"ok": False, "why": f"{GENERIC} (for files that are in no commit, name them in review.files; {HINT})"}
    cleared = next(i for i, event in enumerate(ledger.log) if event is release)
    old = {commit for _, commit in reviewed(vcs, ledger, step, cleared)}
    old |= {line["head"] for _, line in lines(ledger.events, step) if line["cause"] == "clearance"}
    found = [on_line(vcs, line, old, release["ts"], sha, with_files) for line in reversed(known)]
    return next((answer for answer in found if answer["ok"]), found[0])


def on_line(vcs, line, old, cleared_at, sha, with_files):
    """what `judge` answers for one recorded branch of the step; `old` are the commits known at the clearance"""
    def refused(why):
        return {"ok": False, "why": f"{GENERIC}: {sha[:9]} {why}"}

    tip = vcs.branch(line["branch"]) or line["head"]
    named = f"the step's branch {line['branch'] or line['head'][:9]} (step.branch {line['event']})"
    onward = sha != line["head"] and vcs.ancestor(line["head"], sha)
    within = vcs.ancestor(line["base"], sha) and (vcs.ancestor(sha, tip) or vcs.ancestor(sha, line["head"]))
    if not onward and not within:
        return refused(f"is not on {named}; if the step moved to another branch, record that one with step.sh branch")
    kept = {"event": line["event"], "base": line["base"], "head": line["head"]}
    if sha in old:
        return ({"ok": True, "old": True, "line": kept} if with_files else
                refused("was already there at the clearance (for files that are in no commit, name them in review.files)"))
    if any(vcs.ancestor(sha, commit) for commit in old):
        return refused("lies in the history the step had at the clearance")
    if sha == line["base"]:
        return refused(f"is the base of {named}")
    # only what descends from the branch as the clearance found it is later by its ancestry alone
    if not (onward and line["cause"] == "clearance" and line["branch"]):
        made = vcs.made(sha)
        if made is None or made < cleared_at:
            return refused("was committed before the clearance")
    return {"ok": True, "line": kept}
