"""Whether a commit makes a change again that was refused: judged by what it changes, not by its id, its branch or its
base, so that an amend, a rebase, a cherry-pick, a squash or a merge does not make a refused change a new one."""

from itertools import islice

COMPARED = 50  # commits before each refused one whose change is compared: each costs a few calls of the version control


def nearest(vcs, sha, commits):
    return min(commits, key=lambda commit: len(vcs.line(sha, commit)), default=None)


def empty(vcs, sha):
    """the commit before `sha` when `sha` changes nothing against it, else None"""
    before = vcs.commit(sha + "^1")
    return before if before and vcs.tree(before) == vcs.tree(sha) else None


def left(vcs, sha, others):
    """where `sha` left the trunks and the branches of the round's other steps"""
    return {*vcs.forks(sha), *(vcs.fork(sha, head) for head in others)} - {None, sha}


def passes_on(vcs, sha):
    """`sha`, and the commits whose work it only passes on: the one before an empty commit, and those a merge with
    nothing of its own joined, without what the merge took from a trunk"""
    trunks = [vcs.line(head) for head in set(vcs.trunks().values())]
    found, todo = [], [sha]
    while todo and len(found) < COMPARED:
        commit = todo.pop()
        if commit in found:
            continue
        found.append(commit)
        parents = vcs.parents(commit)
        if len(parents) < 2:
            todo += filter(None, [empty(vcs, commit)])
        elif len(parents) > 2 or joins(vcs, commit, *parents):
            todo += [parent for parent in parents
                     if not any(vcs.ancestor(parent, other) for other in parents if other != parent)
                     and not any(parent in line and commit not in line for line in trunks)]
    return found


def joins(vcs, merge, one, other):
    """whether `merge` holds no more than its two parents do: no file that both changed has a line of its own"""
    taken, kept, fork = vcs.files(one, merge), vcs.files(other, merge), vcs.fork(one, other)
    for name in taken.keys() & kept.keys():
        whole = fork and (taken[name] == vcs.files(fork, other).get(name) or kept[name] == vcs.files(fork, one).get(name))
        # added to both parents or removed from both; blank lines and the note on a missing newline tell nothing
        if not whole and any(row[1:].strip() and not row.startswith(b"\\") for row in {*taken[name]} & {*kept[name]}):
            return False
    return True


def repeated(vcs, old, bases, others, sha):
    """the commits of `old`, and of those that led to them, whose change `sha` makes again, those of `old` first: the
    change of one of them or of all up to it. `bases`: where the step's branch was recorded to begin; `others`: heads
    of the other steps' branches"""
    new = passes_on(vcs, sha)
    trees = {vcs.tree(commit) for commit in new}
    changes = {vcs.change(start, commit) for commit in new for start in {*vcs.parents(commit), *left(vcs, commit, others)}}
    changes.discard(None)
    found = {}
    for commit in sorted(old):
        landed = any(commit in vcs.line(head) for head in set(vcs.trunks().values()))
        recorded = {base for base in bases if base != commit and vcs.ancestor(base, commit)}
        begun = (nearest(vcs, commit, [] if landed else vcs.forks(commit)) or nearest(vcs, commit, recorded)
                 or vcs.commit(commit + "^1"))
        led = list(islice(vcs.line(commit, begun), COMPARED)) if begun else [commit]
        points = recorded | (set() if landed else left(vcs, commit, others))
        for at, made in enumerate(led):
            if made in found:
                continue
            parents = vcs.parents(made)
            starts = {begun, *(parents if len(parents) == 1 else parents[1:]),  # against the first: what a merge took in
                      *points.intersection(led[at + 1:])} - {None}
            found[made] = vcs.tree(made) in trees or any(vcs.change(start, made) in changes for start in starts)
    return sorted((commit for commit, same in found.items() if same), key=lambda commit: commit not in old)
