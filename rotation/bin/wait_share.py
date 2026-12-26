"""What the `hardev agent wait`s of one machine share, so that many cost marspot no more than one.

The helper list, asked for once per interval: ~/.local/state/rotation-kernel/waits/<key>.json holds marspot's last
answer, a refusal too, and when it came. The key is made of what decides which marspot answers: the marspot-peer path,
MARSPOT_CONTROL and MARSPOT_STATE_DIR. Two marspots number their helpers alike. A wait reads the answer under the flock of
the .lock beside it and asks marspot itself, still under that lock, only when the answer is older than its own interval;
the others are behind the lock meanwhile and read the new one. Where the directory cannot be written, a wait asks for
itself.

The seat of a dispatch: the wait that holds the flock of rotation-state/results/<dispatch id>.wait asks after the
helper, any other for the same dispatch follows the log. The system frees the lock when its holder dies; from a holder that is
there and does not move, the others know by its beat."""
import contextlib
import fcntl
import hashlib
import json
import os
import time

from helper_lib import TIMEOUT, MarspotError, all_rows, split
from tables_lib import marspot_peer

BEAT = 24         # bytes of the seat file in front of the last sighting
NO_RESULT = "-"   # in a sighting: no finished result was seen
SLOWEST = 25      # seconds between two questions at most: the end of a helper is seen within 30
GROWS_OVER = 1800  # seconds of running that add the interval once more


def pace(interval, row):
    """the interval for a helper in this row: longer the longer it has run, up to SLOWEST"""
    ran = (row or {}).get("running_s")
    if not isinstance(ran, int):
        ran = 0
    return min(SLOWEST, interval * (1 + ran / GROWS_OVER))


class SharedList:
    def __init__(self):
        which = [marspot_peer() or "marspot-peer", *(os.environ.get(k) or "" for k in ("MARSPOT_CONTROL", "MARSPOT_STATE_DIR"))]
        name = hashlib.sha256("\0".join(which).encode(errors="surrogateescape")).hexdigest()[:12]
        self.path = os.path.join(os.path.expanduser("~/.local/state/rotation-kernel/waits"), name + ".json")
        self.at = 0         # when the answer read last came
        self.asked = False  # whether this wait asked for it, rather than another one

    def look(self, interval, fresh=False, doubt=False):
        """(helpers that are there, closed ones) from an answer younger than `interval` seconds, or from a new one when
        `fresh`, or when `doubt` and that answer is a refusal; MarspotError when it is one"""
        came = time.time()
        with self.locked() as mine:
            known = self.read() if mine and not fresh else None
            self.asked = (known is None or doubt and "error" in known
                          or not (0 <= time.time() - known["at"] < interval or came <= known["at"] <= time.time()))
            if self.asked:
                known = ask()
                if mine:
                    self.write(known)
        self.at = known["at"]
        if "error" in known:
            raise MarspotError(*known["error"])
        return split(known["rows"])

    def rest(self, interval):
        """sleep until the answer read last is `interval` old, so that the next look, with the same `interval`, finds or
        fetches a newer one"""
        time.sleep(min(interval, max(0, self.at + interval - time.time())) + 0.01)

    @contextlib.contextmanager
    def locked(self):
        """whether the lock is held: not where it cannot be made, nor when its holder does not come back"""
        try:
            os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
            fd = os.open(self.path.removesuffix(".json") + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
        except OSError:
            yield False
            return
        try:
            until, mine = time.monotonic() + TIMEOUT + 10, False
            while not mine and time.monotonic() < until:
                if not (mine := flocked(fd)):
                    time.sleep(0.1)
            yield mine
        finally:
            os.close(fd)

    def read(self):
        try:
            with open(self.path, encoding="utf-8") as f:
                known = json.load(f)
        except (OSError, ValueError):
            return None
        return known

    def write(self, known):
        part = self.path + ".part"
        try:
            with open(os.open(part, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
                json.dump(known, f)
            os.replace(part, self.path)
        except OSError:  # a full disk: each wait asks for itself
            pass


def ask():
    try:
        answer = {"rows": all_rows()}
    except MarspotError as e:
        answer = {"error": [e.code, str(e)]}
    return {**answer, "at": time.time()}


def flocked(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


class Seat:
    """the file has the holder's pid and its interval, written again before every look, and after them the state the
    helper was last seen in, when, and the sha256 of its result when it was stopped with one and at no question. A wait
    that ends without the end on record leaves the file to the next one"""

    def __init__(self, state_dir, ident):
        results = os.path.join(state_dir, "results")
        os.makedirs(results, exist_ok=True)
        self.path = os.path.join(results, ident + ".wait")
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        self.mine = False
        self.last = None
        self.beaten, self.since = None, 0  # the holder's last beat, and when this wait first saw it

    def take(self):
        self.mine = self.mine or flocked(self.fd)
        return self.mine

    def beat(self, every):
        if self.mine:  # a follower that asks as well leaves the file to the holder
            os.pwrite(self.fd, f"{os.getpid():<10} {every:<12.3f}\n".encode(), 0)

    def saw(self, state, at, sha=None):
        self.last = state, int(at), sha
        if self.mine:
            os.pwrite(self.fd, f"{str(state):<12} {int(at):<12} {sha or NO_RESULT:<64}\n".encode(), BEAT)

    def seen(self):
        """(state, when, sha256 of the finished result or None) of the helper's last sighting by this wait, else by the
        one that had the seat before, or None"""
        if self.last:
            return self.last
        words = self.read()
        return (words[2], int(words[3]), None if words[4] == NO_RESULT else words[4]) if len(words) == 5 else None

    def read(self):
        return os.pread(self.fd, 256, 0).decode().split()

    def holder(self):
        return (self.read() or "?")[0]

    def still(self):
        """whether the holder has not beaten for two of its intervals: suspended, or stuck in a call"""
        beaten, now = os.fstat(self.fd).st_mtime_ns, time.monotonic()
        if beaten != self.beaten:
            self.beaten, self.since = beaten, now
        every = float((self.read()[1:] or [SLOWEST])[0])
        return now - self.since > 2 * every

    def clear(self):
        """with the end on record nobody needs the seat again; one who still has the file open finds the end first"""
        with contextlib.suppress(FileNotFoundError):
            os.remove(self.path)
