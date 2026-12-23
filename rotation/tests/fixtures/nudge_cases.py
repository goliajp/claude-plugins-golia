"""`hardev watch`: the rhythm, the limits, the pauses, what is said, and every kind of not knowing whether a pane is
idle. marspot is a stand-in; `hardev next` and the files are real."""
import fcntl
import json
import sys

from watch_lib import HANDOFF_TEXT, SESSION, run

MIN = 60


def lane(lab, *more, idle=700, **row):
    """a watched lane that stands still, its manager in proj#7"""
    lab.ev(7000, "manager.start", managerSession=SESSION)
    lab.watch("report-to", "devops#1")
    lab.watch("add", "--owner", "proj#1", *more)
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


def recorded(lab, minutes, step=5):
    for _ in range(0, minutes, step):
        lab.tick(step * MIN)
    assert lab.sends() == []
    return [(x["what"], x.get("n") or x.get("case")) for x in lab.log()]


def three_reminders_then_a_report_then_silence(lab):
    lane(lab, idle=0)
    assert recorded(lab, 300) == [("would-remind", 1), ("would-remind", 2), ("would-remind", 3), ("would-report", "stuck")]
    text = lab.log()[0]["text"]
    assert text.count("bin/hardev") == 1 and HANDOFF_TEXT not in text, text


def progress_starts_over(lab):
    lane(lab)
    recorded(lab, 5)
    lab.ev(0, "manager.verify", managerSession=SESSION, manager={"result": "pass"})
    assert recorded(lab, 5) == [("would-remind", 1), ("would-remind", 1)]


def pause_records_nothing(lab):
    lane(lab)
    lab.watch("pause")
    assert recorded(lab, 180) == []
    lab.watch("resume")
    assert recorded(lab, 5) == [("would-remind", 1)]


def idle_without_a_conversation_is_not_known(lab):
    lane(lab).update(thread_id=None, transcript_written_ms=None, launched={"at_ms": (lab.now - 7100) * 1000})
    assert recorded(lab, 120) == [("would-report", "pane-unknown")]


def pause_limits(lab):
    lane(lab)
    for bad in (["--until", "+7300"], ["--until", "+43300", "--for", "quota"], ["--until", "+0"], ["--until", "soon"], ["--for", "quota"], ["--until", "+60", "--for", "fun"]):
        assert lab.hardev("watch", "pause", *bad).returncode == 2, bad
    lab.watch("pause", "--until", "+43200", "--for", "reservation")


def two_passes_do_not_overlap(lab):
    lane(lab)
    with open(lab.dir / "watch/pass.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        done = lab.hardev("watch", "pass")
        assert done.returncode == 0 and "another pass runs" in done.stdout and lab.log() == []
    assert recorded(lab, 5) == [("would-remind", 1)]


def dry_run_sends_nothing(lab):
    lane(lab)
    assert lab.tick(0, "--dry-run") == [] and lab.log()[-1]["what"] == "would-remind"


def list_and_rm(lab):
    lane(lab)
    lab.tick()
    row = json.loads(lab.watch("list", "--json"))
    assert row["reportTo"] == "devops#1" and not row["lanes"][0]["send"] and row["lastPass"]["ts"] >= lab.now
    assert "owner=proj#1" in lab.watch("list")
    lab.watch("rm")
    assert walk(lab, 60) == [] and lab.hardev("watch", "rm").returncode == 1
    assert lab.hardev("watch", "add", "--owner", "x#1", lane="nolane").returncode == 2


run([v for k, v in list(globals().items()) if callable(v) and getattr(v, "__module__", "") == "__main__"
     and k not in ("lane", "owner_lane", "recorded", "to", "walk") and (len(sys.argv) < 2 or k in sys.argv[1:])])
