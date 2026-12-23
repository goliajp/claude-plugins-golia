"""`hardev next`: whose move it is on this lane, and which one. Read-only.

The order, the first that holds decides:
  1 the lane is not driven: not on the watch list, paused, or its last manager event is a stop that says it is over;
    a stop that tells neither an end nor a handover is devops' ten minutes later
  2 a new manager was launched under 15 minutes ago and has not registered yet: nobody
  3 one watchdog pass hits, STALE aside: that pass knows no start of its own, so a quiet remote job and a declared
    wait read as STALE there
  4 a launched helper stopped and was not collected
  5 something runs, or is waited for with an end: nobody
  6 nothing runs and nothing is waited for: the lane stands still
3, 4 and 6 are the manager's; the owner's when its pane is gone (start the next one); devops' when the owner's is
gone too, or when a helper may be the manager and nothing says so.

Every action is one of the fixed codes below. No text of the project's (a handoff, an event, a watchdog line) is in
the answer."""
import functools
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True
import recover_lib  # noqa: E402
import next_waits  # noqa: E402
from helper_lib import MarspotError, uncollected  # noqa: E402
from manager_auth import manager_session  # noqa: E402
from next_panes import Panes, clock, find_manager, load_snapshot, raw_id  # noqa: E402
from nudge_store import command, pause_of, read_watch, row_for  # noqa: E402
from proc_lib import same_process  # noqa: E402
from review_identity import fields  # noqa: E402

recover_lib.read_jsonl = functools.lru_cache(maxsize=None)(recover_lib.read_jsonl)  # one reading for the whole answer

FORMAT = 1  # of the fingerprint: raise it when a code below changes its meaning
WATCHDOG = {"stale": 1800, "wake": 300, "dirty": 600, "stopped": 300}  # watchdog.sh's defaults
UNSEEN = 3600  # seconds a remote job with no launcher on record counts as running
UNMARKED = 14400  # the same when its log can be read and has no end marker
LONGEST = 43200  # seconds a remote job or a registered shell counts as running at most: a hung one is somebody's move
UNCOLLECTED = 600  # seconds a stopped helper may wait for the command that collects it
LAUNCHING = 900  # seconds a dispatch may lack its helper
WAITING_KINDS = ("operator.ask", "manager.waiting")
UNCLEAR_AFTER = 600  # seconds the next manager has to come up before a stop nobody can read is told
HANDOVER = re.compile(r"(^|[^a-z])hand(s|ed|ing)?[ -]?(over|off|to)([^a-z]|$)|next[ -]manager|manager[ -]window|"
                      r"交棒|交接|接棒|下一棒", re.I)
STOPPED = re.compile(r"(operator|owner|user)\W{1,3}((said|says|asked|told|wants) (us |me )?(to )?)?(stop|paus|halt)|"
                     r"stop(ped|ping)?( for [a-z]+( [a-z]+)?)?[ -]by (the )?(operator|owner|user)|"
                     r"^\W*operator\W*$|(机主|用户)[^，。；,;]{0,6}停", re.I)
# a stop somebody ordered, with nothing on who ordered it or who was to stop: a handover may tell of a worker
ORDERED = re.compile(r"(told|asked|ordered) to (stop|pause|halt)|"
                     r"stop(ped|ping)?( for [a-z]+( [a-z]+)?)?[ -](as (asked|told|requested)|on request)|"
                     r"叫停|喊停|停止(指令|命令|通知)|(按|应)[^，。；,;]{0,4}要求[^，。；,;]{0,3}停", re.I)
# who else may have been told to stop: such a reason says nothing on the lane itself
OTHERS = re.compile(r"(^|[^a-z])(workers?|executors?|helpers?|agents?)([^a-z]|$)|执行者|派工", re.I)
# what looks like a stop order and is none: a denied one, and a person who no longer answers
NO_STOP = re.compile(r"(^|[^a-z])(not|never|nobody|no one|without)( [a-z]+){0,2} (told|asked|ordered|stop(ped|ping)?|paused?)( to (stop|pause|halt))?([^a-z]|$)|"
                     r"(operator|owner|user) (has )?stopped (respond|answer|reply|writ)ing|"
                     r"(没有?|未|不是|并非)(人|被)?(机主|用户)?(叫|喊|说|让|要求)?[^，。；,;]{0,2}停", re.I)
ENDED = re.compile(r"no[ -]((more|further|new) )?(work|tasks?)(?! from )([^a-z]|$)|no unblocked|queue (is )?(empty|exhausted)|"
                   r"nothing (left )?to do|(^|[^a-z])paused?([^a-z]|$)|switch(ed|ing)?[ -]to[ -](claude|codex|gemini|kimi)|"
                   r"暂停|没活|没有(工作|任务)", re.I)
OPEN = re.compile(r"wait|approv|decision|decide|operator|owner|(^|[^a-z])user([^a-z]|$)|机主|用户|等待|审批|批准|确认|决定", re.I)

SHIM = "bash .claude/rotation/"
DO = {
    "watchdog": "run `{shim}watchdog.sh --once` and act on its first word as the manager procedure says",
    "collect": "run `{shim}recover.sh`: a launched helper stopped and was not collected; run the `agent wait` command "
               "the page prints for it",
    "recover": "run `{shim}recover.sh` and do what its last line says; on IDLE, start the next round if the project's "
               "plan has one, else record why the lane stops with `{shim}manager_log.sh stop no-work`",
    "launch": "look at `marspot-peer helper list`: when no manager of this lane runs, start the next one as this "
              "project's instructions say",
    "owner-gone": "the manager's pane and the owner's pane are both gone: decide who drives this lane",
    "manager-unclear": "a helper that may be this lane's manager runs, and nothing ties it to the registration: look "
                       "before anything is started",
    "stop-unclear": "the last manager stopped, and its reason tells neither that the lane is over nor that another manager "
                    "follows: read it, then have the next manager started, or pause this watch",
    "mode-unsupported": "this lane sets ROTATION_BUNDLE_MODE, which the watch does not read yet",
}


YOURS = {
    True: "this session is the one in pane {pane}: the move is yours, no other session makes it",
    False: "this session is not the one in pane {pane}: the move is not yours, end the turn",
    None: "whether this session is the one in pane {pane} cannot be told here; a reminder says which pane it was sent to",
}


def meaning(reason):
    """what the reason of a manager's stop says: ended, handover, or unclear when it says neither or both. Only a
    stop that names the operator outweighs the words of a handover"""
    text = reason if isinstance(reason, str) else ""
    ordered = NO_STOP.sub(" ", text)
    if STOPPED.search(ordered):
        return "ended"
    if HANDOVER.search(text):
        return "unclear" if ORDERED.search(ordered) or ENDED.search(text) or OPEN.search(text) else "handover"
    return "ended" if ORDERED.search(ordered) and not OTHERS.search(text) or ENDED.search(text) else "unclear"


def last_stop(logged):
    """(line, event) of the last manager event when it is a stop, else None. A spawn or a resume after it is a manager
    again"""
    line, last = next(((n, e) for n, e in reversed(list(enumerate(logged, 1)))
                       if e.get("kind") in ("manager.start", "manager.spawn", "manager.resume", "manager.stop")), (0, {}))
    return (line, last) if last.get("kind") == "manager.stop" else None


def registered(events, session):
    """when this manager session first registered since the last one that was another"""
    at = 0
    for e in reversed(events):
        if e.get("kind") in ("manager.start", "manager.spawn"):
            if e.get("managerSession") != session:
                break
            at = e.get("ts") or 0
    return at


def remote_running(events, stale, now):
    """whether a remote job of the log still runs as far as this machine can tell: its launcher is alive and is the
    process that was registered, and its log, read under STALE, has no end marker; with none on record, for an hour
    after its start, and under STALE for four hours while its log is read and lacks the end marker"""
    for o in recover_lib.open_remotes(events, probe=stale):
        if o.get("abandoned") or o["terminal"] == "seen":
            continue
        pid, at = o.get("launcher"), o.get("startedTs") or 0
        if isinstance(pid, int) and not isinstance(pid, bool) and pid > 1:
            if now - at < LONGEST and same_process(pid, at):
                return True
        elif now - at < (UNMARKED if o["terminal"] == "not-seen" else UNSEEN):
            return True
    return False


def helpers_of(logged, panes, now):
    """(stopped and not collected, still running) among the launched helpers with no end on record"""
    done, running = 0, 0
    for d in uncollected(logged):
        ident = fields(d.get("agent")).get("id")
        if not ident:
            row = next((r for r in panes.alive if r.get("label") == d["id"]), None)
            if row is None and now - (d.get("ts") or 0) < LAUNCHING:
                running += 1
                continue
        else:
            row = panes.by_id(ident.removeprefix("marspot-"))
        if row is None or row.get("agent_alive") is not True or row.get("liveness") == "exited":
            done += 1
            continue
        seen = panes.helper_state(row)
        over = row.get("state") == "stopped" and seen["state"] == "idle" and seen["since"] is not None
        if over and now - seen["since"] >= UNCOLLECTED:
            done += 1
        else:
            running += 1
    return done, running


def writes(agent, now):
    """whether the agent's transcript was written lately: it works, however long it records no event"""
    path = recover_lib.find_transcript(agent["id"], agent["managerSession"])
    return path is not None and now - os.path.getmtime(path) < WATCHDOG["stale"]


def in_progress(events, rnd, stale, now):
    """why nobody has to move: what of the round runs or is waited for with an end, else None. Under STALE an executor
    registered as running is no sign by itself, its transcript is"""
    current = [e for e in events if (e.get("ts") or 0) >= rnd["ts"]]
    if remote_running(current, stale, now):
        return "remote"
    wins, waiting = recover_lib.window_states(now), recover_lib.waiting_state(events, probe=False)
    awaited = waiting.get("window") if waiting and waiting["pending"] else None
    if any(w["open"] and w["until"] is not None and w["until"] > now and (w.get("own") or n == awaited) for n, w in wins.items()):
        return "window"
    quota = recover_lib.quota_state(events, now)
    if quota and quota["pending"] and not quota["due"] and quota["resetsTs"] is not None:
        return "quota"
    if any(now - p["ts"] < LONGEST for p in recover_lib.live_processes(current)):
        return "process"
    agents = [a for a in recover_lib.agents_of(events, rnd["ts"]) if a["status"] == "running" and a["inRound"] and a["role"] != "manager"]
    if any(not stale or writes(a, now) for a in agents):
        return "agent"
    return None


def judge(events, logged, panes, reg, now):
    """{actor, pane, code, waiting, manager}"""
    answer = lambda actor, code=None, pane=None, waiting=None, manager=None: {  # noqa: E731
        "actor": actor, "code": code, "pane": pane, "waiting": waiting, "manager": manager}
    if os.environ.get("ROTATION_BUNDLE_MODE") in ("observe", "enforce"):
        return answer("devops", "mode-unsupported")
    stop = last_stop(events)
    said = meaning(fields(stop[1].get("manager")).get("reason")) if stop else None
    if said == "ended":
        return answer("none", waiting="stopped")
    session = manager_session(events)
    left = (stop[1].get("ts") or 0) if said == "handover" else None
    at = find_manager(panes, reg, session, registered(events, session), now, left)
    if at["where"] == "registering":
        return answer("none", waiting="next-manager", manager=at)
    if said == "unclear":
        if now - (stop[1].get("ts") or 0) < UNCLEAR_AFTER:
            return answer("none", waiting="next-manager", manager=at)
        return answer("devops", "stop-unclear", manager=at)
    reason, _ = recover_lib.watch(WATCHDOG["stale"], WATCHDOG["wake"], WATCHDOG["dirty"], 0, WATCHDOG["stopped"])
    done, running = helpers_of(logged, panes, now)
    if reason and reason != "STALE":
        code = "watchdog"
    elif done:
        code = "collect"
    else:
        busy = "helper" if running else in_progress(events, recover_lib.current_round(recover_lib.read_jsonl(recover_lib.ROTATIONS)), reason == "STALE", now)
        if busy:
            return answer("none", waiting=busy, manager=at)
        code = "recover"
    if at["where"] in ("here", "owner"):
        return answer("manager", code, at["pane"], manager=at)
    if at["where"] == "unclear":
        return answer("devops", "manager-unclear", manager=at)
    if panes.exists(reg["owner"]):
        return answer("owner", "launch", reg["owner"], manager=at)
    return answer("devops", "owner-gone", manager=at)


def fingerprint(logged, actor, code):
    """changes with every event but a declared wait, every commit of the lane, and every other move asked for. A stop
    nobody can read is one situation whatever follows it"""
    if code == "stop-unclear":
        line, last = last_stop(logged)
        return f"v{FORMAT}:{line}:{last.get('ts') or 0}:-:{actor}:{code}"
    line, last = next(((n, e) for n, e in reversed(list(enumerate(logged, 1))) if e.get("kind") not in WAITING_KINDS), (0, {}))
    head = recover_lib.git("rev-parse", recover_lib.tip()) or "-"
    return f"v{FORMAT}:{line}:{last.get('ts') or 0}:{head[:12]}:{actor}:{code or '-'}"


def progress(logged):
    """changes only when a round starts or ends or the lane's branch gets a commit"""
    marks = [e.get("ts") for e in logged if e.get("kind") in ("rotation.start", "rotation.end")]
    rows = recover_lib.read_jsonl(recover_lib.ROTATIONS)
    return f"{marks[-1] if marks else 0}:{len(rows)}:{(recover_lib.git('rev-parse', recover_lib.tip()) or '-')[:12]}"


def is_asker(found, session, panes):
    """whether the session that runs this command is the one whose move it is; None when that cannot be told"""
    asker = os.environ.get("ROTATION_NEXT_ASKER")
    if not asker or not found["pane"]:
        return None
    if found["actor"] == "manager" and asker == raw_id(session):
        return True
    return panes.holds(found["pane"], asker)


def evaluate(reg, now, snap=None):
    waits = []
    logged = recover_lib.read_jsonl(recover_lib.EVENTS)
    events, _ = recover_lib.split_records(logged)
    if reg is None:
        found = {"actor": "none", "code": None, "pane": None, "waiting": "not-watched", "manager": None}
    elif pause_of(reg, now):
        found = {"actor": "none", "code": None, "pane": None, "waiting": "paused", "manager": None}
    else:
        panes = Panes(snap or load_snapshot())
        found = judge(events, logged, panes, reg, now)
        found["yours"] = is_asker(found, manager_session(events), panes)
        waits = next_waits.over(logged, panes, None if found["waiting"] else (found["manager"] or {}).get("pane"), now)
    return {**found, "waits": waits, "fingerprint": fingerprint(logged, found["actor"], found["code"]), "progress": progress(logged)}


def page(found, reg):
    """the answer as a session reads it"""
    lines = [f"NEXT {found['actor']}" + (f" pane={found['pane']}" if found["pane"] else "")
             + (f" action={found['code']}" if found["code"] else "") + (f" reason={found['waiting']}" if found["waiting"] else "")]
    if found["actor"] == "none":
        return lines + ["nothing to do now"]
    if found["pane"]:
        lines.append(YOURS[found["yours"]].format(pane=found["pane"]))
    lane = reg["lane"]
    shim = SHIM if not lane else f"bash .claude/rotation-lanes/{lane}/"
    lines.append("do: " + DO[found["code"]].format(shim=shim))
    pause = command(reg["project"], lane, "watch", "pause")
    if found["actor"] in ("manager", "owner"):
        lines.append(f"waiting for something with an end instead? `{pause} --until +7200`, then end the turn "
                     "(`--for quota` or `--for reservation` may reach 12 hours)")
    if found["actor"] in ("manager", "owner") or found["code"] == "stop-unclear":
        lines.append(f"the operator said stop? `{pause}`")
    lines.append("this approves nothing: whatever needs a confirmation still needs it")
    return lines


def main(argv):
    as_json, over = "--json" in argv, {}
    rest = [a for a in argv if a != "--json"]
    while rest:
        if len(rest) < 2 or rest[0] not in ("--owner", "--manager"):
            print("usage: hardev next [--owner PANE] [--manager PANE] [--json]", file=sys.stderr)
            return 2
        over[rest[0][2:]] = rest[1]
        rest = rest[2:]
    lanes = [x for x in os.environ.get("ROTATION_LANES_KNOWN", "").split() if x]
    reg = row_for(read_watch(), os.environ["ROTATION_PROJECT_DIR"], os.environ.get("ROTATION_LANE") or "", lanes, over)
    try:
        found = evaluate(reg, clock())
    except (MarspotError, subprocess.TimeoutExpired) as e:
        print(f"next: marspot does not say which panes run: {e}", file=sys.stderr)
        return 1
    print(json.dumps(found, ensure_ascii=False) if as_json else "\n".join(page(found, reg)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
