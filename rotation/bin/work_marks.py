"""Small files beside a dispatch's result in rotation-state/results/, written and read under the lock of that directory.

<id>.ending   the reason (cancelled | stale) a cancel or a higher rev is ending the dispatch for, written before its
              helper is stopped and removed once the end is recorded or the stop has failed. A process killed in
              between leaves it, and a `wait` that then finds the helper gone ends the dispatch for that reason, not as
              a helper that went away by itself
<id>.unseen   how many `wait`s in a row marspot reported the start as running while its list had no helper with that
              label"""
import os

UNSEEN_LIMIT = 20


def _path(state_dir, ident, suffix):
    return os.path.join(state_dir, "results", f"{ident}.{suffix}")


def _drop(path):
    try:
        os.remove(path)
    except FileNotFoundError:
        pass


def mark_ending(state_dir, ident, reason):
    with open(_path(state_dir, ident, "ending"), "w", encoding="utf-8") as f:
        f.write(reason + "\n")


def unmark_ending(state_dir, ident):
    _drop(_path(state_dir, ident, "ending"))


def planned_end(state_dir, ident):
    """the reason a cancel or a higher rev was ending this dispatch for when it was cut off, or None"""
    try:
        with open(_path(state_dir, ident, "ending"), encoding="utf-8") as f:
            return f.read().strip() or None
    except FileNotFoundError:
        return None


def unseen(state_dir, ident):
    """one more `wait` that marspot answered running for while its list did not show the helper: the count so far"""
    path = _path(state_dir, ident, "unseen")
    try:
        with open(path, encoding="utf-8") as f:
            count = int(f.read().strip() or 0) + 1
    except FileNotFoundError:
        count = 1
    with open(path, "w", encoding="utf-8") as f:
        f.write(f"{count}\n")
    return count


def seen(state_dir, ident):
    _drop(_path(state_dir, ident, "unseen"))
