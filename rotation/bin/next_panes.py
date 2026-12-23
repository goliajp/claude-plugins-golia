"""What marspot and the session registry say about panes, for `hardev next` and `hardev watch pass`: which helper is
the registered manager, whether it is still there, and what a pane is doing.

One snapshot is read per pass and shared by every lane (ROTATION_WATCH_SNAPSHOT names the file). It holds
  helpers   `marspot-peer helper list --all --json`
  panes     `marspot-peer pane list --json`: names and families; from a marspot that answers them, also activity,
            idle_s, typed_s and quota. A missing key means the marspot is older; a null value means not known
  words     the busy / idle / shell / no inbox column of `marspot-peer list`, by full pane name
  sessions  <config>/sessions/<pid>.json of the processes that run: Claude Code writes one for itself, marspot one for
            each codex thread; its sessionId is what `hardev manager start` records

A state is idle, background (the turn is over, work it started still runs), busy, asking or unknown. Nothing that
cannot be read is idle."""
import json
import os
import re
import subprocess
import time

from helper_lib import MarspotError, marspot
from proc_lib import process_started
from session_lib import _registered
from tables_lib import marspot_peer

SAME_START = 60  # seconds between a helper's launch and the start its first agent process registered
HANDOVER_GRACE = 900  # seconds a launched manager may take to register


def clock():
    return int(os.environ.get("ROTATION_NOW") or time.time())


def pane_words(text):
    """{full pane name: word} from the lines of `marspot-peer list`: `name  ·  family  ·  word  ·  …`, with the full
    name in parentheses at the end where the first column lacks its #code"""
    words = {}
    for line in text.splitlines():
        cells = [c.strip() for c in line.split("  ·  ")]
        if len(cells) < 3 or not line.startswith("  "):
            continue
        tail = re.search(r"\(([^()\s]+#\d+)\)$", line)
        name = cells[0] if "#" in cells[0] else tail[1] if tail else None
        if name:
            words[name] = cells[2]
    return words


def sessions():
    """the registry's entries whose process still runs"""
    try:
        entries = _registered()
    except (OSError, ValueError):
        return []
    live = []
    for e in entries:
        started = process_started(e["pid"])
        if started is not None and started <= e["startedAt"] / 1000 + 60:
            live.append({k: e.get(k) for k in ("sessionId", "cwd", "startedAt", "status", "statusUpdatedAt", "name", "marspotAgent")})
    return live


def snapshot():
    panes = None
    for extra in (["--quota"], []):  # an older marspot-peer refuses the option before it asks anything
        try:
            panes = marspot("pane", "list", "--json", *extra).get("panes")
            break
        except MarspotError as e:
            if not extra:
                raise
            failed = e
            if failed.code not in ("no_answer", "unsupported", "bad_request"):
                raise
    if not isinstance(panes, list):
        raise MarspotError("no_answer", "the pane list has no `panes`")
    helpers = marspot("helper", "list", "--all", "--json").get("helpers")
    if not isinstance(helpers, list):
        raise MarspotError("no_answer", "the helper list has no `helpers`")
    text = subprocess.run([marspot_peer() or "marspot-peer", "list"], capture_output=True, text=True, timeout=60).stdout
    return {"at": clock(), "helpers": helpers, "panes": panes, "words": pane_words(text), "sessions": sessions()}


def load_snapshot():
    path = os.environ.get("ROTATION_WATCH_SNAPSHOT")
    if not path:
        return snapshot()
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def raw_id(session):
    return session.removeprefix("codex:") if session else None


class Panes:
    def __init__(self, snap):
        self.snap = snap
        self.helpers = [r for r in snap["helpers"] if isinstance(r, dict) and r.get("name")]
        self.alive = [r for r in self.helpers if r.get("agent_alive") is True and r.get("liveness") != "exited"]
        self.panes = {p["name"]: p for p in snap["panes"] if isinstance(p, dict) and p.get("name")}
        self.sessions = {e["sessionId"]: e for e in snap["sessions"] if e.get("sessionId")}

    def helper(self, name):
        return next((r for r in self.alive if r["name"] == name), None)

    def by_id(self, ident):
        return next((r for r in self.helpers if str(r.get("id")) == str(ident)), None)

    def exists(self, name):
        return name in self.panes or name in self.snap["words"] or self.helper(name) is not None

    def session_of(self, row):
        """the registry entry of a helper: by its thread id, else the one process that started as it was launched"""
        if row.get("thread_id"):
            return self.sessions.get(row["thread_id"])
        at = (row.get("launched") or {}).get("at_ms")
        near = [e for e in self.sessions.values() if at and 0 <= e["startedAt"] - at < SAME_START * 1000
                and self.basename(row) == os.path.basename(e.get("cwd") or "")]
        return near[0] if len(near) == 1 else None

    def holds(self, name, ident):
        """whether the session `ident` is the one in pane `name`: True, False, or None when nothing says so"""
        for r in self.alive:
            if ident in (r.get("thread_id"), (self.session_of(r) or {}).get("sessionId")):
                return r["name"] == name
        entry = self.sessions.get(ident) or {}
        if entry.get("marspotAgent"):  # marspot registers a codex thread under its pane's name, the code left out where it is the only one
            return entry.get("name") in (name, name.rpartition("#")[0]) or None
        return None

    def beside(self, project, owner):
        """the other panes a person opened in the project with an agent in them"""
        inside = lambda d: isinstance(d, str) and (os.path.realpath(d) + "/").startswith(project + "/")  # noqa: E731
        return [p for p in self.panes.values() if p["name"] != owner and not p.get("shadow") and p.get("agent") and inside(p.get("cwd"))]

    def entry_of(self, name):
        """the registry entry of the session in a pane that is no helper: a codex thread's by the pane's name, another's
        when it is the only one left in the pane's directory. {} when that cannot be told"""
        pane = self.panes.get(name) or {}
        helpers = {(self.session_of(r) or {}).get("sessionId") for r in self.alive}
        rest = [e for ident, e in self.sessions.items() if ident not in helpers]
        if pane.get("agent") == "codex":
            mine = [e for e in rest if e.get("marspotAgent") == "codex" and e.get("name") in (name, name.rpartition("#")[0])]
        elif pane.get("agent") and pane.get("cwd"):
            mine = [e for e in rest if not e.get("marspotAgent") and e.get("cwd") and os.path.realpath(e["cwd"]) == os.path.realpath(pane["cwd"])]
        else:
            return {}
        return mine[0] if len(mine) == 1 else {}

    @staticmethod
    def basename(row):
        return row["name"].rpartition("#")[0]

    def state(self, name):
        """{state, since, exact}: since is the epoch second the state is known to last from, None when only watching
        it can tell"""
        row, pane = self.helper(name), self.panes.get(name) or {}
        if "activity" in pane:
            word, idle_s = pane["activity"], pane.get("idle_s")
            if word == "busy" and row and row.get("liveness") == "waiting_background":
                return self.reading("background", self.written(row))
            if word not in ("idle", "busy", "asking"):
                return self.reading("unknown")
            return self.reading(word, self.snap["at"] - idle_s if word == "idle" and isinstance(idle_s, int) else None)
        if row:
            return self.helper_state(row)
        words = {"idle": "idle", "busy": "busy", "shell": "background", "waiting": "asking"}
        word, entry = words.get(self.snap["words"].get(name), "unknown"), self.entry_of(name)
        noted = words.get(entry.get("status"))
        if pane.get("state") == "busy:tool_awaiting_approval" or "asking" in (word, noted):
            return self.reading("asking")
        if noted == "busy" and word != "unknown":
            return self.reading("busy")
        # between two passes a short exchange goes unseen; the registry has when the status last changed
        return self.reading(word, (entry.get("statusUpdatedAt") or 0) // 1000 or None if noted == word else None)

    def helper_state(self, row):
        live, entry = row.get("liveness"), self.session_of(row) or {}
        since = (entry.get("statusUpdatedAt") or 0) // 1000 or None
        if live == "asking":
            return self.reading("asking")
        if row.get("agent") == "codex":
            # marspot judges a codex helper by its screen, which redraws while nothing runs; the thread's own status is
            # in the registry
            if entry.get("status") in ("idle", "busy"):
                return self.reading(entry["status"], since if entry["status"] == "idle" else None)
            return self.reading("idle" if live == "idle" else "unknown")
        if live == "working" or entry.get("status") == "busy":
            return self.reading("busy")
        written = self.written(row)
        # without its conversation marspot falls back on the screen: that idle says nothing
        if live not in ("idle", "waiting_background") or row.get("agent") == "claude" and written is None:
            return self.reading("unknown")
        return self.reading("idle" if live == "idle" else "background", written)

    @staticmethod
    def written(row):
        ms = row.get("transcript_written_ms")
        return ms // 1000 if isinstance(ms, int) else None

    @staticmethod
    def reading(state, since=None):
        return {"state": state, "since": since}


def named_for_lane(row, project, lane, lanes):
    """whether a helper carries the name a manager of this lane is started under: <project>-hardev-manager…, with the
    lane's name next for a lane other than the first; the first lane's excludes every other lane's"""
    stem = f"{project}-hardev-manager"
    names = [n for n in (row.get("label"), row.get("name")) if isinstance(n, str)]
    is_of = lambda n, s: n == s or n.startswith(s + "-") or n.startswith(s + "#")  # noqa: E731
    if lane:
        return any(is_of(n, f"{stem}-{lane}") for n in names)
    return any(is_of(n, stem) and not any(is_of(n, f"{stem}-{x}") for x in lanes if x) for n in names)


def looks_like_manager(row, project):
    """a live helper of this project whose name or task speaks of a manager: too little to say whose"""
    mine = Panes.basename(row) == project or project in (row.get("task") or "")
    return mine and bool(re.search(r"manager|经理|manage:", f"{row.get('label')} {row.get('task')}", re.I))


def handed_over(row, panes, left):
    """whether a helper is one that handed over: it was up before the stop at `left`, marspot has it stopped, and
    nothing goes on in its pane, which stays open until its budget ends"""
    return row.get("state") == "stopped" and launched_at(row) <= left and panes.helper_state(row)["state"] not in ("busy", "asking")


def launched_at(row):
    return ((row.get("launched") or {}).get("at_ms") or 0) // 1000


def find_manager(panes, reg, session, started, now, left=None):
    """where the lane's manager is: {where, pane, how}. where is here, owner (the owner's pane manages the lane itself),
    registering (a new manager is up and has not registered yet), unclear (something that may be it runs) or gone.
    `reg` is the lane's row of the watch list, `started` when the last manager registered, `left` when it handed the lane
    over: its helper and its session are then no manager any more"""
    owner, explicit, ident = reg.get("owner"), reg.get("manager"), raw_id(session)
    found = lambda where, row=None, how=None: {"where": where, "pane": row["name"] if row else None, "how": how}  # noqa: E731
    gone = [r for r in panes.alive if left is not None and handed_over(r, panes, left)]
    alive = [r for r in panes.alive if r not in gone]
    fresh = []
    for r in alive:
        named = r["name"] == explicit or r.get("label") == explicit if explicit else \
            r.get("parent") == owner and named_for_lane(r, reg["name"], reg["lane"], reg["lanes"])
        if ident and r.get("thread_id") == ident:
            return found("here", r, "thread")
        if named:
            fresh.append(r)
    entry = panes.sessions.get(ident) if ident else None
    # without a thread id and a start of its own, a helper that handed over may be the one the session runs in
    if any(ident in (r.get("thread_id"), (panes.session_of(r) or {}).get("sessionId"))
           or not r.get("thread_id") and not panes.session_of(r) for r in gone):
        entry = None
    unnamed = [r for r in alive if not r.get("thread_id")]
    if entry:
        for r in unnamed:
            if (panes.session_of(r) or {}).get("sessionId") == ident:
                return found("here", r, "process start")
    launched = launched_at
    # a row with another thread id is another conversation, except the next manager before it registers
    earlier = [r for r in fresh if session and not r.get("thread_id") and launched(r) <= started]
    if len(earlier) == 1:
        return found("here", earlier[0], "name")
    later = [r for r in fresh if not session or launched(r) > started]
    if any(now - launched(r) < HANDOVER_GRACE for r in later):
        return found("registering", max(later, key=launched), "name")
    if entry:
        maybe = [r for r in unnamed if panes.basename(r) == reg["name"] and not panes.session_of(r)]
        # nothing says in which pane it runs: the owner's only when it is the one pane it can be
        beside = [] if owner == explicit or panes.holds(owner, ident) else panes.beside(reg["project"], owner)
        if beside:
            return found("unclear", beside[0])
        if not maybe and not earlier and panes.exists(owner):
            return {"where": "owner", "pane": owner, "how": "the session runs, is no helper, and no other pane of the project has an agent"}
        return found("unclear", (maybe or [None])[0])
    if fresh:
        return found("unclear", fresh[0])
    others = [r for r in alive if looks_like_manager(r, reg["name"]) and r["name"] != owner
              and not other_lanes_manager(r, reg)]
    if any(now - launched(r) < HANDOVER_GRACE for r in others):
        return found("registering", max(others, key=launched), "its task speaks of a manager")
    return found("unclear", others[0]) if others else found("gone")


def other_lanes_manager(row, reg):
    return any(named_for_lane(row, reg["name"], x, reg["lanes"]) for x in ["", *reg["lanes"]] if x != reg["lane"]) \
        or row["name"] in reg.get("otherManagers", ())
