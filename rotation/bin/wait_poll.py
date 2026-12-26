"""How a `hardev agent wait` waits: asking marspot after its helper, or following another wait for the same dispatch."""
import hashlib
import re
import sys
import time

from helper_lib import MarspotError, by_id, marspot
from wait_share import SLOWEST, SharedList, pace

EXTEND_BELOW = 600  # seconds of budget left
EXTEND_BY = 30      # minutes
LONGEST = 360       # minutes, marspot's own limit
# polls a helper may be stopped with neither a result nor a prompt (it can be waiting on its own background command),
# and polls marspot may fail to answer, before `wait` gives up
PATIENCE = 20
FOLLOW = 5   # seconds at most between two looks of a second wait at the log
QUIET = 300  # seconds without output after which a running helper with a result file is remarked on
CHOICE = re.compile(r"^\s*[│|]?\s*[❯›>]\s*\d+\.\s", re.M)
CONFIRM = re.compile(r"(esc to cancel|enter to (confirm|select|continue)|\(esc\))", re.I)


def say(message):
    try:
        print(f"agent wait: {message}", file=sys.stderr, flush=True)
    except OSError:  # nobody reads it any more; what the wait has to record comes first
        pass


def prompt_on(screen):
    """the lines of a question the helper is stopped at, or None. Both a marked numbered choice and the key hint are
    required near the end of the screen: a reply that merely quotes one of them is no prompt"""
    tail = "\n".join([line.rstrip() for line in screen.rstrip().split("\n")][-25:])
    return tail.strip("\n") if CHOICE.search(tail) and CONFIRM.search(tail) else None


def read_screen(name):
    try:
        return marspot("pane", "read", name, "--json").get("text") or ""
    except MarspotError as e:
        say(f"{name}: its screen cannot be read ({e.code}: {e})")
        return ""


def lacks(row, below=EXTEND_BELOW, by=EXTEND_BY):
    """the minutes to extend the helper's budget by, 0 for none; None while it is not known (a helper starting)"""
    left, ran = row.get("budget_left_s"), row.get("running_s")
    if not isinstance(left, int) or not isinstance(ran, int):
        return None
    return 0 if left >= below else max(0, min(by, LONGEST - -(-(ran + left) // 60)))


def extend(row, below=EXTEND_BELOW, by=EXTEND_BY):
    """whether the helper's budget needed no change or was extended; None while it is not known"""
    if not (minutes := lacks(row, below, by)):
        return None if minutes is None else True
    try:
        marspot("helper", "extend", row["name"], "--minutes", str(minutes), "--json")
    except MarspotError as e:
        say(f"{row['name']} has {row['budget_left_s'] // 60} min left and could not be extended ({e.code}: {e})")
        return False
    say(f"{row['name']}: budget extended by {minutes} min")
    return True


def remark(row, answered):
    """whether it was said that a helper marspot reports running looks finished; `wait` goes on waiting all the same"""
    quiet = row.get("quiet_s")
    if looks_done := isinstance(quiet, int) and quiet > QUIET and answered():
        say(f"{row['name']} has a result file and no output for {quiet // 60} min, but marspot still reports it running: look "
            "at its pane. Still waiting")
    return looks_done


def undelivered(row):
    return lacks(row) is None and row.get("state") == "starting"


def moves(row, idle, extending, answered, caller):
    """whether there is more to do about a helper in this row (None: not in the list) than to go on waiting"""
    if row is None or caller.gone() and (lacks(row) is not None or caller.outstayed(undelivered(row))):
        return True
    if row.get("state") == "stopped":
        return idle >= PATIENCE or answered() or prompt_on(read_screen(row["name"])) is not None
    return bool(extending and lacks(row))


def poll(helper, interval, result, ended, caller, seat):
    """wait until the helper has finished or is gone: (state, its last row, screen), state being done | silent | gone |
    prompt | unreachable, or ended when its end is on record, or left when the caller is gone and the helper still at
    work, or undelivered when its budget stayed unknown too long for that. A closed row is laid over the last one before
    it, which has what the helper ran on. `result` gives the bytes of its result, None without one; `seat` tells the
    waits that follow this one that it goes on, and keeps the state the helper was seen in, with the sha256 of the result
    it had stopped with.

    An answer another wait got is up to an interval old, and the helper may have gone on since: it only ever lets this
    wait go on waiting. Whatever ends the wait or changes something is decided on an answer this wait asked for just
    now, and the result file and the screen are read after that answer"""
    row, idle, deaf, extending, remarked, shared, doubt = None, 0, 0, True, False, SharedList(), False
    fresh, answered = False, lambda: result() is not None
    turn = SLOWEST / max(interval, SLOWEST)  # looks closer together than --interval use up no more patience
    while True:
        if ended():
            return "ended", row, None
        every = pace(interval, row)
        seat.beat(every)
        try:
            present, closed = map(by_id, shared.look(every, fresh=fresh, doubt=doubt))
        except MarspotError as e:
            deaf, fresh = deaf + turn, False
            doubt = e.code in ("not_installed", "timeout") or deaf >= PATIENCE
            if doubt and shared.asked:
                say(f"marspot does not answer ({e.code}): {e}")
                return "unreachable", row, None
            if not doubt:  # else ask at once: a refusal another wait got is no reason to end
                shared.rest(every)
            continue
        doubt, question, seen = False, None, present.get(helper["id"])
        row = seen or row
        if seen:
            seat.saw(seen.get("state"), shared.at)
        if not shared.asked:
            if not (fresh := moves(seen, idle + turn, extending, answered, caller)):
                stopped = row.get("state") == "stopped"
                deaf, idle = 0, idle + turn if stopped else 0
                remarked = remarked or not stopped and remark(row, answered)
                shared.rest(pace(interval, row))
            continue
        deaf, fresh = 0, False
        if seen is None:
            return "gone", {**(row or {}), **closed.get(helper["id"], {})}, None
        if row.get("state") == "stopped":
            screen = read_screen(row["name"])
            if question := prompt_on(screen):
                if not caller.gone():
                    return "prompt", row, question
            elif (content := result()) is not None:
                if screen:  # one that cannot be read may have a question on it
                    seat.saw("stopped", shared.at, hashlib.sha256(content).hexdigest())
                return "done", row, None
            else:
                idle += turn
                if idle >= PATIENCE:
                    return "silent", row, screen
        else:
            idle = 0
            extending = extending and extend(row) is not False
            remarked = remarked or remark(row, answered)
        # nobody extends the budget from here on, and marspot closes a helper whose budget has run out
        if caller.gone():
            if extend(row, LONGEST * 60, LONGEST):
                return "prompt" if question else "left", row, question
            if caller.outstayed(undelivered(row)):
                return "undelivered", row, None
        shared.rest(pace(interval, row))


def follow(seat, ident, interval, ended, caller):
    """leave the questions to the wait that has the dispatch's seat until its end is on record (ended), this wait's
    caller is gone (left), or that wait has ended or not moved for two of its intervals: None, this wait asks from here
    on"""
    if seat.take():
        return None
    say(f"pid {seat.holder()} already waits for {ident}: this wait asks marspot nothing, takes the result when that one has "
        "recorded it, and goes on in its place if it ends without or stands still")
    while not ended():
        if seat.take():
            say(f"the other wait for {ident} ended without a result: this one asks marspot now")
            return None
        if seat.still():
            say(f"pid {seat.holder()} has not looked after {ident} for two intervals: this wait asks marspot too")
            return None
        if caller.gone():
            return "left"
        time.sleep(min(interval, FOLLOW))
    return "ended"
