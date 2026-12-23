"""The watch list and the files of the watch outside sessions. Nothing here is written into a project.

$ROTATION_WATCH_DIR, else ~/.local/state/rotation-kernel/watch/:
  lanes.json   the lanes watched, their owner's pane, the pane reports go to, and the pauses (this file's commands)
  state.json   what each lane and each pane was last seen as, and the reminders counted (nudge_pass.py)
  log.jsonl    one line per reminder, report and failed send
  last-pass    when the last pass ended, and how it went

usage: hardev --project DIR [--lane L] watch add --owner PANE [--manager PANE] [--send]
       hardev --project DIR [--lane L] watch rm | resume
       hardev --project DIR [--lane L] watch pause [--until ISO|+SECONDS|EPOCH] [--for quota|reservation|other]
       hardev watch list [--json]
       hardev watch report-to PANE
"""
import contextlib
import datetime
import fcntl
import json
import os
import shlex
import sys
import time

WAITS = {"quota": 43200, "reservation": 43200, "other": 7200}  # seconds a declared wait may reach


def clock():
    return int(os.environ.get("ROTATION_NOW") or time.time())


def directory():
    return os.environ.get("ROTATION_WATCH_DIR") or os.path.expanduser("~/.local/state/rotation-kernel/watch")


def path(name):
    return os.path.join(directory(), name)


def load(name, empty):
    """the file's object, `empty` when there is none. A damaged one ends the command: nothing is judged or counted on
    a guess, and nothing is written over it"""
    try:
        with open(path(name), encoding="utf-8") as f:
            value = json.load(f)
    except FileNotFoundError:
        return empty
    except ValueError as e:
        sys.exit(f"watch: {path(name)} is damaged: {e}")
    if not isinstance(value, dict) or set(empty or ()) - set(value):
        sys.exit(f"watch: {path(name)} is damaged: it does not hold what the watch writes there")
    return value


def save(name, value):
    os.makedirs(directory(), exist_ok=True)
    temp = path(f".{name}.{os.getpid()}")
    with open(temp, "w", encoding="utf-8") as f:
        json.dump(value, f, ensure_ascii=False, indent=1)
        f.write("\n")
    os.replace(temp, path(name))


@contextlib.contextmanager
def locked(name, wait=True):
    """yields whether the lock was taken"""
    os.makedirs(directory(), exist_ok=True)
    with open(path(name), "a", encoding="utf-8") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        yield True


def read_watch():
    return load("lanes.json", {"reportTo": None, "lanes": []})


def find(watch, project, lane):
    project = os.path.realpath(project)
    return next((r for r in watch["lanes"] if os.path.realpath(r["project"]) == project and r["lane"] == lane), None)


def row_for(watch, project, lane, lanes, over):
    """the lane's row with what judging it needs of its project, None when it is not watched and no owner is given"""
    row = find(watch, project, lane)
    if row is None and "owner" not in over:
        return None
    row = {"project": os.path.realpath(project), "lane": lane, "manager": None, **(row or {}), **over}
    others = [r["manager"] for r in watch["lanes"] if r.get("manager") and r["project"] == row["project"] and r["lane"] != lane]
    return {**row, "name": os.path.basename(row["project"]), "lanes": lanes, "otherManagers": others}


def pause_of(row, now):
    """the pause in force, else None"""
    pause = row.get("paused")
    return pause if pause and (pause["until"] is None or pause["until"] > now) else None


def hardev_path():
    """this kernel's own hardev: the release that runs, so it must stay installed as long as its reminders are read"""
    return os.environ.get("ROTATION_WATCH_HARDEV") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "hardev")


def command(project, lane, *words):
    """a call that reaches this kernel and this watch list from any directory and any session"""
    own = os.environ.get("ROTATION_WATCH_DIR")
    return (f"ROTATION_WATCH_DIR={shlex.quote(own)} " if own else "") + shlex.join([hardev_path(), "--project", project, *(["--lane", lane] if lane else []), *words])


def parse_until(text, now):
    if text.startswith("+") and text[1:].isdigit():
        return now + int(text[1:])
    if text.isdigit():
        return int(text)
    at = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    return int((at if at.tzinfo else at.astimezone()).timestamp())


def log(**line):
    os.makedirs(directory(), exist_ok=True)
    now = clock()
    at = datetime.datetime.fromtimestamp(now, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(path("log.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps({"at": at, "ts": now, **line}, ensure_ascii=False) + "\n")


class Usage(Exception):
    pass


def options(argv, valued, flags=()):
    out = {}
    while argv:
        name = argv[0].removeprefix("--")
        if argv[0] == "--" + name and name in flags:
            out[name], argv = True, argv[1:]
        elif argv[0] == "--" + name and name in valued and len(argv) > 1 and argv[1]:
            out[name], argv = argv[1], argv[2:]
        else:
            raise Usage(f"unexpected argument '{argv[0]}'")
    return out


def add(watch, project, lane, argv):
    opt = options(argv, ("owner", "manager"), ("send",))
    row = find(watch, project, lane)
    if "owner" not in opt:
        raise Usage("add needs --owner PANE")
    conf = os.path.join(project, ".claude", *(["rotation-lanes", lane] if lane else ["rotation"]), "rotation.conf")
    if not os.path.isfile(conf):
        raise Usage(f"no such lane: {conf} is missing")
    new = {"project": os.path.realpath(project), "lane": lane, "owner": opt["owner"], "manager": opt.get("manager"),
           "send": "send" in opt, "paused": (row or {}).get("paused")}
    watch["lanes"] = [r for r in watch["lanes"] if r is not row] + [new]
    return f"watching {label(new)} owner={new['owner']} " + ("reminders are sent" if new["send"] else "reminders are only recorded")


def pause(row, argv):
    opt, now = options(argv, ("until", "for")), clock()
    why = opt.get("for", "other")
    if why not in WAITS:
        raise Usage("--for takes quota, reservation or other")
    until = None
    if "until" in opt:
        try:
            until = parse_until(opt["until"], now)
        except ValueError:
            raise Usage(f"--until '{opt['until']}' is not an ISO 8601 time, +seconds or an epoch") from None
        if not now < until <= now + WAITS[why]:
            raise Usage(f"--until for {why} is at most {WAITS[why] // 3600} hours from now; without --until the lane "
                        "stays paused until resume")
    elif "for" in opt:
        raise Usage("--for goes with --until")
    row["paused"] = {"at": now, "until": until, "for": why if until else "stopped"}
    return f"paused {label(row)} " + (f"until {stamp(until)}" if until else "until resume")


def stamp(ts):
    return datetime.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def label(row):
    return os.path.basename(row["project"]) + (f"/{row['lane']}" if row["lane"] else "")


def show(watch, as_json):
    last, now = load("last-pass", None), clock()
    if as_json:
        print(json.dumps({**watch, "lastPass": last}, ensure_ascii=False))
        return
    print(f"reports go to {watch['reportTo'] or 'nobody (hardev watch report-to PANE)'}; last pass "
          + (f"{(now - last['ts']) // 60} min ago: {last['result']}" if last else "never"))
    for r in watch["lanes"]:
        held = pause_of(r, now)
        print(f"{label(r):24} owner={r['owner']} manager={r['manager'] or 'by name'} {'send' if r['send'] else 'record'}"
              + (f" paused until {stamp(held['until']) if held['until'] else 'resume'}" if held else "") + f"  {r['project']}")


def main(argv):
    verb, rest = argv[0], argv[1:]
    project, lane = os.environ.get("ROTATION_PROJECT_DIR"), os.environ.get("ROTATION_LANE") or ""
    try:
        if verb == "list":
            options([a for a in rest if a != "--json"], ())
            show(read_watch(), "--json" in rest)
            return 0
        with locked("lanes.lock"):
            watch = read_watch()
            if verb == "report-to":
                if len(rest) != 1 or not rest[0] or rest[0].startswith("-"):
                    raise Usage("report-to takes one pane name")
                watch["reportTo"], said = rest[0], f"reports go to {rest[0]}"
            else:
                if not project:
                    raise Usage("run it in a wired project or give --project DIR")
                row = find(watch, project, lane)
                if verb == "add":
                    said = add(watch, project, lane, rest)
                elif row is None:
                    print(f"watch: {os.path.basename(project)}{'/' + lane if lane else ''} is not on the watch list", file=sys.stderr)
                    return 1
                elif verb == "pause":
                    said = pause(row, rest)
                elif rest:
                    raise Usage(f"{verb} takes no arguments")
                elif verb == "rm":
                    watch["lanes"].remove(row)
                    said = f"no longer watching {label(row)}"
                else:
                    row["paused"], said = None, f"resumed {label(row)}"
            save("lanes.json", watch)
        print(said)
        return 0
    except Usage as e:
        print(f"watch: {e}\n{__doc__.split('usage: ')[1].rstrip()}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
