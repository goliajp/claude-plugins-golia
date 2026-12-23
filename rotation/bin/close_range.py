"""Which round a commit range belongs to, for the planner of a close."""


def same_sha(a, b):
    return bool(a and b) and (a.startswith(b) or b.startswith(a))


def opened(rid, events):
    """an executor took the round: its rotation.start, or an executor's registration, is on record"""
    return any(e.get("rotationId") == rid and (e.get("kind") == "rotation.start" or e.get("kind") == "agent.start"
               and (e.get("agent") or {}).get("role") == "rotation") for e in events)


def resolve_range(prev, head, rid, rows, events, git, die):
    """the rid a range belongs to is the row whose prevHead opened it: the id the rotation ran under, which is
    the rotationId its events carry. with no shas given the range is the open rotation's: last row's prevHead..HEAD"""
    head = git("rev-parse", head or "HEAD")
    if not head:
        die("cannot resolve HEAD")
    if not prev:
        if not rows:
            die("no rotations.jsonl row and no <prev-sha> given")
        last = rows[-1]
        if same_sha(last["prevHead"], head) and len(rows) > 1 and not opened(last["rotationId"], events):
            # the close trigger has already written the next row at this head: the closed rotation is the one before
            prev = rows[-2]["prevHead"]
            rid = rid or rows[-2]["rotationId"]
        else:
            prev = last["prevHead"]
            rid = rid or last["rotationId"]
    prev_full = git("rev-parse", prev + "^{commit}")
    if not prev_full:
        die(f"prev sha {prev} is not a commit in the repository")
    if not rid:
        found = [r for r in rows if same_sha(r["prevHead"], prev_full)]
        # rounds that commit nothing share their prevHead: the last row is the next round's until an executor opens it
        if len(found) > 1 and found[-1] is rows[-1] and same_sha(prev_full, head) and not opened(rows[-1]["rotationId"], events):
            found.pop()
        row = found[-1] if found else None
        rid = row["rotationId"] if row else None
    if not rid:
        die("cannot determine the rotation id: pass --rid")
    return prev_full, head, rid
