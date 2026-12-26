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


HANDOVERS = (
    "handover", "handover-1584", "handover to coin#4563", "helper-budget-handoff-r161-open", "claude-handoff", "dispatch h-1 done, handed to the next manager",
    "manager window ends 15:45 JST; R161 closed and verified, kernel switched to 2.10.3 by devops; next round r-1 left for the next manager",
    "manager 2673 hands over: round OPEN no-git-deliverable", "handover of manager 1751 by order of devops, rounds open",
    "budget handover: account near its stop line; both executors reported ROTATION-OPEN, no remote jobs",
    "helper 1519: round closed, no new executor before the handover at 14:09Z", "time limit 19:26 JST; no executor running; handoff written", "交棒给下一棒")
STOPS = (
    "no-work", "operator", "operator-stop", "operator-stop-claude-handoff", "operator-stop-switch-to-claude",
    "operator: pause development, hand over to codex", "no-work: hot queue exhausted", "no work",
    "机主叫停，已写 handoff", "机主说先停一下", "operator asked us to stop, handover written",
    "handover, stopped by the operator", "作业没有停完，机主叫停")
UNCLEAR = (
    None, "", "handoff-waiting-rfc-approval", "Offline batch verified; awaiting site entry handoff from devops", "dispatch h-1 finished",
    "manager 2688 done: both rounds closed, kernel 2.10.1", "Waiting for operator decision on B1S1-layout; current rotation remains open",
    "Development handed over to Claude at user request", "owner-approval-required-for-close", "round paused, handover to the next manager",
    "交棒，等待机主确认", "handover; waiting for the user to stop the job", "idle-after-quota-recovery",
    "handover; user stopped responding", "交棒，机主没有叫停", "no work from the executor for 2h, restart needed", "handover, the operator has not told us to stop",
    "handover: worker w3 was told to stop, next manager continues at s5", "交接：上下文快满，已按流程要求停止派工，由下一棒经理继续",
    "交接：停止通知已发给执行者，下一棒接手", "handover, told to stop", "交棒，按要求停止", "收到停止指令，已交接",
    "handover; stopping for today as requested", "stopped as asked, handoff written",
    "context 90% full; workers told to stop", "time limit; both executors were asked to stop, round open",
    "上下文快满，停止通知已发给执行者", "time limit, helper h-1 told to stop", "已按要求停止派工，上下文快满",
    "R89 verified; no unblocked main queue item", "R90 verified, hot queue exhausted", "jobs ended; no new work per devops",
    "暂停", "switch to codex", "told to stop", "stopping for today as requested", "收到停止指令", "按要求停止",
    "context full; reviewer told to stop", "w3 told to stop, context full", "all lanes told to stop, context 90%",
    "上下文快满，已通知子代理停止，停止指令已发", "已叫停 w3，上下文快满", "w3 paused, context full", "no work left for w3, two jobs run",
    "no-worker-left")


def every_reason_of_a_stop(lab):
    """the reasons are those on record on this machine, and what an operator's stop looks like in Chinese"""
    here(lab, agent_alive=False)
    for reasons, want in ((HANDOVERS, ("owner", "launch", None, "proj#1")), (STOPS, ("none", None, "stopped", None)), (UNCLEAR, ("devops", "stop-unclear", None, None))):
        for reason in reasons:
            lab.ev(5000, "manager.stop", managerSession=SESSION, **({} if reason is None else {"manager": {"reason": reason}}))
            got = lab.next()
            assert (got["actor"], got["code"], got["waiting"], got["pane"]) == want, (reason, got)


def unclear_stop_leaves_time_for_the_next_manager(lab):
    here(lab, agent_alive=False)
    lab.ev(500, "manager.stop", managerSession=SESSION)
    expect(lab.next(), "none", waiting="next-manager")
    lab.now += 200
    one = expect(lab.next(), "devops", "stop-unclear")
    lab.ev(0, "doctor.result"), lab.commit("somebody's")
    assert lab.next()["fingerprint"] == one["fingerprint"], "one stop is one situation"
    assert "watch pause" in lab.hardev("next", "--owner", "proj#1").stdout
    lab.helper("proj#8", launched=300)
    expect(lab.next(), "none", waiting="next-manager")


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


def the_open_pane_of_a_manager_that_handed_over_is_no_manager(lab):
    """marspot keeps the pane until the budget ends: known by its thread, by its process start, or by its name only"""
    for row, runs in (({"thread_id": SESSION}, True), ({"launched": 7001}, True), ({"launched": 7300}, False)):
        lab.helpers[:] = []
        manager(lab)
        if runs and not lab.live:
            lab.session(SESSION, lab.now - 7000)
        old = lab.helper("proj#7", **{"idle": 300, **row}, state="running")
        lab.ev(200, "manager.stop", managerSession=SESSION, manager={"reason": "handover: R162 closed"})
        assert lab.next()["actor"] != "owner", "it still runs"
        old["state"] = "stopped"
        got = expect(lab.next(), "owner", "launch", pane="proj#1")
        assert got["manager"]["where"] == "gone", got
        old["liveness"] = "working"
        assert lab.next()["actor"] != "owner", "it was given more to do"


def a_stopped_manager_that_did_not_hand_over_is_still_the_manager(lab):
    here(lab, state="stopped", idle=300)
    expect(lab.next(), "manager", "recover", pane="proj#7")
    lab.ev(200, "manager.stop", managerSession=SESSION, manager={"reason": "handover"})
    lab.helper("proj#8", launched=100, state="stopped", idle=20)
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
    lab.executor(12000)
    lab.ev(11000, "close.plan", plan={"rid": "r-1"})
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
    assert "STALE" not in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab.next(), "none", waiting="remote")


def a_launcher_that_hangs_after_its_jobs_marker(lab):
    here(lab)
    lab.executor(8000)
    launcher = lab.session("launcher", lab.now - 7300).pid
    lab.now += 7300
    log = lab.project / "job.log"
    log.write_text("DONE rc=0\n")
    os.utime(log, (lab.now - 7000, lab.now - 7000))
    lab.ev(7200, "remote.start", remote={"kind": "bench", "log": "job.log", "marker": "^DONE", "sha": "s", "launcher": launcher})
    assert "STALE" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab.next(), "manager", "recover", pane="proj#7")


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


def quiet_executor_whose_transcript_moves(lab):
    here(lab)
    lab.executor(2700)
    d = lab.dir / "cfg/projects/p" / SESSION / "subagents"
    d.mkdir(parents=True)
    f = d / "agent-aex.jsonl"
    f.write_text(json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": "x"}}]}}) + "\n")
    os.utime(f, (lab.now - 20, lab.now - 20))
    assert "STALE" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab.next(), "none", waiting="agent")
    os.utime(f, (lab.now - 2000, lab.now - 2000))
    expect(lab.next(), "manager", "recover", pane="proj#7")


def helper_gone_uncollected(lab):
    launched(lab, None)
    expect(lab.next(), "manager", "collect", pane="proj#7")


def helper_stopped_uncollected(lab):
    launched(lab, "stopped", idle=700)
    expect(lab.next(), "manager", "collect", pane="proj#7")


def closed(row):
    """the row marspot goes on listing once the helper was closed"""
    kept = {k: row[k] for k in ("name", "id", "parent", "agent", "task", "label")}
    row.clear()
    row.update(kept, state="closed", stopped_ms=1, result_path="/gone/results/1.md", result_sha="0" * 64, dispatch_id=None)


def helper_closed_uncollected(lab):
    launched(lab, "running", liveness="working")
    closed(lab.helpers[-1])
    expect(lab.next(), "manager", "collect", pane="proj#7")


def a_closed_manager_is_gone(lab):
    closed(here(lab))
    expect(lab.next(), "owner", "launch", pane="proj#1")


def a_closed_manager_beside_the_next_one(lab):
    closed(here(lab))
    lab.helper("proj#8", launched=300)
    expect(lab.next(), "none", waiting="next-manager")


def the_snapshot_has_no_closed_helper(lab):
    """what `next` and the watch read of marspot: a closed row in it would be a helper to whoever looks one up by its id"""
    here(lab)
    gone = lab.helper("proj#8")
    closed(gone)
    asked = "import json, sys; sys.path.insert(0, sys.argv[1]); import next_panes as n; s = n.snapshot(); print(json.dumps([[r['name'] for r in s['helpers']], n.Panes(s).by_id(8)]))"
    done = subprocess.run([sys.executable, "-B", "-c", asked, os.path.dirname(HARDEV)], env=lab.env(ROTATION_MARSPOT_PEER=os.path.join(os.path.dirname(__file__), "watch-marspot-peer")),
                          capture_output=True, text=True)
    assert done.returncode == 0, done.stderr
    assert json.loads(done.stdout) == [["proj#7"], None], done.stdout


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


def pane(name, lab, **more):
    return {"name": name, "shadow": False, "cwd": str(lab.project), "agent": "claude", "state": "awaiting_user", **more}


def another_pane_of_the_project_may_be_the_manager(lab):
    manager(lab)
    lab.session(SESSION, lab.now - 1)
    lab.panes = [pane("proj#1", lab), pane("proj#9", lab)]
    expect(lab.next(), "devops", "manager-unclear")
    expect(lab.next("--manager", "proj#1"), "manager", "recover", pane="proj#1")
    lab.panes[1]["cwd"] += "/sub"
    expect(lab.next(), "devops", "manager-unclear")
    for other in ({"agent": None}, {"shadow": True}, {"cwd": str(lab.project) + "-2"}):
        lab.panes[1] = pane("proj#9", lab, **other)
        expect(lab.next(), "manager", "recover", pane="proj#1")


def a_codex_manager_in_the_owners_pane_is_known_by_name(lab):
    manager(lab, session="codex:" + CODEX)
    lab.session(CODEX, lab.now - 1, codex=True, name="proj#1")
    lab.panes = [pane("proj#1", lab, agent="codex"), pane("proj#9", lab)]
    expect(lab.next(), "manager", "recover", pane="proj#1")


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


def a_bare_main_repository(lab):
    """its row in the list of trees has no commit"""
    here(lab)
    lab.executor(8000)
    bare, tree = lab.dir / "bare.git", lab.dir / "tree"
    lab.git("clone", "-q", "--bare", str(lab.project), str(bare))
    for name in ("one", "two"):
        subprocess.run(["git", "-C", str(bare), "worktree", "add", "-q", "-b", name, str(tree / name)], check=True, stderr=subprocess.DEVNULL)
    shutil.copytree(lab.project / ".claude", tree / "one/.claude")
    lab.project = tree / "one"
    expect(lab.next(), "manager", "recover", pane="proj#7")
    done = lab.hardev("recover", HARDEV_KERNEL="self")
    assert done.returncode == 0 and "Traceback" not in done.stderr and "two" in done.stdout, done


def marspot_does_not_answer(lab):
    here(lab)
    (lab.standin / "down").write_text("")
    done = lab.hardev("next", "--owner", "proj#1")
    assert done.returncode == 1 and done.stdout == "" and "marspot does not say" in done.stderr, done


def stamp(lab, ahead):
    import time
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(lab.now + ahead))


run([v for k, v in list(globals().items()) if callable(v) and getattr(v, "__module__", "") == "__main__"
     and k not in ("manager", "expect", "here", "launched", "closed", "stamp", "pane") and (len(sys.argv) < 2 or k in sys.argv[1:])])
