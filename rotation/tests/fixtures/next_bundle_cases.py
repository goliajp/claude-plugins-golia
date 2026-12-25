"""`hardev next` on a lane with ROTATION_PLAN_MODE=bundles and ROTATION_BUNDLE_MODE set: every state of the lane, in
observe and in enforce. Where the move is a bundle decision, the last line of `recover.sh` says the same one."""
import json
import os
import pathlib
import sys
import time

from watch_lib import SESSION, run

MIN = 60
WORD = {"bundle-open": "OPEN", "bundle-bind": "BIND", "bundle-decide": "DECIDE", "bundle-unbound": "UNBOUND"}
PROOF = {"managerSession": SESSION, "managerProof": {"type": "fixture"}}


def bundles(lab, mode):
    """a lane that keeps bundles, its registered manager in proj#7"""
    conf = lab.project / ".claude/rotation/rotation.conf"
    conf.write_text(f"ROTATION_CONF_KERNEL=1\nROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE={mode}\n")
    lab.ev(79000, "manager.start", **PROOF)
    return lab.helper("proj#7", launched=79010, thread_id=SESSION)


def opened(lab, name="b", rounds=3, ago=78000):
    lab.ev(ago, "bundle.open", bundle={"id": name, "lane": "main", "text": "goal", "sha256": "page"}, bundleProtocol=2)
    lab.ev(ago, "bundle.accept", bundle={"id": name, "sha256": "page", "rounds": rounds}, bundleProtocol=2)


def bound(lab, name="b", n=1, ago=77000, rid="r-1"):
    lab.ev(ago, "rplan.start", rplan={"bundle": name, "n": n, "sha256": "p", "file": "p.md"}, bundleProtocol=2, rotationId=rid)


def round_starts(lab, ago=76000, rid="r-1"):
    lab.executor(ago)
    lab.ev(ago, "rotation.start", rotationId=rid)


def closed_round(lab, rid="r-0", n=1):
    """one that ran and ended before the open one"""
    bound(lab, n=n, ago=77500, rid=rid)
    lab.ev(77400, "rotation.start", rotationId=rid)
    lab.ev(77300, "rotation.end", rotationId=rid)


def expect(lab, actor, code=None, waiting=None, pane=None, **env):
    got = lab.next(**env)
    pane = pane or ("proj#7" if actor == "manager" else None)
    assert (got["actor"], got["code"], got["waiting"], got["pane"]) == (actor, code, waiting, pane), got
    if code in WORD:
        page = lab.hardev("recover", "--no-probe", HARDEV_KERNEL="self", CLAUDE_CODE_SESSION_ID=SESSION)
        assert page.returncode == 0 and page.stdout.splitlines()[-1].split()[0] == WORD[code], page.stdout + page.stderr
    return got


def reviewer(lab, ago, state, ident="9", **row):
    """a reviewer of a plan, launched by the manager"""
    lab.ev(ago, "agent.dispatch", dispatch={"id": "h-" + ident, "via": "helper", "decision": "allow", "type": "reviewer-plan"})
    lab.ev(ago - 1, "agent.start", dispatch={"id": "h-" + ident}, managerSession=SESSION,
           agent={"id": "marspot-" + ident, "via": "helper", "name": "reviewer-plan-h-" + ident, "role": "reviewer", "type": "reviewer-plan"})
    return lab.helper("proj#" + ident, "h-" + ident, state=state, quiet_s=row.get("idle", 0), **row)


def transcript(lab, ago, name="aex", ends=False):
    d = lab.dir / "cfg/projects/p" / SESSION / "subagents"
    d.mkdir(parents=True, exist_ok=True)
    f = d / f"agent-{name}.jsonl"
    part = {"type": "text", "text": "done"} if ends else {"type": "tool_use", "name": "Bash", "input": {"command": "x"}}
    f.write_text(json.dumps({"type": "assistant", "message": {"content": [part]}}) + "\n")
    os.utime(f, (lab.now - ago, lab.now - ago))


# ── between two rounds ──
def the_next_plan_is_to_be_bound(lab, mode):
    bundles(lab, mode)
    opened(lab), closed_round(lab)
    expect(lab, "manager", "bundle-bind")
    out = lab.hardev("next", "--owner", "proj#1").stdout
    assert "NEXT manager pane=proj#7 action=bundle-bind" in out and "`hardev round bind BUNDLE`" in out and "{" not in out, out


def the_bundle_has_used_its_rounds(lab, mode):
    bundles(lab, mode)
    opened(lab, rounds=1), closed_round(lab)
    expect(lab, "manager", "bundle-decide")
    lab.ev(100, "bundle.revise", bundle={"id": "b", "rounds": 2, "resetBudget": True, "sha256": "page"}, bundleProtocol=2)
    expect(lab, "manager", "bundle-bind")


def two_bundles_are_open(lab, mode):
    bundles(lab, mode)
    opened(lab), opened(lab, "c")
    expect(lab, "manager", "bundle-decide")
    lab.ev(100, "bundle.park", bundle={"id": "c", "basis": "later"}, bundleProtocol=2)
    expect(lab, "manager", "bundle-bind")


def no_bundle_is_open(lab, mode):
    bundles(lab, mode)
    expect(lab, "manager", "bundle-open")
    opened(lab), closed_round(lab)
    lab.ev(100, "bundle.close", bundle={"id": "b", "result": "met", "sha256": "page"}, bundleProtocol=2)
    expect(lab, "manager", "bundle-open")


# ── the round is open ──
def an_executor_works(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 600)
    expect(lab, "none", waiting="agent")


def an_executor_works_on_an_unbound_round(lab, mode):
    """the binding is due before the next executor, so nobody is asked while this one runs or a wait lasts"""
    bundles(lab, mode)
    opened(lab), round_starts(lab, 600)
    if mode == "enforce":
        assert lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout.startswith("UNBOUND")
    expect(lab, "none", waiting="agent")
    lab.executor_end(500)
    lab.ev(400, "window.open", window={"name": "w", "until": lab.now + 3000})
    expect(lab, "none", waiting="window")
    lab.ev(300, "window.close", window={"name": "w"})
    expect(lab, "manager", "bundle-unbound")


def nobody_works_on_the_open_round(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab)
    expect(lab, "manager", "bundle-executor")
    round_starts(lab), lab.executor_end(75000)
    expect(lab, "manager", "bundle-executor")
    assert "`hardev round prompt`" in lab.hardev("next", "--owner", "proj#1").stdout


def an_open_round_out_of_any_bundle(lab, mode):
    bundles(lab, mode)
    round_starts(lab), lab.executor_end(75000)
    lab.ev(74000, "round.unbundled", round={"kind": "merge", "text": "merge"})
    expect(lab, "manager", "bundle-executor")


def a_step_waits_for_a_ruling(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab)
    lab.ev(75500, "step.carry", step={"id": "s1", "text": "s", "ordinal": 2, "reviews": ["x", "y"], "originRound": "r-0"})
    expect(lab, "manager", "recover")
    lab.executor_end(75000)
    expect(lab, "manager", "bundle-ruling")


def recovery_has_something_to_settle_first(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab)
    expect(lab, "manager", "recover")
    lab.executor_end(75000)
    lab.ev(74000, "remote.start", remote={"kind": "bench", "log": "/x", "sha": "s", "host": "h"})
    expect(lab, "manager", "recover")
    lab.ev(73000, "remote.end", remote={"kind": "bench", "log": "/x", "sha": "s"})
    lab.ev(72900, "agent.note")
    expect(lab, "manager", "bundle-executor")
    f = lab.project / "left.txt"
    f.write_text("x")
    expect(lab, "manager", "recover")


def the_executor_waits_for_the_managers_decision(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 2000)
    lab.ev(400, "executor.waiting", waiting={"manager": "true"})
    expect(lab, "manager", "watchdog")


def the_executor_stopped(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 2000)
    transcript(lab, 400, ends=True)
    expect(lab, "manager", "watchdog")


# ── helpers ──
def a_review_runs(lab, mode):
    bundles(lab, mode)
    opened(lab), closed_round(lab)
    reviewer(lab, 3000, "running", liveness="working")
    expect(lab, "none", waiting="helper")


def a_review_stopped_and_was_not_collected(lab, mode):
    """also once `watch` takes it for a dead worker"""
    bundles(lab, mode)
    opened(lab), closed_round(lab)
    row = reviewer(lab, 9000, "stopped", idle=700)
    expect(lab, "manager", "collect")
    row.update(quiet_s=8000, transcript_written_ms=(lab.now - 8000) * 1000)
    assert "WAKE dead? worker(s)" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout
    expect(lab, "manager", "collect")


def round_beside_a_review(lab, mode):
    """an open round with its executor registered, and a review of the next plan that stopped and was not collected"""
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 9500)
    reviewer(lab, 9000, "stopped", idle=8000)


def names_the_review(lab):
    return "WAKE dead? worker(s) reviewer-plan-h-9" in lab.hardev("watch", "--once", HARDEV_KERNEL="self").stdout


def a_review_of_the_next_plan_beside_a_round_at_work(lab, mode):
    """nobody is asked while the round works; when it stands still, the watchdog's word is the executor's. That word
    comes 300 s after the later of its reply and its last event, with the review as without it"""
    round_beside_a_review(lab, mode)
    lab.ev(100, "step.note", step={"id": "s1", "text": "at work"})
    transcript(lab, 100)
    assert names_the_review(lab)
    expect(lab, "none", waiting="agent")
    transcript(lab, 400, ends=True)
    expect(lab, "none", waiting="agent")
    lab.now += 190
    expect(lab, "none", waiting="agent")
    lab.now += 20
    expect(lab, "manager", "watchdog")
    launcher = lab.session("l", lab.now).pid
    lab.now = int(time.time()) + 1  # the process started by the real clock, which runs on while the lab's stands
    lab.ev(0, "remote.start", remote={"kind": "test", "log": "/x", "sha": "s", "host": "h", "launcher": launcher})
    expect(lab, "none", waiting="remote")


def a_declared_wait_beside_a_review(lab, mode, registered=False):
    """the executor ended its reply to wait for a remote job, whose end cannot be seen from here"""
    round_beside_a_review(lab, mode)
    job = {"log": "/x", "marker": "D", "host": "h"}
    if registered:
        lab.ev(7200, "remote.start", remote={**job, "kind": "test", "sha": "s"})
    transcript(lab, 3000, ends=True)
    lab.ev(3000, "executor.waiting", waiting={"remote": job})
    assert names_the_review(lab)
    expect(lab, "none", waiting="agent")
    lab.ev(400, "remote.end", remote={"kind": "test", "log": "/x", "sha": "s"})
    lab.ev(390, "step.note", step={"id": "s1", "text": "over"})
    expect(lab, "manager", "watchdog")


def a_declared_wait_for_a_registered_job_beside_a_review(lab, mode):
    a_declared_wait_beside_a_review(lab, mode, registered=True)


def a_long_call_beside_a_review(lab, mode):
    """a foreground call open for 2400 s, with a commit of the lane since"""
    round_beside_a_review(lab, mode)
    transcript(lab, 2400)
    lab.commit("c", lab.now - 60)
    assert names_the_review(lab)
    expect(lab, "none", waiting="agent")
    lab.now += 2000
    transcript(lab, 4400)
    expect(lab, "manager", "watchdog")


def a_long_call_with_an_event_beside_a_review(lab, mode):
    round_beside_a_review(lab, mode)
    transcript(lab, 2400)
    lab.ev(100, "step.note", step={"id": "s1", "text": "x"})
    expect(lab, "none", waiting="agent")


def a_long_call_and_no_sign_since_beside_a_review(lab, mode):
    """read as a lane that stands still, as without the review"""
    round_beside_a_review(lab, mode)
    transcript(lab, 2400)
    expect(lab, "manager", "collect")


def an_executor_with_no_transcript_beside_a_review(lab, mode):
    round_beside_a_review(lab, mode)
    lab.ev(100, "step.note", step={"id": "s1", "text": "x"})
    assert names_the_review(lab)
    expect(lab, "none", waiting="agent")
    lab.now += 2000
    expect(lab, "manager", "collect")


def the_executor_stopped_soon_after_a_review(lab, mode):
    """the review stopped too lately for `watch` to call it dead: it is no sign of life either"""
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 9500)
    reviewer(lab, 9000, "stopped", idle=700)
    lab.helpers[-1]["quiet_s"] = 200
    transcript(lab, 3000, ends=True)
    expect(lab, "manager", "watchdog")


def the_executor_waits_for_the_helper_that_stopped(lab, mode):
    round_beside_a_review(lab, mode)
    transcript(lab, 7900, ends=True)
    lab.ev(7900, "executor.waiting", waiting={"workers": ["reviewer-plan-h-9"]})
    expect(lab, "manager", "watchdog")


def another_review_still_runs(lab, mode):
    round_beside_a_review(lab, mode)
    transcript(lab, 3000, ends=True)
    reviewer(lab, 5000, "running", ident="8", liveness="working")
    expect(lab, "none", waiting="helper")


def a_recorded_wait(lab, mode, review=True):
    """a round as one was recorded: five minutes after the executor ended its reply the job it waits for ends and the
    last event comes 88 s after the first instant; a task of its own wakes it nine minutes after that instant"""
    bundles(lab, mode)
    opened(lab), bound(lab)
    if review:
        reviewer(lab, 55000, "stopped", idle=54000)
    start, rows = lab.now, json.loads((pathlib.Path(__file__).parent / "bundle_wait_events.json").read_text())
    transcript(lab, 269, ends=True)
    for minute in (0, 2, 4, 6):
        lab.now = start + minute * MIN
        while rows and start + rows[0][0] <= lab.now:
            at, kind, body = rows.pop(0)
            lab.ev(lab.now - start - at, kind, **body, **({"managerSession": SESSION} if kind == "agent.start" else {}))
        assert names_the_review(lab) is review, minute
        expect(lab, "none", waiting="agent")


def a_recorded_wait_without_a_review(lab, mode):
    a_recorded_wait(lab, mode, review=False)


def a_worker_that_died_is_the_watchdogs(lab, mode):
    """a dead worker of the executor is not hidden by a helper nobody collected"""
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab, 9500)
    reviewer(lab, 9000, "stopped", idle=8000)
    lab.ev(8000, "agent.start", managerSession=SESSION, agent={"name": "w", "role": "worker", "id": "aw", "model": "m"})
    transcript(lab, 7900, "aw", ends=True)
    transcript(lab, 100)
    expect(lab, "manager", "watchdog")


# ── waits, stops and a manager that is gone ──
def declared_waits(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab), lab.executor_end(75000)
    lab.ev(7000, "window.open", window={"name": "w", "until": lab.now + 3000})
    expect(lab, "none", waiting="window")
    lab.ev(6000, "window.close", window={"name": "w"})
    expect(lab, "manager", "bundle-executor")
    lab.watch("add", "--owner", "proj#1")
    lab.watch("pause", "--until", "+7200", "--for", "reservation")
    expect(lab, "none", waiting="paused", owner=None)
    lab.now += 7300
    lab.helpers[0]["transcript_written_ms"] = lab.now * 1000
    expect(lab, "manager", "bundle-executor", owner=None)


def a_quota_reset_is_waited_for(lab, mode):
    bundles(lab, mode)
    opened(lab), bound(lab), round_starts(lab)
    lab.ev(5000, "quota.hit", quota={"resets": lab.now + 3600})
    expect(lab, "none", waiting="quota")
    lab.now += 3700
    expect(lab, "manager", "watchdog")


def stops(lab, mode):
    bundles(lab, mode)["agent_alive"] = False
    opened(lab), closed_round(lab)
    for reason, want in (("operator-stop", ("none", None, "stopped")), ("no-work: every goal met", ("none", None, "stopped")),
                         ("handover: r1 closed", ("owner", "launch", None)), ("context full", ("devops", "stop-unclear", None))):
        lab.ev(1000, "manager.stop", manager={"reason": reason}, **PROOF)
        got = lab.next()
        assert (got["actor"], got["code"], got["waiting"]) == want, (reason, got)


def the_managers_pane_is_gone(lab, mode):
    bundles(lab, mode)["agent_alive"] = False
    opened(lab), closed_round(lab)
    expect(lab, "owner", "launch", pane="proj#1")


# ── the watch ──
def reminders_only_when_nothing_runs(lab, mode):
    row = bundles(lab, mode)
    row["transcript_written_ms"] -= 3600 * 1000
    opened(lab), bound(lab), round_starts(lab, 100)
    lab.watch("report-to", "devops#1")
    lab.words["devops#1"] = "shell"
    lab.watch("add", "--owner", "proj#1", "--send")
    for _ in range(24):
        lab.ev(0, "step.note", step={"id": "s1", "text": "at work"})
        assert lab.tick(5 * MIN) == []
    lab.executor_end(0)
    sent = [m for _ in range(4) for m in lab.tick(5 * MIN)]
    assert [m["to"] for m in sent] == ["proj#7"], sent


def the_plan_mode_is_missing(lab, mode):
    """the bundle commands are not there either: the lane is read as one without the mode"""
    bundles(lab, mode)
    conf = lab.project / ".claude/rotation/rotation.conf"
    conf.write_text(f"ROTATION_CONF_KERNEL=1\nROTATION_BUNDLE_MODE={mode}\n")
    expect(lab, "manager", "recover")


def both(case):
    made = []
    for mode in ("observe", "enforce"):
        f = lambda lab, mode=mode: case(lab, mode)  # noqa: E731
        f.__name__ = f"{case.__name__}[{mode}]"
        made.append(f)
    return made


HELPING = ("bundles", "opened", "bound", "round_starts", "closed_round", "expect", "reviewer", "transcript", "both",
           "round_beside_a_review", "names_the_review")
run([f for k, v in list(globals().items()) if callable(v) and getattr(v, "__module__", "") == "__main__" and k not in HELPING
     and (len(sys.argv) < 2 or k in sys.argv[1:]) for f in both(v)])
