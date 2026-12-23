"""One pass of the watch outside sessions: judge every lane on the watch list (`hardev next`), and remind the pane
whose move it is once it has been idle. launchd starts it every five minutes; it calls no model and keeps nothing
running.

The same situation (one fingerprint) is reminded of when the pane has been idle for 10 minutes, 30 minutes after that
and 60 minutes after that; still the same 10 minutes later, it is reported to the pane `report-to` names, once, and
left. Six reminders with no round started or ended and no commit on the lane are reported too, however the fingerprint
moved. At most 4 reminders an hour and 12 a day for a lane, and 6 an hour for a pane. A failed send waits for the next
pass.

usage: hardev watch pass [--dry-run]     --dry-run prints what the next pass would do, and sends and writes nothing
exit: 0 · 1 marspot does not answer, or a lane could not be judged · 2 usage
"""
import collections
import contextlib
import json
import os
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from helper_lib import MarspotError  # noqa: E402
from next_panes import Panes, snapshot  # noqa: E402
from nudge_send import nudge_text, report_text, send  # noqa: E402
import nudge_store  # noqa: E402
from nudge_store import clock, load, locked, pause_of, read_watch  # noqa: E402

BIN = os.path.dirname(os.path.abspath(__file__))
IDLE = 600
BACKGROUND = 1800  # an idle turn whose own background work still runs is usually woken by that work
STEPS = (0, 1800, 3600)  # after the reminder before
PER_LANE, PER_DAY, PER_PANE, HOUR, DAY = 4, 12, 6, 3600, 86400
NO_PROGRESS = 6
COUNTED = ("stuck", "no-progress", "send-failed", "not-judged", "stop-unclear", "pane-asking", "day-limit")  # reports with a counter of their own
UNKNOWN = 3600
ASKING = 1800
UNTYPED = 1800
UNCLEAR = 240  # a new manager is usually up within two minutes: the second pass that cannot tell it says so
GAP = 900  # an observation older than this does not continue
FAILED = 3


def key_of(row):
    return f"{row['project']}|{row['lane']}"


def judged(row, snap_path):
    """the answer of `hardev next` for one lane, or None and why. Each lane is read in its own environment"""
    keep = {k: v for k, v in os.environ.items() if not k.startswith(("ROTATION_", "HARDEV_"))
            or k in ("ROTATION_NOW", "ROTATION_WATCH_DIR", "ROTATION_CLAUDE_CONFIG_DIRS")}
    env = {**keep, "ROTATION_PROJECT_DIR": row["project"], "ROTATION_LANE": row["lane"], "ROTATION_WATCH_SNAPSHOT": snap_path}
    try:
        done = subprocess.run(["bash", os.path.join(BIN, "next.sh"), "--json"], env=env, cwd=row["project"],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=240)
        return json.loads(done.stdout.strip().splitlines()[-1]), None
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except (OSError, ValueError, IndexError) as e:
        detail = done.stderr.strip()[-300:] if isinstance(e, (ValueError, IndexError)) else str(e)
        return None, detail or "no answer"


class Pass:
    def __init__(self, dry):
        self.now, self.dry = clock(), dry
        self.state = {"lanes": {}, "panes": {}, "reports": [], **load("state.json", {})}
        self.due = collections.OrderedDict()  # pane → the lanes it is reminded of
        self.failed = 0

    def log(self, **line):
        if self.dry:
            print(json.dumps(line, ensure_ascii=False))
        else:
            nudge_store.log(**line)

    def save(self):
        if not self.dry:
            nudge_store.save("state.json", self.state)

    # ── what each pane does ──
    def observe(self, names):
        old = self.state["panes"]
        for name in names:
            seen, was = self.panes.state(name), old.get(name) or {}
            same = was.get("state") == seen["state"] and self.now - was.get("at", 0) <= GAP
            row = {**was, "state": seen["state"], "at": self.now, "passes": was.get("passes", 0) + 1 if same else 1,
                   "since": was["since"] if same else self.now, "known": seen["since"]}
            pane = self.panes.panes.get(name) or {}
            untyped = "typed_s" in pane and pane["typed_s"] is None
            row["untypedSince"] = (was.get("untypedSince") or self.now) if untyped else None
            old[name] = row
        for name in [n for n, p in old.items() if self.now - p["at"] > 86400]:
            del old[name]

    def idle_for(self, name):
        p = self.state["panes"][name]
        return self.now - (p["known"] if p["known"] is not None else p["since"])

    def held(self, name, actor, entry):
        """why this pane is not reminded now, else None"""
        p, pane = self.state["panes"][name], self.panes.panes.get(name) or {}
        if p["state"] == "unknown" and self.now - p["since"] >= UNKNOWN:
            self.report(entry, "pane-unknown", name)
        if p["state"] == "asking" and self.now - p["since"] >= ASKING and entry.get("askingTold") != p["since"]:
            entry["askingTold"] = p["since"]
            entry["reported"] = [c for c in entry["reported"] if c != "pane-asking"]
            self.report(entry, "pane-asking", name)
        if p["state"] not in ("idle", "background"):
            return p["state"]
        if p["state"] == "background" and (self.idle_for(name) < BACKGROUND or self.now - entry["since"] < IDLE):
            return "background"
        if self.idle_for(name) < IDLE:
            return "idle-short"
        if self.panes.helper(name) is None:
            # a pane somebody may be typing in
            if p["passes"] < 2:
                return "seen-once"
            typed = pane.get("typed_s")
            if isinstance(typed, int) and typed < IDLE:
                return "typing"
            if p["untypedSince"] and self.now - p["untypedSince"] < UNTYPED:
                return "typing-unknown"
        if (pane.get("quota") or {}).get("has") is False:
            self.report(entry, "no-quota", name)
            return "no-quota"
        return None

    # ── what each lane gets ──
    def entry_for(self, row, found):
        lanes, key = self.state["lanes"], key_of(row)
        mode = "send" if row["send"] else "record"
        e = lanes.get(key) or {}
        if e.get("mode") != mode:
            e = {"mode": mode, "day": [], "errors": 0}
        if e.get("progress") != found["progress"]:
            e.update(progress=found["progress"], sinceProgress=0, noProgressReported=False)
        if "reported" not in e or e["fingerprint"] != found["fingerprint"]:
            e.update(fingerprint=found["fingerprint"], since=self.now, sends=[], reported=[], failures=0)
        e.update(project=row["project"], lane=row["lane"])
        lanes[key] = e
        return e

    def report(self, entry, code, pane=None, **more):
        """once per fingerprint; a state the lane is in (all but COUNTED) once until it has been away for an hour, since
        the fingerprint of a lane that is at work moves with every event"""
        last = entry.setdefault("seen", {})
        seen, last[code] = last.get(code), self.now
        if code in entry["reported"] or code not in COUNTED and seen and self.now - seen < HOUR:
            return
        entry["reported"].append(code)
        item = {"project": entry["project"], "lane": entry["lane"], "case": code, "pane": pane, "at": self.now, **more}
        self.log(what="report" if entry["mode"] == "send" and not self.dry else "would-report", **item)
        if entry["mode"] == "send":
            self.state["reports"].append(item)

    def lasts(self, e):
        """whether nobody could tell the manager for UNCLEAR seconds, in passes that follow one another"""
        was = e.get("unclear") or {}
        e["unclear"] = {"since": was["since"] if self.now - was.get("at", 0) <= GAP else self.now, "at": self.now}
        return self.now - e["unclear"]["since"] >= UNCLEAR

    def tell_parent(self, row, helper):
        """a helper that waits for something over (next_waits): told once for each time it fell silent, to the session
        that launched it, or with the other reports when that session has no pane any more"""
        told = self.state.setdefault("waiters", {})
        if told.get(helper["pane"]) == helper["written"]:
            return
        item = {"project": row["project"], "lane": row["lane"], "case": "helper-waits", "pane": helper["pane"], "at": self.now}
        parent = helper["parent"] if helper["parent"] and self.panes.exists(helper["parent"]) else None
        real = row["send"] and not self.dry
        result = send(parent, report_text([item])) if real and parent else {}
        if result.get("state") in ("refused", "failed"):
            self.log(what="report-failed", to=parent, **item, **result)
            return
        told[helper["pane"]] = helper["written"]
        self.log(what="report" if real else "would-report", to=parent, **item, **result)
        if real and not parent:
            self.state["reports"].append(item)

    def lane(self, row, snap_path):
        found, why = judged(row, snap_path)
        if found is None:
            self.failed += 1
            e = self.state["lanes"].get(key_of(row)) or self.entry_for(row, {"progress": None, "fingerprint": None})
            e["errors"] = e.get("errors", 0) + 1
            self.log(what="not-judged", project=row["project"], lane=row["lane"], why=why)
            if e["errors"] == FAILED:
                self.report(e, "not-judged")
            return
        if was := self.state["lanes"].get(key_of(row)):
            was.update(errors=0, reported=[c for c in was["reported"] if c != "not-judged"])
            if found["code"] != "manager-unclear":
                was.pop("unclear", None)
        for helper in found["waits"]:
            self.tell_parent(row, helper)
        if found["actor"] == "none":
            return
        e = self.entry_for(row, found)
        if found["code"] == "manager-unclear" and not self.lasts(e):
            return
        if found["actor"] == "devops":
            self.report(e, found["code"], (found["manager"] or {}).get("pane"))
            return
        pane, sends = found["pane"], e["sends"]
        self.observe([p for p in [pane] if self.state["panes"].get(p, {}).get("at") != self.now])
        if len(sends) >= len(STEPS):
            if self.now - sends[-1] >= IDLE:
                self.report(e, "stuck", pane)
            return
        if e["sinceProgress"] >= NO_PROGRESS:
            if not e["noProgressReported"]:
                self.report(e, "no-progress", pane)
                e["noProgressReported"] = True
            return
        if sends and self.now - sends[-1] < STEPS[len(sends)] or self.held(pane, found["actor"], e):
            return
        e["day"] = [t for t in e.get("day", e.get("hour", [])) if self.now - t < DAY]
        if len(e["day"]) >= PER_DAY:
            if self.now - e.get("dayTold", 0) >= DAY:
                e["dayTold"] = self.now
                self.report(e, "day-limit", pane)
            return
        if sum(self.now - t < HOUR for t in e["day"]) >= PER_LANE:
            self.report(e, "lane-limit", pane)
            return
        self.due.setdefault(pane, []).append((row, found, e))

    # ── what goes out ──
    def remind(self, pane, lanes):
        seen = self.state["panes"][pane]
        with locked("lanes.lock"):  # a pause that returned is in force: read the list again, and hold it while sending
            watch = {key_of(r): r for r in read_watch()["lanes"]}
            lanes = [x for x in lanes if (r := watch.get(key_of(x[0]))) and not pause_of(r, self.now) and r["send"] == x[0]["send"]]
            for mode in ("send", "record"):
                some = [x for x in lanes if x[2]["mode"] == mode]
                if not some:
                    continue
                hours = "sends" if mode == "send" else "recorded"  # recording never uses up what may be sent
                recent = [t for t in seen.get(hours, []) if self.now - t < HOUR]
                if len(recent) >= PER_PANE:
                    for _, _, e in some:
                        self.report(e, "pane-limit", pane)
                    continue
                text = nudge_text(pane, [(r, len(e["sends"]) + 1) for r, _, e in some])
                real = mode == "send" and not self.dry
                result = send(pane, text) if real else {"state": "recorded"}
                sent = result["state"] not in ("refused", "failed")
                if sent:
                    seen[hours] = recent + [self.now]
                for row, found, e in some:
                    self.log(what="reminder" if real else "would-remind", project=row["project"], lane=row["lane"], pane=pane,
                        actor=found["actor"], action=found["code"], n=len(e["sends"]) + 1, idle=self.idle_for(pane),
                        fingerprint=found["fingerprint"], **result)
                    self.count(e, pane, sent)
                self.save()

    def count(self, e, pane, sent):
        if not sent:
            e["failures"] += 1
            if e["failures"] < FAILED:
                return
            self.report(e, "send-failed", pane)
        # the third failure in a row uses the reminder up, so that the next try waits its time
        e["failures"] = 0
        e["sends"].append(self.now)
        e["day"].append(self.now)
        e["sinceProgress"] += 1

    def waits(self, watch):
        """a wait declared with an end is told once"""
        for row in watch["lanes"]:
            held = pause_of(row, self.now)
            if held and held["until"] and row["send"] and not self.dry and held["at"] != self.state.setdefault("waits", {}).get(key_of(row)):
                self.state["waits"][key_of(row)] = held["at"]
                item = {"project": row["project"], "lane": row["lane"], "case": "waiting", "pane": None, "at": self.now,
                        "until": held["until"], "for": held["for"]}
                self.log(what="report", **item)
                self.state["reports"].append(item)

    def deliver_reports(self, target):
        queue = self.state["reports"]
        recent = [t for t in self.state.get("reportsSent", []) if self.now - t < HOUR]
        if not queue or not target or self.dry or len(recent) >= PER_PANE:
            return
        result = send(target, report_text(queue))
        self.log(what="report-sent", pane=target, cases=len(queue), **result)
        if result["state"] not in ("refused", "failed"):
            self.state["reports"], self.state["reportsSent"] = [], recent + [self.now]

    def run(self):
        watch = read_watch()
        with tempfile.TemporaryDirectory() as temp:
            snap, snap_path = snapshot(), os.path.join(temp, "snapshot.json")
            with open(snap_path, "w", encoding="utf-8") as f:
                json.dump(snap, f)
            self.panes = Panes(snap)
            rows = [r for r in watch["lanes"] if not pause_of(r, self.now)]
            self.observe({r["owner"] for r in rows})
            for row in rows:
                self.lane(row, snap_path)
        for pane, lanes in self.due.items():
            self.remind(pane, lanes)
        self.waits(watch)
        self.deliver_reports(watch["reportTo"])
        waiters = self.state.get("waiters", {})
        for name in [n for n in waiters if not self.panes.exists(n)]:
            del waiters[name]
        gone = set(self.state["lanes"]) - {key_of(r) for r in watch["lanes"]}
        for key in gone:
            del self.state["lanes"][key]
        self.save()
        return f"{len(rows)} lanes, {self.failed} not judged, {sum(map(len, self.due.values()))} due"


def main(argv):
    if argv not in ([], ["--dry-run"]):
        print(f"usage: {__doc__.split('usage: ')[1].rstrip()}", file=sys.stderr)
        return 2
    dry = bool(argv)
    # a dry run that held the lock would make the pass launchd starts leave
    with contextlib.nullcontext(True) if dry else locked("pass.lock", wait=False) as mine:
        if not mine:
            print("watch pass: another pass runs")
            return 0
        this = Pass(dry)
        try:
            result = this.run()
        except (MarspotError, subprocess.TimeoutExpired) as e:
            result, this.failed = f"marspot does not answer: {e}", 1
            this.log(what="no-marspot", why=str(e)[:300])
        if not dry:
            nudge_store.save("last-pass", {"ts": clock(), "result": result})
    print(f"watch pass: {result}")
    return 1 if this.failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
