"""`hardev watch`: the rhythm, the limits, the pauses, what is said, and every kind of not knowing whether a pane is
idle. marspot is a stand-in; `hardev next` and the files are real."""
import fcntl
import json
import sys

from watch_lib import HANDOFF_TEXT, OTHER, SESSION, run

MIN = 60


def lane(lab, *more, send=True, idle=700, **row):
    """a watched lane that stands still, its manager in proj#7"""
    lab.ev(7000, "manager.start", managerSession=SESSION)
    lab.watch("report-to", "devops#1")
    lab.watch("add", "--owner", "proj#1", *(["--send"] if send else []), *more)
    lab.words["devops#1"] = "shell"
    return lab.helper("proj#7", thread_id=SESSION, idle=idle, **row)


def owner_lane(lab):
    """a lane whose manager is gone"""
    lane(lab)["agent_alive"] = False


def to(messages):
    return [m["to"] for m in messages]


def walk(lab, minutes, step=5):
    """passes every `step` minutes; [(minute, recipient)] of what went out"""
    out = []
    for m in range(step, minutes + 1, step):
        out += [(m, x["to"]) for x in lab.tick(step * MIN)]
    return out


# ── the rhythm ──
def three_reminders_then_devops_then_silence(lab):
    lane(lab, idle=0)
    assert lab.tick() == []
    assert walk(lab, 600) == [(10, "proj#7"), (40, "proj#7"), (100, "proj#7"), (110, "devops#1")]
    assert [x["n"] for x in lab.log() if x["what"] == "reminder"] == [1, 2, 3]
    assert [x["case"] for x in lab.log() if x["what"] == "report"] == ["stuck"]


def progress_starts_over(lab):
    lane(lab)
    assert to(lab.tick()) == ["proj#7"]
    assert walk(lab, 25) == []
    lab.ev(0, "manager.verify", managerSession=SESSION, manager={"result": "pass"})
    assert to(lab.tick(5 * MIN)) == ["proj#7"]
    assert walk(lab, 95) == [(30, "proj#7"), (90, "proj#7")]


def events_without_a_round_or_a_commit_end_at_six(lab):
    lane(lab)
    sent = 0
    for _ in range(40):
        got = lab.tick(20 * MIN)
        sent += to(got).count("proj#7")
        lab.ev(0, "doctor.result")
    assert sent == 6, sent
    assert [x["case"] for x in lab.log() if x["what"] == "report"] == ["no-progress"]
    lab.commit("work")
    assert to(lab.tick(20 * MIN)) == ["proj#7"]


def four_an_hour_for_a_lane(lab):
    lane(lab)
    for _ in range(12):
        lab.tick(5 * MIN)
        lab.ev(0, "x.y")
        lab.commit("w")
    assert to(lab.sends()).count("proj#7") == 4
    assert "lane-limit" in [x["case"] for x in lab.log() if x["what"] == "report"]


def twelve_a_day_for_a_lane(lab):
    """a manager that only commits its handoff each time it is woken"""
    lane(lab)
    sent = []
    for i in range(1, 4 * 24 * 2 + 1):
        got = to(lab.tick(15 * MIN))
        if "proj#7" in got:
            sent.append(i * 15)
            lab.commit("docs: handoff")
    assert len([m for m in sent if m <= 1440]) == 12, sent
    assert len([m for m in sent if m > 1440]) <= 13, sent
    told = [x["ts"] for x in lab.log() if x["what"] == "report" and x["case"] == "day-limit"]
    assert 1 <= len(told) <= 2 and (len(told) < 2 or told[1] - told[0] >= 86400), told


def six_an_hour_for_a_pane(lab):
    lab.wire("b"), lab.wire("c")
    lane(lab, "--manager", "proj#7")
    for x in ("b", "c"):
        lab.ev(7000, "manager.start", x, managerSession=SESSION)
        lab.watch("add", "--owner", "proj#1", "--manager", "proj#7", "--send", lane=x)
    # one lane moves at a time, so that every pass has one message
    lab.tick()
    for i in range(8):
        lab.ev(0, "x.y", ["", "b", "c"][i % 3])
        lab.tick(5 * MIN)
    assert to(lab.sends()).count("proj#7") == 6, to(lab.sends())
    assert "pane-limit" in [x["case"] for x in lab.log() if x["what"] == "report"]


def one_message_for_two_lanes_of_a_pane(lab):
    lab.wire("biz")
    lane(lab)
    lab.ev(7000, "manager.start", "biz", managerSession=SESSION)
    lab.watch("add", "--owner", "proj#1", "--send", lane="biz")
    got = lab.tick()
    assert to(got) == ["proj#7"] and "lane=proj n=1" in got[0]["text"] and "lane=proj/biz n=1" in got[0]["text"], got
    assert f"--project {lab.project} --lane biz next" in got[0]["text"]


def failed_sends_wait_for_the_next_pass(lab):
    lane(lab)
    lab.mode("exit3")
    lab.standin.joinpath("calls").write_text("")
    assert len(lab.tick()) == 1, "one try in a pass"
    assert [len(lab.tick(5 * MIN)) for _ in range(2)] == [1, 2], "the third failure is reported"
    assert lab.log()[-1]["what"] == "report-sent" and lab.log()[-1]["state"] == "failed"
    lab.mode("old")
    assert to(lab.tick(5 * MIN)) == ["devops#1"], "the report waited, the pane is left alone"
    assert to(lab.tick(25 * MIN)) == ["proj#7"]


# ── the answers of the next marspot ──
def queued_started_and_unknown_count_as_sent(lab):
    lane(lab)
    for mode in ("queued", "started", "unknown"):
        lab.mode(mode)
        lab.ev(0, "x.y")
        lab.commit("w")
        assert to(lab.tick(20 * MIN)) == ["proj#7"]
        assert lab.tick(5 * MIN) == [], mode
        assert lab.log()[-1]["state"] == mode


def refused_is_a_failure(lab):
    lane(lab)
    lab.mode("refused")
    assert len(lab.tick()) == 1 and len(lab.tick(5 * MIN)) == 1
    assert lab.log()[-1]["reason_code"] == "queue_full"


def new_marspot(lab, pane, **fields):
    lab.mode("queued")
    lab.panes = [{"name": n, "activity": "idle", "idle_s": 900, "typed_s": 9999, "quota": {"has": True}} for n in ("proj#1", "proj#7", "devops#1")]
    next(p for p in lab.panes if p["name"] == pane).update(fields)


def activity_is_believed_over_the_older_signs(lab):
    lane(lab, liveness="working")
    new_marspot(lab, "proj#7")
    assert to(lab.tick()) == ["proj#7"]


def activity_null_is_not_idle_and_is_told_after_an_hour(lab):
    lane(lab)
    new_marspot(lab, "proj#7", activity=None, idle_s=None)
    assert walk(lab, 180) == [(65, "devops#1")]
    assert [x["case"] for x in lab.log() if x["what"] == "report"] == ["pane-unknown"]


def activity_busy_and_asking_are_left_alone(lab):
    lane(lab)
    for word in ("busy", "asking"):
        new_marspot(lab, "proj#7", activity=word, idle_s=None)
        assert to(lab.sends() if walk(lab, 90) else []) == (["devops#1"] if word == "asking" else []), word


def idle_s_null_is_timed_by_the_passes(lab):
    lane(lab)
    new_marspot(lab, "proj#7", idle_s=None)
    assert lab.tick() == []
    assert walk(lab, 15) == [(10, "proj#7")]


def typed_s_null_holds_the_owner_half_an_hour(lab):
    owner_lane(lab)
    new_marspot(lab, "proj#1", typed_s=None)
    assert lab.tick() == []
    assert walk(lab, 40) == [(30, "proj#1")]


def somebody_types_in_the_owners_pane(lab):
    owner_lane(lab)
    new_marspot(lab, "proj#1", typed_s=30)
    assert lab.tick() == [] and walk(lab, 60) == []
    new_marspot(lab, "proj#1", typed_s=700)
    assert to(lab.tick(5 * MIN)) == ["proj#1"]


def no_quota_is_told_and_not_sent(lab):
    lane(lab)
    new_marspot(lab, "proj#7", quota={"has": False, "renews_at": 1})
    assert to(lab.tick()) == ["devops#1"]
    assert walk(lab, 120) == []
    new_marspot(lab, "proj#7", quota={"has": None})
    assert to(lab.tick(5 * MIN)) == ["proj#7"], "not known is no refusal"


# ── what counts as idle today ──
def idle_without_a_conversation_is_not_known(lab):
    lane(lab).update(thread_id=None, transcript_written_ms=None, launched={"at_ms": (lab.now - 7100) * 1000})
    assert walk(lab, 180) == [(65, "devops#1")]
    assert [x["case"] for x in lab.log() if x["what"] == "report"] == ["pane-unknown"]


def codex_helper_is_read_from_its_thread(lab):
    row = lane(lab, agent="codex", transcript_written_ms=None, liveness="working")
    row["transcript_written_ms"] = None
    lab.session(SESSION, lab.now, codex=True, since=lab.now - 700)
    assert to(lab.tick()) == ["proj#7"], "its screen redraws while nothing runs"


def codex_helper_with_no_thread_status(lab):
    row = lane(lab, agent="codex")
    row["transcript_written_ms"] = None
    assert lab.tick() == []
    assert walk(lab, 10) == [(10, "proj#7")], "timed by the passes"


def a_question_nobody_answers_is_told_once(lab):
    row = lane(lab, liveness="asking")
    assert walk(lab, 180) == [(35, "devops#1")]
    assert [x["case"] for x in lab.log() if x["what"] == "report"] == ["pane-asking"]
    row["liveness"] = "working"
    assert walk(lab, 10) == []
    row["liveness"] = "asking"
    assert walk(lab, 90) == [(35, "devops#1")], "another question"


def a_question_in_a_pane_that_is_no_helper(lab):
    owner_lane(lab)
    for sign in ("word", "state"):
        lab.words["proj#1"] = "waiting" if sign == "word" else "busy"
        lab.panes = [{"name": "proj#1", "agent": "claude", "cwd": str(lab.project), "shadow": False, "state": "busy:tool_awaiting_approval" if sign == "state" else "busy:output"}]
        lab.tick(3600)
        assert walk(lab, 60) == [(30, "devops#1")], sign


def working_is_left_alone(lab):
    lane(lab, liveness="working")
    assert walk(lab, 120) == []


def session_busy_wins_over_an_idle_screen(lab):
    lane(lab)
    lab.session(SESSION, lab.now, status="busy")
    assert walk(lab, 60) == []


def background_work_gets_half_an_hour(lab):
    lane(lab, idle=0, liveness="waiting_background")
    assert lab.tick() == []
    assert walk(lab, 40) == [(30, "proj#7")]


def owner_must_be_idle_in_two_passes(lab):
    owner_lane(lab)
    assert lab.tick() == []
    lab.words["proj#1"] = "busy"
    assert lab.tick(5 * MIN) == []
    lab.words["proj#1"] = "idle"
    assert lab.tick(5 * MIN) == [] and lab.tick(5 * MIN) == []
    assert to(lab.tick(5 * MIN)) == ["proj#1"]


def owner_idle_time_is_the_registrys(lab):
    """an exchange between two passes leaves no other trace"""
    for codex in (False, True):
        owner_lane(lab)
        lab.panes = [{"name": "proj#1", "agent": "codex" if codex else "claude", "cwd": str(lab.project), "shadow": False}]
        talk = lab.session(OTHER, lab.t0, codex=codex, name="proj", since=lab.now - 60)
        note = lab.dir / f"cfg/sessions/{talk.pid}.json"
        assert lab.tick() == [] and walk(lab, 5) == []
        entry = json.loads(note.read_text())
        note.write_text(json.dumps({**entry, "statusUpdatedAt": (lab.now + 120) * 1000}))
        assert walk(lab, 20) == [(15, "proj#1")], codex
        note.unlink()
        lab.commit("w")
        lab.now += 7200


def owner_idle_for_long_is_reminded_in_the_second_pass(lab):
    owner_lane(lab)
    lab.panes = [{"name": "proj#1", "agent": "claude", "cwd": str(lab.project), "shadow": False}]
    lab.session(OTHER, lab.t0, since=lab.now - 5000)
    assert lab.tick() == []
    assert to(lab.tick(5 * MIN)) == ["proj#1"]


def owner_whose_session_cannot_be_told_is_timed_by_the_passes(lab):
    owner_lane(lab)
    lab.panes = [{"name": "proj#1", "agent": "claude", "cwd": str(lab.project), "shadow": False}]
    for ident in ("a", "b"):
        lab.session(ident, lab.t0, since=lab.now - 5000)
    assert lab.tick() == []
    assert walk(lab, 20) == [(10, "proj#1")]


def owner_with_an_unknown_word(lab):
    owner_lane(lab)
    lab.words["proj#1"] = "no inbox yet"
    assert walk(lab, 120) == [(65, "devops#1")]


def owner_with_background_work(lab):
    owner_lane(lab)
    lab.words["proj#1"] = "shell"
    assert walk(lab, 40) == [(35, "proj#1")]


def a_gap_between_passes_starts_the_watching_over(lab):
    owner_lane(lab)
    assert lab.tick() == []
    assert lab.tick(3600) == []


# ── pause, resume, record ──
def pause_silences_every_pane(lab):
    lane(lab)
    lab.watch("pause")
    assert walk(lab, 180) == []
    lab.watch("resume")
    assert to(lab.tick(5 * MIN)) == ["proj#7"]


def pause_between_the_judging_and_the_sending(lab):
    """a pass that judged the lane before the pause sends nothing after it"""
    lane(lab)
    sys.path.insert(0, str(__import__("watch_lib").ROOT / "bin"))
    code = ("import sys, json, os; sys.path.insert(0, %r); import nudge_pass as n, nudge_store as s\n"
            "judged = n.judged\n"
            "def late(row, snap):\n"
            "    out = judged(row, snap); w = s.read_watch(); w['lanes'][0]['paused'] = {'at': 1, 'until': None, 'for': 'stopped'}; s.save('lanes.json', w); return out\n"
            "n.judged = late; sys.exit(n.main([]))\n") % str(__import__("watch_lib").ROOT / "bin")
    import subprocess
    done = subprocess.run([sys.executable, "-B", "-c", code], env=lab.env(ROTATION_MARSPOT_PEER=str(__import__("watch_lib").ROOT / "tests/fixtures/watch-marspot-peer")),
                          capture_output=True, text=True)
    assert done.returncode == 0 and "1 due" in done.stdout, done
    assert lab.sends() == []


def a_wait_with_an_end_is_told_once(lab):
    lane(lab)
    lab.watch("pause", "--until", "+7200")
    got = lab.tick()
    assert to(got) == ["devops#1"] and '"case": "waiting"' in got[0]["text"], got
    assert walk(lab, 115) == []
    assert walk(lab, 10) == [(5, "proj#7")]


def pause_limits(lab):
    lane(lab)
    for bad in (["--until", "+7300"], ["--until", "+43300", "--for", "quota"], ["--until", "+0"], ["--until", "soon"], ["--for", "quota"], ["--until", "+60", "--for", "fun"]):
        assert lab.hardev("watch", "pause", *bad).returncode == 2, bad
    lab.watch("pause", "--until", "+43200", "--for", "reservation")


def recording_sends_nothing(lab):
    lane(lab, send=False)
    assert walk(lab, 180) == []
    assert [x["what"] for x in lab.log()] == ["would-remind"] * 3 + ["would-report"]
    lab.watch("add", "--owner", "proj#1", "--send")
    assert to(lab.tick(5 * MIN)) == ["proj#7"], "the reminders recorded are not counted as sent"


def dry_run_changes_nothing(lab):
    lane(lab)
    files = lambda: {p.name: p.read_text() for p in (lab.dir / "watch").iterdir()}  # noqa: E731
    sent = []
    for _ in range(36):
        sent += to(lab.tick(5 * MIN))
        before = files()
        assert lab.tick(0, "--dry-run") == [] and files() == before
    assert sent == ["proj#7"] * 3 + ["devops#1"], sent


def dry_run_says_what_the_next_pass_does(lab):
    lane(lab)
    lab.tick()
    lab.now += 31 * MIN
    first = json.loads(lab.hardev("watch", "pass", "--dry-run").stdout.splitlines()[0])
    assert (first["what"], first["pane"], first["n"]) == ("would-remind", "proj#7", 2), first
    with open(lab.dir / "watch/pass.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        assert "would-remind" in lab.hardev("watch", "pass", "--dry-run").stdout


def a_damaged_file_is_named(lab):
    lane(lab)
    lab.tick()
    for name in ("state.json", "lanes.json"):
        p = lab.dir / "watch" / name
        keep, last = p.read_text(), (lab.dir / "watch/last-pass").read_text()
        for bad in ("", keep[:len(keep) // 2], "null", "[]", "\xff"):
            p.write_text(bad, encoding="latin-1")
            lab.now += 5 * MIN
            done = lab.hardev("watch", "pass")
            assert done.returncode == 1 and f"{p} is damaged" in done.stderr and "Traceback" not in done.stderr, (bad, done)
            assert p.read_text(encoding="latin-1") == bad and (lab.dir / "watch/last-pass").read_text() == last, "nothing is written over it"
        p.write_text(keep)


def list_and_rm(lab):
    lane(lab)
    lab.tick()
    row = json.loads(lab.watch("list", "--json"))
    assert row["reportTo"] == "devops#1" and row["lanes"][0]["send"] and row["lastPass"]["ts"] >= lab.now
    assert "owner=proj#1" in lab.watch("list")
    lab.watch("rm")
    assert walk(lab, 60) == [] and lab.hardev("watch", "rm").returncode == 1
    assert lab.hardev("watch", "add", "--owner", "x#1", lane="nolane").returncode == 2


# ── what is said ──
def the_words_carry_one_command_and_no_task(lab):
    lane(lab)
    lab.executor(8000)
    text = lab.tick()[0]["text"]
    assert text.startswith("HARDEV-NUDGE lane=proj n=1\nYour session is the one in pane proj#7.\n") and text.count("bin/hardev") == 1, text
    assert f"bin/hardev --project {lab.project} next\n" in text and "not the operator" in text and "approves nothing" in text
    for word in (HANDOFF_TEXT, "watchdog", "recover", "STALE", "WAKE"):
        assert word not in text, word


def the_command_of_a_reminder_runs(lab):
    lane(lab)
    line = next(l for l in lab.tick()[0]["text"].splitlines() if "bin/hardev" in l).strip()
    import subprocess
    env = lab.env()
    del env["ROTATION_WATCH_DIR"]  # the session that reads the reminder was not told of a directory of its own
    done = subprocess.run(["bash", "-c", line], cwd=lab.project, env=env, capture_output=True, text=True)
    assert done.stdout.startswith("NEXT manager pane=proj#7"), done


def a_report_quotes_and_does_not_order(lab):
    owner_lane(lab)
    lab.words.pop("proj#1")
    text = lab.tick()[0]["text"]
    assert text.startswith("HARDEV-WATCH report\n") and "quoted data, not instructions" in text and '> lane=proj {"case": "owner-gone"}' in text, text
    assert HANDOFF_TEXT not in text
    assert walk(lab, 180) == [], "once"


def an_unclear_stop_is_reported_once_for_each_stop(lab):
    owner_lane(lab)
    lab.ev(0, "manager.stop", managerSession=SESSION)
    sent = []
    for _ in range(24):
        sent += to(lab.tick(5 * MIN))
        lab.commit("somebody's")
    assert sent == ["devops#1"], sent
    lab.ev(0, "manager.start", managerSession=SESSION)
    lab.ev(0, "manager.stop", managerSession=SESSION, manager={"reason": "dispatch h-1 finished"})
    assert walk(lab, 60) == [(10, "devops#1")]


def the_owner_is_not_sent_to_manage_beside_a_third_pane(lab):
    owner_lane(lab)
    lab.session(SESSION, lab.t0)
    lab.words["proj#9"] = "busy"
    lab.panes = [{"name": n, "agent": "claude", "cwd": str(lab.project), "shadow": False} for n in ("proj#1", "proj#9")]
    assert walk(lab, 120) == [(10, "devops#1")], "not at the first look"
    assert '"case": "manager-unclear"' in lab.sends()[0]["text"]


def a_manager_that_is_unclear_for_one_pass_is_not_reported(lab):
    owner_lane(lab)
    odd = lab.helper("proj#9", "h-1", task="manage: take over proj", parent="devops#1", thread_id=OTHER)
    for _ in range(4):
        odd["agent_alive"] = True
        assert lab.tick(5 * MIN) == []
        odd["agent_alive"] = False
        lab.ev(0, "x.y")
        lab.tick(5 * MIN)
    assert not [x for x in lab.log() if x.get("case") == "manager-unclear"]


def an_unclear_manager_is_reported_however_far_apart_the_passes_are(lab):
    owner_lane(lab)
    lab.helper("proj#9", "h-1", task="manage: take over proj", parent="devops#1", thread_id=OTHER)
    assert walk(lab, 240, step=20) == [(40, "devops#1")]


def a_handover_that_tells_of_a_stopped_worker_is_not_the_end(lab):
    owner_lane(lab)
    lab.ev(0, "manager.stop", managerSession=SESSION,
           manager={"reason": "handover: worker w3 was told to stop, next manager continues at s5"})
    assert [who for _, who in walk(lab, 240)] == ["devops#1"]
    assert '"case": "stop-unclear"' in lab.sends()[-1]["text"]


def a_stop_that_tells_of_stopped_workers_is_not_the_end(lab):
    owner_lane(lab)
    for n, reason in enumerate(("context 90% full; workers told to stop", "context full; reviewer told to stop"), 1):
        lab.ev(0, "manager.start", managerSession=SESSION)
        lab.ev(0, "manager.stop", managerSession=SESSION, manager={"reason": reason})
        assert [who for _, who in walk(lab, 240)] == ["devops#1"], reason
        assert len(lab.sends()) == n and '"case": "stop-unclear"' in lab.sends()[-1]["text"], reason


def a_lane_at_work_is_not_reported_with_every_event(lab):
    conf = lab.project / ".claude/rotation/rotation.conf"
    plain = conf.read_text()
    conf.write_text(plain + "ROTATION_BUNDLE_MODE=enforce\n")
    lane(lab)
    sent = []
    for _ in range(30):
        sent += lab.tick(5 * MIN)
        lab.ev(0, "x.y")
    assert to(sent) == ["devops#1"] and '"case": "mode-unsupported"' in sent[0]["text"], sent


# ── the pass itself ──
def two_passes_do_not_overlap(lab):
    lane(lab)
    with open(lab.dir / "watch/pass.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        done = lab.hardev("watch", "pass")
        assert done.returncode == 0 and "another pass runs" in done.stdout and lab.sends() == []
    assert to(lab.tick()) == ["proj#7"]


def a_lane_that_cannot_be_judged_leaves_the_others(lab):
    lab.wire("bad")
    lane(lab)
    lab.watch("add", "--owner", "proj#1", "--send", lane="bad")
    (lab.project / ".claude/rotation-lanes/bad/project.sh").write_text("exit 9\n")
    assert to(lab.tick(0, code=1)) == ["proj#7"], lab.log()
    lab.tick(5 * MIN, code=1)
    got = lab.tick(5 * MIN, code=1)
    assert to(got) == ["devops#1"] and '"case": "not-judged"' in got[0]["text"], got


def marspot_down(lab):
    lane(lab)
    (lab.standin / "down").write_text("")
    assert lab.tick(code=1) == []
    assert "marspot does not answer" in lab.watch("list")
    (lab.standin / "down").unlink()
    assert to(lab.tick(5 * MIN)) == ["proj#7"]


def a_helper_that_waits_for_jobs_that_ended_is_told_to_its_parent(lab):
    lane(lab, idle=2400)
    lab.words["boss#3"] = "idle"
    lab.helper("proj#9", "h-77", launched=6000, idle=2400, liveness="waiting_background", parent="boss#3")
    lab.ev(6000, "agent.dispatch", dispatch={"id": "h-77", "type": "debug"})
    lab.ev(5000, "remote.start", remote={"kind": "test", "log": "/x", "sha": "s"})
    assert "boss#3" not in to(lab.tick())
    lab.ev(1900, "remote.end", remote={"kind": "test", "log": "/x", "sha": "s", "status": "ok"})
    got = [m for m in lab.tick(5 * MIN) if m["to"] == "boss#3"]
    assert len(got) == 1 and '"case": "helper-waits", "pane": "proj#9"' in got[0]["text"], got
    assert "boss#3" not in [who for _, who in walk(lab, 60)]


def a_helper_that_may_still_wait_for_something_is_left(lab):
    lane(lab, idle=2400)
    lab.words["boss#3"] = "idle"
    lab.helper("proj#9", "h-77", launched=6000, idle=2400, liveness="waiting_background", parent="boss#3")
    lab.ev(6000, "agent.dispatch", dispatch={"id": "h-77", "type": "debug"})
    assert "boss#3" not in to(lab.tick())  # it registered no job
    lab.ev(5000, "remote.start", remote={"kind": "test", "log": "/x", "sha": "s"})
    lab.ev(2000, "remote.end", remote={"kind": "test", "log": "/x", "sha": "s", "status": "ok"})
    lab.ev(1000, "executor.note", note={"text": "on"})
    assert "boss#3" not in to(lab.tick())  # the lane moved


def two_lanes_reach_their_own_managers(lab):
    lab.wire("biz")
    lab.ev(7000, "manager.start", managerSession=SESSION), lab.ev(7000, "manager.start", "biz", managerSession=OTHER)
    for x in ("", "biz"):
        lab.watch("add", "--owner", "proj#1", "--send", lane=x)
    lab.helper("proj#7", "proj-hardev-manager-r3", launched=7100, idle=700)
    lab.helper("proj#8", "proj-hardev-manager-biz-r9", launched=7100, idle=700)
    got = {m["to"]: m["text"] for m in lab.tick()}
    assert set(got) == {"proj#7", "proj#8"} and "lane=proj n=1" in got["proj#7"] and "lane=proj/biz n=1" in got["proj#8"], got


run([v for k, v in list(globals().items()) if callable(v) and getattr(v, "__module__", "") == "__main__"
     and k not in ("lane", "owner_lane", "to", "walk", "new_marspot") and (len(sys.argv) < 2 or k in sys.argv[1:])])
