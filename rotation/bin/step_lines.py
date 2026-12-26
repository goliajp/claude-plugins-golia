"""What the event log records of the branch a step is worked on, and of the commits its reviews named."""

from review_files import counted, reviews_of
from review_identity import fields
from review_wording import wording_only
from step_content import repeated
from step_lib import steps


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
    # a clearance with no branch recorded names the reviewed commit alone, as base and head
    return next((ident for ident, line in elsewhere(vcs, ledger, step) if sha in vcs.line(tip_of(vcs, line), line["base"])
                 or line["branch"] is None and sha == line["head"]), None)


def in_force(vcs, ledger, state, step):
    """the recorded branches a commit is judged by since the clearance; none for a step on the round's tree"""
    return [line for line in current(ledger.events, step, state.released)
            if line["cause"] != "try" or line["branch"] != vcs.round_branch()]


def heads_before(vcs, ledger, step, release):
    """the commits that stood for the step's work at the clearance: those reviewed, and its branch's heads"""
    cleared = next(i for i, event in enumerate(ledger.log) if event is release)
    return ({commit for _, commit in reviewed(vcs, ledger, step, cleared)}
            | {line["head"] for _, line in lines(ledger.events, step) if line["cause"] == "clearance"})


def refusals(vcs, ledger, step):
    """the commits a review refused and none passed later, those with only wording to change left out"""
    found = set()
    for review in counted(ledger, step):
        commit = vcs.commit(review.get("sha"))
        if commit and review.get("verdict") == "pass":
            found.discard(commit)
        elif commit and not wording_only(review):
            found.add(commit)
    return found


def repeats(vcs, ledger, step, sha):
    """the refused commits, and those that led to them, whose change `sha` makes again; none when the last review of
    this very content passed it"""
    last = next((review for review in reversed(counted(ledger, step))
                 if (commit := vcs.commit(review.get("sha"))) and vcs.tree(commit) == vcs.tree(sha)), {})
    if last.get("verdict") == "pass":
        return []
    return makes_again(vcs, ledger, step, refusals(vcs, ledger, step), sha)


def makes_again(vcs, ledger, step, commits, sha):
    """those of `commits`, and of the ones that led to them, whose change `sha` makes again"""
    return repeated(vcs, commits, {line["base"] for _, line in lines(ledger.events, step)},
                    {head for _, line in elsewhere(vcs, ledger, step) for head in (tip_of(vcs, line), line["head"])}, sha)
