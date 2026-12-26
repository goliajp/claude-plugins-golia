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

from step_content import empty, nearest, repeated
from step_lines import current, elsewhere, heads_at, heads_before, in_force, lines, refused_since, reviewed, taken, tip_of

GENERIC = "review.sha must identify a commit after the recorded design clearance"
FILES = "for files that are in no commit, name them in review.files"
HINT = "for a step worked on another branch than the round's tree, record it: step.sh branch <id> --branch <branch>"


def restate(release):
    """how a review says that it judged a commit made before the clearance event `release` against the design as cleared"""
    return ("no new commit is needed when the reviewer's own result says that it judged this commit against the design as "
            f"cleared (its design: line): only then add review.design={release.get('id')} to the review.result")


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


def judge(vcs, ledger, state, step, sha, with_files, hints=True, again=None, rewording=False, stated=False):
    """what the version control says of a pass on `sha` after the step's design clearance: {ok, old, why, line, restated}.
    `old` is a commit from before the clearance, or one with the change of such a commit or of one refused since, which
    counts only by the content of review.files. `again`: the commit whose change the review passes this time. `rewording`:
    the answer goes to step.reword, which takes neither review.files nor review.again, so it names neither. `stated`: the
    review names the clearance as the design it judged the commit against, so a commit made before it counts; `restated`
    says that the pass rests on that"""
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
        command, why = recording(vcs, ledger, state, step, name, sha, with_files, again, rewording, stated)
        return f"; {text}: {command}" if command else f"; recording it would not help: {why}"

    old = heads_before(vcs, ledger, step, release)
    content, why = already_there(vcs, ledger, step, release, sha, again, rewording, stated)
    if why and not (content and with_files):
        # the statement is offered only where a pass with it would count
        if hints and restate(release) in why:
            with_it = judge(vcs, ledger, state, step, sha, with_files, again=again, stated=True)
            if not with_it["ok"]:
                return with_it
        return refused(why)
    early = made_before(vcs, old, tree, sha, release["ts"])
    passed = {"ok": True, "old": bool(content), **({"restated": True} if stated and early else {})}
    if not known:
        # a step on the round's tree: only a statement lets a commit pass that the tree had at the clearance
        if stated and early and vcs.ancestor(sha, tree):
            why = owned(vcs, ledger, step, sha)
            return refused(why) if why else passed
        command, why = recording(vcs, ledger, state, step, sha, sha, with_files, again, rewording, stated)
        if not (command or stated or rewording) and recording(vcs, ledger, state, step, sha, sha, with_files, again,
                                                              stated=True)[0]:
            why = f"{HINT}; the commit was made before the clearance, so then: {restate(release)}"
        return {"ok": False, "why": f"{GENERIC} ({'' if rewording else FILES + '; '}{HINT if command else why})"}
    whys = []
    for line in reversed(known):
        why = misplaced(vcs, ledger, step, line, sha, release["ts"], sha in old, remedy,
                        None if rewording else restate(release), stated)
        if why is None:
            return {**passed, "line": {key: line[key] for key in ("event", "base", "head")}}
        whys.append(why)
    # merged into the round's tree, or finished there
    if on_tree and sha in vcs.line(vcs.commit(vcs.round_ref) or tree):
        return passed
    return refused(whys[0])


def made_before(vcs, old, tree, sha, cleared_at):
    """whether `sha` was there at the clearance: a head of the step's branch, the tree's head, or committed earlier"""
    committed = vcs.times(sha)[1]
    return sha in old or sha == tree or committed is None or committed < cleared_at


def already_there(vcs, ledger, step, release, sha, again=None, rewording=False, stated=False):
    """(commit, why): the old or refused commit that `sha` is or repeats, None when it only lies in the history of an old
    one; (None, None) for a commit with something new, or one whose review names the commit it repeats. `stated`: the
    review judged the commit against the design as cleared, so a head no review named before the clearance is not old"""
    files = "" if rewording else f" ({FILES})"
    old, tree = heads_before(vcs, ledger, step, release), vcs.commit(release.get("head"))
    cleared = next(i for i, event in enumerate(ledger.log) if event is release)
    named = {commit for _, commit in reviewed(vcs, ledger, step, cleared)}
    if sha in named:
        return sha, f"was already there at the clearance{files}"
    if sha in old or sha == tree:
        if sha not in heads_at(vcs, ledger, step, release):
            return sha, ("was the head of the step's branch at an earlier clearance of its design, not at the one in force"
                         + ("" if rewording else f": review.design counts for the head at the latest clearance only{files}"))
        if not stated:
            return sha, "was already there at the clearance" + ("" if rewording else f" ({FILES}; {restate(release)})")
    elif any(vcs.ancestor(sha, commit) for commit in (*old, tree)):
        return None, "lies in the history the step had at the clearance"
    if before := empty(vcs, sha):
        return before, f"changes nothing against {before[:9]}, the commit before it{files}"
    since = refused_since(vcs, ledger, step, release)
    same = repeated(vcs, old - {sha} | since, {line["base"] for _, line in lines(ledger.events, step)},
                    {head for _, line in elsewhere(vcs, ledger, step) for head in (tip_of(vcs, line), line["head"])}, sha)
    if not same or again in same:
        return None, None
    if same[0] in since:
        when = "which a review refused after the clearance"
    elif any(vcs.ancestor(same[0], commit) for commit in (*old, tree)):
        when = "which was already there at the clearance"
    else:
        above = next(commit for commit in sorted(since) if vcs.ancestor(same[0], commit))
        when = f"which lies in the history of {above[:9]}, a commit a review refused after the clearance"
    why = f"changes nothing against {same[0][:9]}, {when}{files}"
    if rewording:
        return same[0], why
    return same[0], (f"{why}. When the review passes this change all the same, because the fix went into an earlier commit "
                     "of the branch (as with rebase --autosquash), it names that commit: add "
                     f"review.again={same[0]} to the review.result")


def reword_problem(vcs, ledger, state, step, before, after):
    """why a review of wording on commit `before`, answered on `after`, does not come after the design clearance. An amend
    takes `before` off the branch; as both have the same code, only `after` has to be on it"""
    release = ledger.events[state.released]
    if in_force(vcs, ledger, state, step):
        why = already_there(vcs, ledger, step, release, before, rewording=True)[1]
        if why is None and (vcs.times(before)[1] or 0) < release["ts"]:
            why = "was committed before the clearance"
        if why:
            return f"{GENERIC}: {before[:9]} {why}"
        judged = (after,)
    else:
        judged = (before, after)
    return next((found["why"] for sha in judged if not (found := judge(vcs, ledger, state, step, sha, False,
                                                                               rewording=True))["ok"]), None)


def recording(vcs, ledger, state, step, name, sha, with_files, again=None, rewording=False, stated=False):
    """(the step.sh branch command that records `name` and lets a pass on `sha` count, None), or (None, why none does):
    each command is tried on a copy of the log before it is told"""
    whys = []
    for base in dict.fromkeys((None, vcs.commit(sha + "^1"))):
        problem, body = register(vcs, ledger, step, name, base)
        if not problem:
            event = {"id": "to be recorded", "kind": "step.branch", "step": body}
            after = copy(ledger)
            after.events, after.log = [*ledger.events, event], [*ledger.log, event]
            found = judge(vcs, after, state, step, sha, with_files, hints=False, again=again, rewording=rewording,
                          stated=stated)
            if found["ok"]:
                command = f"step.sh branch {step} --branch {name if body['branch'] else sha[:9]}"
                return command + (" --base <the commit before the step's first>" if base else ""), None
            problem = found["why"].removeprefix(f"{GENERIC}: ")
        whys.append(problem)
    return None, whys[0]


def owned(vcs, ledger, step, sha):
    """why `sha` is the work of another step of the round, None when no other step's recorded branch has it"""
    owner = taken(vcs, ledger, step, sha)
    return owner and (f"is on the branch recorded for step {owner}; if it is not {owner}'s, correct that record: step.sh "
                      f"branch {owner} --branch <branch or its last commit> [--base <commit>]")


def misplaced(vcs, ledger, step, line, sha, cleared_at, reviewed_before, remedy, statement=None, stated=False):
    """why `sha` is not a new commit of the step on this recorded branch, None when it is one. `statement`: how a review
    says that it judged an older commit against the cleared design, None where none can; `stated`: this one does"""
    head, base, tip = line["head"], line["base"], vcs.branch(line["branch"])
    named = f"the step's branch {line['branch'] or head[:9]} (step.branch {line['event']})"
    onward = sha != head and head in vcs.line(sha)
    if not (vcs.ancestor(sha, tip or head) or vcs.ancestor(sha, head) or onward and not tip):
        return f"is not on {named}" + remedy(sha, "if the step moved to another branch, record that branch or this commit")
    # a head at the clearance that the statement lets pass is checked like a new commit: it may be nobody's work here
    if reviewed_before and not stated and vcs.ancestor(base, sha):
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
    if why := owned(vcs, ledger, step, sha):
        return why
    committed = vcs.times(sha)[1]
    if (committed is None or committed < cleared_at) and not stated:
        if statement:
            return f"was committed before the clearance; {statement}"
        return ("was committed before the clearance; if it is new work of the step, amend it once without a change (commit "
                "--amend --no-edit)" + ("" if line["branch"] else f", record it with step.sh branch {step} --branch <new "
                                        "commit>") + " and submit the new commit")
    return None
