"""The commits of a step that is worked on another branch than the round's own tree.

The log knows such a step's branch from step.start / step.try --branch, or from a step.branch event:
  step.branch {id, branch, base, head, authored, committed, cause, basis}      (step_vcs.py reads the commits)
    cause=registered   step.sh branch; base is checked against the commits the step's reviews named
    cause=clearance    written by the kernel with the design clearance: where the branch stood at that moment; with no
                       branch registered and the last reviewed commit outside the round's tree, that commit
    branch             null when a commit was named in place of a branch
    authored           author time of the head: an amend or a rebase renews `committed` and leaves this one, so work
                       older than the clearance shows here
"""

from copy import copy
from itertools import islice

from review_files import reviews_of
from review_identity import fields
from step_lib import steps

COMPARED = 50  # commits before each old one whose content is compared: each costs a few calls of the version control
GENERIC = "review.sha must identify a commit after the recorded design clearance"
FILES = "for files that are in no commit, name them in review.files"
HINT = "for a step worked on another branch than the round's tree, record it: step.sh branch <id> --branch <branch>"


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


def current(events, step, after=-1):
    """the lines in force: a branch recorded by hand replaces what was recorded before it, a try adds its own"""
    found = [line for at, line in lines(events, step) if at > after]
    return found[max((i for i, line in enumerate(found) if line["cause"] == "registered"), default=0):]


def elsewhere(vcs, ledger, step):
    """[(step, line)] of the branches recorded for the round's other steps, those given up and those this one replaces
    left out"""
    planned = {ident: row for (_, ident), row in steps(ledger.events, ledger.rid).items()}
    replaces = {fields(e.get("step")).get("id"): fields(e.get("step")).get("from") for e in ledger.events
                if e.get("kind") == "step.add"}
    skip = set()
    while step and step not in skip:
        skip.add(step)
        step = replaces.get(step)
    return [(ident, line) for ident, row in planned.items() if ident not in skip and row["state"] not in ("dropped", "failed")
            for line in current(ledger.events, ident) if line["branch"] != vcs.round_branch()]


def tip_of(vcs, line):
    return vcs.branch(line["branch"]) or line["head"]


def taken(vcs, ledger, step, sha):
    """the other step whose recorded branch `sha` was made on, None when there is none"""
    return next((ident for ident, line in elsewhere(vcs, ledger, step) if sha in vcs.line(tip_of(vcs, line), line["base"])), None)


def register(vcs, ledger, step, name, base):
    """(problem, body of the step.branch event) for the branch or commit `name` and the base given, if any"""
    branch = name if vcs.branch(name) else None
    head = vcs.branch(name) or vcs.commit(name)
    if head is None:
        return f"step.branch: '{name}' is neither a branch nor a commit", None
    owner = (next((ident for ident, line in elsewhere(vcs, ledger, step) if line["branch"] == branch), None) if branch
             else None if any(head in vcs.line(tip_of(vcs, line), line["base"]) for line in current(ledger.events, step))
             else taken(vcs, ledger, step, head))
    if owner:
        return (f"step.branch: '{name}' is recorded for step {owner} of this round; if {owner} no longer works there, record "
                f"its last commit first: step.sh branch {owner} --branch <commit>"), None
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
        base, basis = nearest(vcs, head, vcs.forks(head)) or head, "fork"
    return None, body_of(vcs, step, branch, base, head, "registered", basis)


def body_of(vcs, step, branch, base, head, cause, basis):
    authored, committed = vcs.times(head)
    return {"id": step, "branch": branch, "base": base, "head": head, "authored": authored, "committed": committed,
            "cause": cause, "basis": basis}


def nearest(vcs, sha, commits):
    return min(commits, key=lambda commit: len(vcs.line(sha, commit)), default=None)


def at_clearance(vcs, ledger, step, release):
    """body of the step.branch event that goes with the clearance event `release`, None for a step on the round's tree"""
    tree = vcs.commit(release.get("head"))
    line = next((line for _, line in reversed(lines(ledger.events, step))), None)
    before = next(i for i, event in enumerate(ledger.log) if event is release)
    rows = reviewed(vcs, ledger, step, before)
    if line and line["branch"] is None:
        rows.insert(0, (line["event"], line["head"]))
    ident, sha = rows[-1] if rows else (None, None)
    outside = bool(sha and tree) and not vcs.ancestor(sha, tree) and not vcs.ancestor(tree, sha)
    if line and line["branch"] and line["branch"] != vcs.round_branch():
        head = tip_of(vcs, line)
        # a branch with nothing the tree lacks was not used when the last review was of a commit elsewhere
        if not outside or not vcs.ancestor(head, tree):
            return body_of(vcs, step, line["branch"], line["base"], head, "clearance", line["event"])
    return body_of(vcs, step, None, sha, sha, "clearance", ident) if outside else None


def judge(vcs, ledger, state, step, sha, with_files, hints=True):
    """what the version control says of a pass on `sha` after the step's design clearance: {ok, old, why, line}. `old`
    is a commit from before the clearance or one with the content of such a commit, which counts only by the content of
    review.files"""
    release = ledger.events[state.released]
    tree = vcs.commit(release.get("head"))
    on_tree = vcs.ancestor(tree, sha) and (with_files or sha != tree)
    known = in_force(vcs, ledger, state, step)
    if not known and on_tree:
        return {"ok": True}

    def refused(why):
        return {"ok": False, "why": f"{GENERIC}: {sha[:9]} {why}"}

    def remedy(name, text):
        """`text` with the command that records `name`, or why the pass would be refused after it as well"""
        if not hints:
            return ""
        command, why = recording(vcs, ledger, state, step, name, sha, with_files)
        return f"; {text}: {command}" if command else f"; recording it would not help: {why}"

    old = heads_before(vcs, ledger, step, release)
    content, why = already_there(vcs, ledger, step, old, tree, sha)
    if why and not (content and with_files):
        return refused(why)
    if not known:
        command, why = recording(vcs, ledger, state, step, sha, sha, with_files)
        return {"ok": False, "why": f"{GENERIC} ({FILES}; {HINT if command else why})"}
    whys = []
    for line in reversed(known):
        why = misplaced(vcs, ledger, step, line, sha, release["ts"], sha in old, remedy)
        if why is None:
            return {"ok": True, "old": bool(content), "line": {key: line[key] for key in ("event", "base", "head")}}
        whys.append(why)
    # merged into the round's tree, or finished there
    if on_tree and sha in vcs.line(vcs.commit(vcs.round_ref) or tree):
        return {"ok": True, "old": bool(content)}
    return refused(whys[0])


def in_force(vcs, ledger, state, step):
    """the recorded branches a commit is judged by since the clearance; none for a step on the round's tree"""
    return [line for line in current(ledger.events, step, state.released)
            if line["cause"] != "try" or line["branch"] != vcs.round_branch()]


def heads_before(vcs, ledger, step, release):
    """the commits that stood for the step's work at the clearance: those reviewed, and its branch's heads"""
    cleared = next(i for i, event in enumerate(ledger.log) if event is release)
    return ({commit for _, commit in reviewed(vcs, ledger, step, cleared)}
            | {line["head"] for _, line in lines(ledger.events, step) if line["cause"] == "clearance"})


def already_there(vcs, ledger, step, old, tree, sha):
    """(commit, why): the old commit that `sha` is or repeats, None when it only lies in the history of one; (None, None)
    for a commit with something new"""
    if sha in old or sha == tree:
        return sha, f"was already there at the clearance ({FILES})"
    if any(vcs.ancestor(sha, commit) for commit in (*old, tree)):
        return None, "lies in the history the step had at the clearance"
    same = same_content(vcs, old, {line["base"] for _, line in lines(ledger.events, step)}, sha)
    return same, same and f"changes nothing against {same[:9]}, which was already there at the clearance ({FILES})"


def reword_problem(vcs, ledger, state, step, before, after):
    """why a review of wording on commit `before`, answered on `after`, does not come after the design clearance. An amend
    takes `before` off the branch; as both have the same code, only `after` has to be on it"""
    release = ledger.events[state.released]
    if in_force(vcs, ledger, state, step):
        old = heads_before(vcs, ledger, step, release)
        why = already_there(vcs, ledger, step, old, vcs.commit(release.get("head")), before)[1]
        if why is None and (vcs.times(before)[1] or 0) < release["ts"]:
            why = "was committed before the clearance"
        if why:
            return f"{GENERIC}: {before[:9]} {why}"
        judged = (after,)
    else:
        judged = (before, after)
    return next((found["why"] for sha in judged if not (found := judge(vcs, ledger, state, step, sha, False))["ok"]), None)


def recording(vcs, ledger, state, step, name, sha, with_files):
    """(the step.sh branch command that records `name` and lets a pass on `sha` count, None), or (None, why none does):
    each command is tried on a copy of the log before it is told"""
    whys = []
    for base in dict.fromkeys((None, vcs.commit(sha + "^1"))):
        problem, body = register(vcs, ledger, step, name, base)
        if not problem:
            event = {"id": "to be recorded", "kind": "step.branch", "step": body}
            after = copy(ledger)
            after.events, after.log = [*ledger.events, event], [*ledger.log, event]
            found = judge(vcs, after, state, step, sha, with_files, hints=False)
            if found["ok"]:
                command = f"step.sh branch {step} --branch {name if body['branch'] else sha[:9]}"
                return command + (" --base <the commit before the step's first>" if base else ""), None
            problem = found["why"].removeprefix(f"{GENERIC}: ")
        whys.append(problem)
    return None, whys[0]


def same_content(vcs, old, bases, sha):
    """the commit of `old`, or of the step's commits that lead to one, with the tree of `sha` or with the same change
    since it left the other branches: what an amend, a rebase or a cherry-pick without a new line gives; else None"""
    def landed(commit):
        return any(commit in vcs.line(trunk) for trunk in set(vcs.trunks().values()))

    def starts(commit):
        return dict.fromkeys([*([] if landed(commit) else vcs.forks(commit)),  # the forks of a landed one are not its own
                              *(base for base in bases if base != commit and vcs.ancestor(base, commit))])

    earlier = {}
    for commit in sorted(old):
        begun = nearest(vcs, commit, starts(commit))
        led = vcs.line(commit, begun) if begun else {commit: vcs.commit(commit + "^1")}
        earlier.update(islice(led.items(), COMPARED))
    own = vcs.tree(sha)
    if same := next((commit for commit in earlier if vcs.tree(commit) == own), None):
        return same
    froms = starts(sha)
    if vcs.commit(sha + "^2") or landed(sha):
        # what the merge brought in, or the landed commit alone: below it others' commits may lie. Empty ones are passed over
        froms[next((below for below in islice(vcs.line(sha), 1, COMPARED) if vcs.tree(below) != own), None)] = None
    froms.pop(None, None)
    changes = {vcs.change(start, sha) for start in froms} - {None}
    return next((commit for commit, parent in earlier.items() if changes and
                 any(vcs.change(start, commit) in changes for start in (*starts(commit), parent) if start)), None)


def misplaced(vcs, ledger, step, line, sha, cleared_at, reviewed_before, remedy):
    """why `sha` is not a new commit of the step on this recorded branch, None when it is one"""
    head, base, tip = line["head"], line["base"], vcs.branch(line["branch"])
    named = f"the step's branch {line['branch'] or head[:9]} (step.branch {line['event']})"
    onward = sha != head and head in vcs.line(sha)
    if not (vcs.ancestor(sha, tip or head) or vcs.ancestor(sha, head) or onward and not tip):
        return f"is not on {named}" + remedy(sha, "if the step moved to another branch, record that branch or this commit")
    if reviewed_before and vcs.ancestor(base, sha):
        return None
    if sha == base or not vcs.ancestor(base, sha):
        where = (f"is the base of {named}, where the step's own commits begin" if sha == base else
                 f"does not descend from {base[:9]}, the base recorded for {named}")
        return where + remedy(line["branch"] or sha, "if the step's commits begin earlier, or the branch was amended or "
                              "rebased since, record it again")
    if not (onward or sha in vcs.line(tip or head, base) or sha in vcs.line(head, base)):
        return f"came to {named} by a merge" + remedy(sha, "if it is the step's own work, record it")
    if not (line["cause"] == "registered" and line["branch"] is None and sha == head):
        for name, trunk in vcs.trunks().items():
            if name.removeprefix("origin/") != line["branch"] and sha in vcs.line(trunk, base):
                return f"is a commit of {name}, not of {named}" + remedy(sha, "if it is the step's own work, record it")
    if owner := taken(vcs, ledger, step, sha):
        return (f"is on the branch recorded for step {owner}; if it is not {owner}'s, correct that record: step.sh branch "
                f"{owner} --branch <branch or its last commit> [--base <commit>]")
    committed = vcs.times(sha)[1]
    if committed is None or committed < cleared_at:
        return ("was committed before the clearance; if it is new work of the step, amend it once without a change (commit "
                "--amend --no-edit)" + ("" if line["branch"] else f", record it with step.sh branch {step} --branch <new "
                                        "commit>") + " and submit the new commit")
    return None
