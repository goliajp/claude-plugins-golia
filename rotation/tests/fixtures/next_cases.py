"""`hardev next`: one case per branch, per watchdog word, and per kind of not knowing."""
import json
import os
import shutil
import subprocess
import sys

from watch_lib import HARDEV, OTHER, SESSION, run

CODEX = "22222222-aaaa-4bbb-8ccc-000000000001"


def manager(lab, ago=7000, session=SESSION, lane=""):
    lab.ev(ago, "manager.start", lane, managerSession=session)


def expect(got, actor, code=None, waiting=None, pane=None):
    want = {"actor": actor, "code": code, "waiting": waiting, "pane": pane}
    have = {k: got[k] for k in want}
    assert have == want, f"want {want} got {got}"
    return got


def here(lab, **more):
    """a registered manager whose helper is there"""
    manager(lab)
    return lab.helper("proj#7", thread_id=SESSION, **more)


# ── 1 not driven ──
def not_watched(lab):
    here(lab)
    expect(lab.next(owner=None), "none", waiting="not-watched")


def stopped_by_the_manager(lab):
    here(lab)
    lab.ev(5000, "manager.stop", managerSession=SESSION, manager={"reason": "no-work"})
    expect(lab.next(), "none", waiting="stopped")


def stop_without_a_reason_is_a_stop(lab):
    here(lab)
    lab.ev(5000, "manager.stop", managerSession=SESSION)
    expect(lab.next(), "none", waiting="stopped")


def handover_is_no_stop(lab):
    for reason in ("handover", "helper-budget-handoff-r161", "dispatch h-1 done, handed to the next manager"):
        manager(lab)
        lab.ev(5000, "manager.stop", managerSession=SESSION, manager={"reason": reason})
        expect(lab.next(), "owner", "launch", pane="proj#1")
    for reason in ("operator: pause development, hand over to codex", "Development handed over to Claude at user request"):
        manager(lab)
        lab.ev(5000, "manager.stop", managerSession=SESSION, manager={"reason": reason})
        expect(lab.next(), "none", waiting="stopped")


# ── 2 the next manager has not registered yet ──
def next_manager_registering(lab):
    manager(lab)
    lab.helper("proj#8", launched=300)
    expect(lab.next(), "none", waiting="next-manager")


def next_manager_beside_the_one_leaving(lab):
    here(lab)
    lab.ev(400, "manager.stop", managerSession=SESSION, manager={"reason": "handover"})
    lab.helper("proj#8", launched=300)
    expect(lab.next(), "none", waiting="next-manager")


def next_manager_never_registered(lab):
    manager(lab)
    lab.helper("proj#8", launched=1000)
    expect(lab.next(), "devops", "manager-unclear")


# ── 3 every word of the watchdog ──
def multi_executor(lab):
    here(lab)
    lab.executor(900, "one"), lab.executor(800, "two")
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def deviation(lab):
    conf = lab.project / ".claude/rotation/rotation.conf"
    conf.write_text(conf.read_text() + "ROTATION_DISPATCH_MODE=enforce\n")
    here(lab)
    lab.ev(500, "agent.deviation", check={"dispatch": "d1", "agentId": "x", "diff": ["model"]})
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def quota_reset(lab):
    here(lab)
    lab.executor(6000)
    lab.ev(5000, "quota.hit", quota={"resets": stamp(lab, -60)})
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def quota_not_reset_is_waited_for(lab):
    here(lab)
    lab.executor(6000)
    lab.ev(5000, "quota.hit", quota={"resets": stamp(lab, 3600)})
    expect(lab.next(), "none", waiting="quota")


def window_overdue(lab):
    here(lab)
    lab.executor(900)
    lab.ev(800, "window.open", window={"name": "w", "until": lab.now - 400})
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def close_overdue(lab):
    here(lab)
    lab.executor(6000)
    lab.ev(4000, "close.plan", plan={"rid": "r-1"})
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def wake_on_a_remote_end(lab):
    here(lab)
    lab.executor(6000)
    lab.ev(5000, "remote.start", remote={"kind": "test", "log": "/x", "sha": "s", "launcher": os.getpid()})
    lab.ev(700, "remote.end", remote={"kind": "test", "log": "/x", "sha": "s"})
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def foreign_commit(lab):
    here(lab)
    head = subprocess.run(["git", "-C", str(lab.project), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    (lab.state_dir() / "rotations.jsonl").write_text(json.dumps({"rotationId": "r-1", "ts": lab.now - 80000, "prevHead": head}) + "\n")
    (lab.state_dir() / "manager.active").write_text("")
    lab.executor(900), lab.executor_end(800)
    lab.commit("somebody else's", lab.now - 100)
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


def dirty(lab):
    here(lab)
    lab.executor(2000)
    f = lab.project / "left.txt"
    f.write_text("x")
    os.utime(f, (lab.now - 700, lab.now - 700))
    expect(lab.next(), "manager", "watchdog", pane="proj#7")


# ── STALE is no word of its own: three ordinary situations it used to catch ──
def quiet_remote_job_with_a_live_launcher(lab):
    here(lab)
    lab.executor(8000)
    launcher = lab.session("launcher", lab.now - 7300).pid  # any live process
    lab.now += 7300
    lab.ev(7200, "remote.start", remote={"kind": "bench", "log": "/x", "sha": "s", "host": "h", "launcher": launcher})
    lab.ev(7190, "executor.waiting", remote={"log": "/x", "host": "h", "marker": "DONE"})
    assert "STALE" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab.next(), "none", waiting="remote")


def declared_wait_of_three_hours(lab):
    here(lab)
    lab.executor(9000), lab.executor_end(8000)
    lab.watch("add", "--owner", "proj#1")
    lab.watch("pause", "--until", "+10800", "--for", "reservation")
    lab.now += 10700
    expect(lab.next(owner=None), "none", waiting="paused")
    lab.now += 200
    expect(lab.next(owner=None), "manager", "recover", pane="proj#7")


def between_rounds_without_a_verification(lab):
    here(lab)
    lab.executor(9000), lab.executor_end(8000)
    assert "STALE" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab.next(), "manager", "recover", pane="proj#7")


def between_rounds_verified(lab):
    here(lab)
    lab.executor(9000), lab.executor_end(8000)
    lab.ev(7900, "manager.verify", managerSession=SESSION, manager={"result": "pass"})
    expect(lab.next(), "manager", "recover", pane="proj#7")


def stale_with_nothing_running(lab):
    here(lab)
    lab.executor(8000)
    expect(lab.next(), "manager", "recover", pane="proj#7")


def launcher_pid_of_another_process(lab):
    here(lab)
    lab.executor(8000)
    lab.ev(7200, "remote.start", remote={"kind": "bench", "log": "/x", "sha": "s", "host": "h", "launcher": lab.session("x", lab.now).pid})
    expect(lab.next(), "manager", "recover", pane="proj#7")


def remote_without_a_launcher(lab):
    here(lab)
    lab.executor(8000)
    lab.ev(3000, "remote.start", remote={"kind": "bench", "log": "/x", "sha": "s", "host": "h"})
    expect(lab.next(), "none", waiting="remote")
    lab.now += 700
    expect(lab.next(), "manager", "recover", pane="proj#7")


# ── 4 and 5 ──
def launched(lab, state, ago=5000, **row):
    here(lab)
    lab.executor(8000), lab.executor_end(7000)
    lab.ev(ago, "agent.dispatch", dispatch={"id": "h-1", "via": "helper", "decision": "allow", "type": "debug"})
    lab.ev(ago - 10, "agent.start", dispatch={"id": "h-1"}, agent={"id": "marspot-9", "via": "helper", "name": "d", "role": "debug"})
    if state:
        lab.helper("proj#9", "h-1", state=state, **row)


def helper_gone_uncollected(lab):
    launched(lab, None)
    expect(lab.next(), "manager", "collect", pane="proj#7")


def helper_stopped_uncollected(lab):
    launched(lab, "stopped", idle=700)
    expect(lab.next(), "manager", "collect", pane="proj#7")


def helper_running(lab):
    launched(lab, "running", liveness="working")
    expect(lab.next(), "none", waiting="helper")


def helper_not_registered_yet(lab):
    here(lab)
    lab.executor(8000), lab.executor_end(7000)
    lab.ev(100, "agent.dispatch", dispatch={"id": "h-1", "via": "helper", "decision": "allow", "type": "debug"})
    expect(lab.next(), "none", waiting="helper")


def executor_at_work(lab):
    here(lab)
    lab.executor(600)
    expect(lab.next(), "none", waiting="agent")


def window_open(lab):
    here(lab)
    lab.executor(9000), lab.executor_end(8000)
    lab.ev(7000, "window.open", window={"name": "w", "until": lab.now + 3000})
    expect(lab.next(), "none", waiting="window")


def shell_registered(lab):
    here(lab)
    lab.executor(9000), lab.executor_end(8000)
    lab.ev(0, "process.start", process={"pid": lab.session("x", lab.now).pid, "what": "wait for CI"})
    lab.now += 5
    expect(lab.next(), "none", waiting="process")


# ── 6 and whose ──
def registered_before_the_first_executor(lab):
    here(lab)
    assert not (lab.state_dir() / "manager.active").exists()
    expect(lab.next(), "manager", "recover", pane="proj#7")


def codex_manager_by_its_thread(lab):
    manager(lab, session="codex:" + CODEX)
    lab.helper("proj#7", agent="codex", thread_id=CODEX, transcript_written_ms=None)
    expect(lab.next(), "manager", "recover", pane="proj#7")


def manager_by_name_while_marspot_has_no_thread(lab):
    manager(lab, 7000)
    lab.helper("proj#7", launched=7100)
    expect(lab.next(), "manager", "recover", pane="proj#7")


def manager_by_process_start_whatever_its_name(lab):
    manager(lab, 7000)
    lab.helper("proj#7", "h-b0553671958b0ff1", parent="devops#1", launched=10)
    lab.session(SESSION, lab.now - 9)
    expect(lab.next(), "manager", "recover", pane="proj#7")


def another_thread_is_not_the_manager(lab):
    manager(lab, 7000)
    lab.helper("proj#7", launched=7100, thread_id=OTHER)
    assert lab.next()["actor"] == "owner" or lab.next()["code"] == "manager-unclear"


def owner_manages_the_lane_itself(lab):
    manager(lab)
    lab.session(SESSION, lab.now - 1)
    got = expect(lab.next(), "manager", "recover", pane="proj#1")
    assert got["manager"]["where"] == "owner"


def manager_gone(lab):
    here(lab, agent_alive=False)
    expect(lab.next(), "owner", "launch", pane="proj#1")


def owner_gone_too(lab):
    manager(lab)
    lab.words = {"else#2": "idle"}
    expect(lab.next(), "devops", "owner-gone")


def something_like_a_manager_runs(lab):
    manager(lab)
    lab.helper("proj#9", "h-1", task="manage: take over proj", parent="devops#1", thread_id=OTHER)
    expect(lab.next(), "devops", "manager-unclear")


def a_new_manager_under_another_name(lab):
    """its name does not say so, its task does: it gets the time to register before anybody is told"""
    lab.helper("proj#9", "", task="You are the rotation manager of proj", agent="codex", thread_id=OTHER, launched=10)
    expect(lab.next(), "none", waiting="next-manager")
    lab.now += 900
    expect(lab.next(), "devops", "manager-unclear")


def two_lanes_two_managers(lab):
    lab.wire("biz")
    manager(lab), manager(lab, session=OTHER, lane="biz")
    lab.helper("proj#7", "proj-hardev-manager-r3", launched=7100)
    lab.helper("proj#8", "proj-hardev-manager-biz-r9", launched=7100)
    expect(lab.next(), "manager", "recover", pane="proj#7")
    expect(lab.next(lane="biz"), "manager", "recover", pane="proj#8")
    lab.helpers.pop(0)
    expect(lab.next(), "owner", "launch", pane="proj#1")
    lab.helpers[:] = []
    lab.helper("proj#7", "proj-hardev-manager-r3", launched=7100)
    expect(lab.next(lane="biz"), "owner", "launch", pane="proj#1")
    expect(lab.next("--manager", "proj#7", lane="biz"), "manager", "recover", pane="proj#7")


def bundle_modes(lab):
    here(lab)
    conf = lab.project / ".claude/rotation/rotation.conf"
    plain = conf.read_text()
    for mode in ("observe", "enforce"):
        conf.write_text(plain + f"ROTATION_BUNDLE_MODE={mode}\n")
        expect(lab.next(), "devops", "mode-unsupported")


# ── the answer itself ──
def fingerprint_moves_with_progress_only(lab):
    here(lab)
    one = lab.next()
    lab.now += 300
    assert lab.next()["fingerprint"] == one["fingerprint"]
    lab.ev(0, "operator.ask"), lab.ev(0, "manager.waiting")
    assert lab.next()["fingerprint"] == one["fingerprint"], "a declared wait is no progress"
    lab.ev(0, "manager.verify", managerSession=SESSION, manager={"result": "fail"})
    two = lab.next()
    assert two["fingerprint"] != one["fingerprint"] and two["progress"] == one["progress"]
    lab.commit("work")
    three = lab.next()
    assert three["fingerprint"] != two["fingerprint"] and three["progress"] != two["progress"]
    assert three["fingerprint"].startswith("v1:") and three["fingerprint"].endswith(":manager:recover")


def read_only_and_nothing_of_the_projects_words(lab):
    here(lab)
    lab.executor(8000)
    lab.ev(7000, "executor.waiting", waiting={"manager": True, "text": "EVIL WORDS"})
    before = (lab.state_dir() / "events.jsonl").read_text()
    out = lab.hardev("next", "--owner", "proj#1").stdout
    assert out.startswith("NEXT manager pane=proj#7 action=watchdog\nwhether this session is the one in pane proj#7 cannot be told here; a reminder says which pane it was sent to\ndo: run `bash .claude/rotation/watchdog.sh --once`"), out
    assert "EVIL" not in out and "PUSH" not in out and "watch pause --until" in out and "approves nothing" in out
    assert (lab.state_dir() / "events.jsonl").read_text() == before


def says_whether_the_move_is_the_askers(lab):
    here(lab)
    lab.helper("proj#9", "h-1", thread_id=OTHER)
    assert lab.next()["yours"] is None
    assert lab.next(CLAUDE_CODE_SESSION_ID=SESSION)["yours"] is True
    assert lab.next(CLAUDE_CODE_SESSION_ID=OTHER)["yours"] is False
    assert lab.next(CLAUDE_CODE_SESSION_ID="nobody")["yours"] is None
    lab.helpers.pop(0)
    lab.helpers.pop(0)
    lab.session(CODEX, lab.now, codex=True, name="proj")
    got = expect(lab.next(CODEX_THREAD_ID=CODEX), "owner", "launch", pane="proj#1")
    assert got["yours"] is True
    assert "the move is yours" in lab.hardev("next", "--owner", "proj#1", CODEX_THREAD_ID=CODEX).stdout


def unknown_kinds_are_skipped(lab):
    here(lab)
    lab.ev(10, "nobody.knows", x=1)
    with open(lab.state_dir() / "events.jsonl", "a") as f:
        f.write("{half a line\n")
    expect(lab.next(), "manager", "recover", pane="proj#7")


def runs_over_an_older_pin(lab):
    """the command of a reminder reaches this kernel in a project pinned to one that has no `next`"""
    here(lab)
    old = lab.dir / "old/bin"
    old.mkdir(parents=True)
    (old / "hardev").write_text("#!/bin/sh\necho old kernel; exit 2\n")
    (old / "hardev").chmod(0o755)
    (lab.project / ".claude/rotation/kernel.path").write_text(str(old.parent) + "\n")
    assert lab.hardev("recover").stdout == "old kernel\n"
    expect(lab.next(), "manager", "recover", pane="proj#7")
    done = subprocess.run([HARDEV, "watch", "list"], cwd=lab.project, env=lab.env(), capture_output=True, text=True)
    assert done.returncode == 0, done.stderr


def dozens_of_trees_cost_no_git_call_each(lab):
    """a project may have hundreds of worktrees, and the watch asks every few minutes"""
    here(lab)
    calls, real = lab.dir / "git-calls", shutil.which("git")
    fake = lab.dir / "path/git"
    fake.parent.mkdir()
    fake.write_text(f"#!/bin/sh\necho \"$*\" >> '{calls}'\nexec '{real}' \"$@\"\n")
    fake.chmod(0o755)

    def count():
        calls.write_text("")
        lab.next(PATH=f"{fake.parent}:{os.environ['PATH']}")
        return calls.read_text().splitlines()
    none = count()
    assert none, "the calls are counted"
    for i in range(12):
        lab.git("worktree", "add", "-q", "-b", f"b{i}", str(lab.dir / f"trees/{i}"))
        if i % 2:
            lab.commit(f"moves on {i}")
    many = count()
    assert len(many) <= len(none) + 1, many
    assert sum("status" in c for c in many) <= 1, many


def marspot_does_not_answer(lab):
    here(lab)
    (lab.standin / "down").write_text("")
    done = lab.hardev("next", "--owner", "proj#1")
    assert done.returncode == 1 and done.stdout == "" and "marspot does not say" in done.stderr, done


def stamp(lab, ahead):
    import time
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(lab.now + ahead))


run([v for k, v in list(globals().items()) if callable(v) and getattr(v, "__module__", "") == "__main__"
     and k not in ("manager", "expect", "here", "launched", "stamp") and (len(sys.argv) < 2 or k in sys.argv[1:])])
