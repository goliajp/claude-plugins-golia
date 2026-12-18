"""Small files beside a dispatch's result in rotation-state/results/, written and read under the lock of that directory.

<id>.ending   the reason (cancelled | stale) a cancel or a higher rev is ending the dispatch for, written before its
              helper is stopped and removed once the end is recorded or the stop has failed. A process killed in
              between leaves it, and a `wait` that then finds the helper gone ends the dispatch for that reason, not as
              a helper that went away by itself
<id>.unseen   how many `wait`s and `cancel`s in a row marspot reported the start as running while its list had no helper with that
              label

Each is a hint, damaged only from outside (a directory in its place, a write that failed): a mark that cannot be
written, read or removed counts as no mark."""
import os

UNSEEN_LIMIT = 20
REASONS = ("cancelled", "stale")


def _path(state_dir, ident, suffix):
    return os.path.join(state_dir, "results", f"{ident}.{suffix}")


def _drop(path):
    try:
        os.remove(path)
    except OSError:
        pass


def _read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def _write(path, text):
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    except OSError:
        pass


def mark_ending(state_dir, ident, reason):
    _write(_path(state_dir, ident, "ending"), reason)


def unmark_ending(state_dir, ident):
    _drop(_path(state_dir, ident, "ending"))


def planned_end(state_dir, ident):
    """the reason a cancel or a higher rev was ending this dispatch for when it was cut off, or None"""
    reason = _read(_path(state_dir, ident, "ending"))
    return reason if reason in REASONS else None


def unseen(state_dir, ident):
    """one more `wait` that marspot answered running for while its list did not show the helper: the count so far"""
    path = _path(state_dir, ident, "unseen")
    try:
        count = int(_read(path) or 0) + 1
    except ValueError:
        count = 1
    _write(path, str(count))
    return count


def seen(state_dir, ident):
    _drop(_path(state_dir, ident, "unseen"))
