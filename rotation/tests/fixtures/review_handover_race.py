"""Park real review and trigger processes immediately before or after event append."""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time


kernel, scratch = map(Path, sys.argv[1:3])
scenario = sys.argv[3]
repo = scratch / "repo"
state = scratch / "state"
verdicts = scratch / "verdicts"
events = state / "events.jsonl"
intent = repo / ".claude" / "autorun-intent"
origin = "r-race-origin"
if sys.argv[4:] == ["--without-effective-check"]:
    scratch.mkdir(parents=True)
    copy = scratch / "rotation"
    shutil.copytree(kernel.parent, copy)
    kernel = copy / "bin"
    source = kernel / "evidence_lib.py"
    guard = 'not any(e.get("id") == expected for e in effective)\n                     or '
    text = source.read_text()
    assert text.count(guard) == 1
    source.write_text(text.replace(guard, ""))
sys.dont_write_bytecode = True
sys.path.insert(0, str(kernel))
from review_accounting import Reviews  # noqa: E402
from step_lib import steps  # noqa: E402

fixture = dict(os.environ, ROTATION_PROJECT_DIR=str(repo), ROTATION_STATE_DIR=str(state),
               ROTATION_STAMP_DIR=str(scratch), ROTATION_VERDICT_DIR=str(verdicts))
processes = []
releases = []


def spawn(script, *args, payload=None, command="bash", env=None):
    task = subprocess.Popen([str(command), str(kernel / script), *args], env=env or fixture,
                            stdin=subprocess.PIPE if payload else subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    processes.append(task)
    if payload:
        task.stdin.write(json.dumps(payload))
        task.stdin.close()
        task.stdin = None
    return task


def take(task, expect=0):
    out, err = task.communicate(timeout=40)
    assert task.returncode == expect, (task.args, task.returncode, out, err)
    return out


def call(script, *args, payload=None, command="bash", expect=0):
    return take(spawn(script, *args, payload=payload, command=command), expect)


def rows():
    return [json.loads(line) for line in events.read_text().splitlines()]


def prepare():
    (repo / ".claude" / "rotation").mkdir(parents=True)
    state.mkdir()
    verdicts.mkdir()
    (state / "rotation.current").write_text(origin + "\n")
    subprocess.run(["git", "init", "-q", "-b", "develop", str(repo)], check=True)
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=fixture", "-c", "user.email=fixture@example.com",
                    "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "feat: fixture"], check=True)
    (scratch / "claude").symlink_to(shutil.which("bash"))
    shim = scratch / "python3"
    shim.write_text('#!/usr/bin/env bash\n'
                    'case "$1" in */event_json.py) exec "$RACE_PYTHON" "$RACE_PROBE" "$@" ;; esac\n'
                    'exec "$RACE_PYTHON" "$@"\n')
    shim.chmod(0o755)
    call("manager_log.sh", "start")


def dispatch(ident, role="reviewer"):
    return call("dispatch_hook.sh", payload={
        "session_id": "s1", "hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_use_id": ident,
        "tool_input": {"subagent_type": f"rotation:{role}", "description": "s-race#1 review",
                       "prompt": f"Read {kernel.parent}/roles/{role}.md first. {ident}"},
    })


def stop(ident, aid):
    transcript = scratch / f"{ident}-{aid}.jsonl"
    transcript.write_text(json.dumps({"type": "assistant", "effort": "medium",
                                       "message": {"model": "claude-opus-5-6"}}) + "\n")
    transcript.with_suffix(".meta.json").write_text(json.dumps({"toolUseId": ident}))
    return {"session_id": "s1", "hook_event_name": "SubagentStop", "agent_id": aid,
            "agent_type": "rotation:reviewer", "agent_transcript_path": str(transcript)}


def verdict(ident, aid):
    return ("review.result", "review.step=s-race", "review.try=int:1", f"review.reviewer={aid}",
            f"review.dispatch={ident}", "review.verdict=fail", "review.points=int:1", "review.sha=HEAD")


def park(script, *args, key, position="before", payload=None, command="bash"):
    marker = scratch / key
    release = marker.with_suffix(".release")
    releases.append(release)
    env = dict(fixture, PATH=f"{scratch}:{os.environ['PATH']}", RACE_PYTHON=sys.executable,
               RACE_PROBE=str(scratch / "probe.py"), RACE_MARKER=str(marker), RACE_POSITION=position)
    task = spawn(script, *args, payload=payload, command=command, env=env)
    limit = time.monotonic() + 25
    while not marker.exists() and task.poll() is None and time.monotonic() < limit:
        time.sleep(0.02)
    assert marker.exists() and task.poll() is None, (task.args, "did not reach the append boundary")
    return task, release


def close(rid):
    head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
    call("close_plan.sh", head, head, "--rid", rid)
    call("close_verdict_fill.sh", rid)
    return verdicts / f"{rid}.verdict.json"


def crossed_rounds():
    dispatch("origin-call")
    close(origin)
    call("trigger.sh", "hook", command=scratch / "claude")
    middle = intent.read_text().strip()
    middle_verdict = close(middle)
    original_verdict = middle_verdict.read_bytes()
    if scenario == "result":
        review, go_review = park("event.sh", *verdict("origin-call", "late-reviewer"), key="review")
    else:
        review, go_review = park("subagent_stop_hook.sh", key="review", payload=stop("origin-call", "late-reviewer"))
    if scenario == "intent":
        trigger, go_trigger = park("trigger.sh", "hook", key="trigger", position="after-end", command=scratch / "claude")
        ended = next(row for row in reversed(rows()) if row["kind"] == "rotation.end")
        assert ended["rotationId"] == middle and intent.read_text().strip() == middle
        observed = ended["next"]
        go_review.touch()
        take(review)
        go_trigger.touch()
        take(trigger)
        assert intent.read_text().strip() == observed
    else:
        call("trigger.sh", "hook", command=scratch / "claude")
        observed = intent.read_text().strip()
        go_review.touch()
        take(review, 2 if scenario == "result" else 0)
    assert len({origin, middle, observed}) == 3 and middle_verdict.read_bytes() == original_verdict
    raw = [row for row in rows() if row.get("reviewRejection", {}).get("dispatch") == "origin-call"]
    assert len(raw) == 1 and raw[0]["rotationId"] == origin and raw[0]["reviewRejection"]["observedRound"] == observed, raw
    latest = json.loads(close(observed).read_text())["results"]["reviewEvidence"]
    assert latest["completed"] == 0 and len(latest["rejected"]) == 1, latest
    assert latest["rejected"][0]["event"] == raw[0]["id"] and latest["rejected"][0]["originRound"] == origin
    assert f"original rotation `{origin}`" in (verdicts / f"{observed}.verdict.md").read_text()
    print(f"{scenario}: {origin} → {middle} → {observed}, current filled once with original rejection {raw[0]['id']}")


def retry_close():
    close(origin)
    trigger, resume = park("trigger.sh", "hook", key="first-close", position="interrupt-close", command=scratch / "claude")
    ended, = [e for e in rows() if e["kind"] == "rotation.end"]
    assert ended["rotationId"] == origin and not intent.exists()
    resume.touch()
    take(trigger, 2)
    call("trigger.sh", "hook", command=scratch / "claude")
    assert intent.read_text().strip() == ended["next"]
    assert [e for e in rows() if e["kind"] == "rotation.end"] == [ended]


def trusted_collision():
    dispatch("confirmed-first")
    dispatch("belated-same-id")
    late, go_late = park("subagent_stop_hook.sh", key="late", payload=stop("belated-same-id", "same-real"))
    call("subagent_stop_hook.sh", payload=stop("confirmed-first", "same-real"))
    call("event.sh", *verdict("confirmed-first", "same-real"))
    dispatch("independent")
    call("subagent_stop_hook.sh", payload=stop("independent", "independent-reviewer"))
    call("event.sh", *verdict("independent", "independent-reviewer"))
    assert '"permissionDecision": "deny"' in dispatch("worker-before-collision", "worker")
    go_late.touch()
    take(late)
    assert not dispatch("worker-after-collision", "worker")
    call("event.sh", *verdict("belated-same-id", "same-real"), expect=2)
    raw = rows()
    assert sum(row["kind"] == "step.redesign" for row in raw) == 1
    assert sum(row.get("check", {}).get("agentId") == "same-real" for row in raw) == 2
    evidence = json.loads(close(origin).read_text())["results"]["reviewEvidence"]
    for ident in ("confirmed-first", "belated-same-id"):
        entry = next(row for row in evidence["dispatches"] if row["dispatch"] == ident)
        assert entry["conflicts"] and not entry["declarationConflicts"] and not entry["results"], entry
    print("trusted: two actual checks conflict, original marker retained, enforcing dispatch now allowed")


def stale_receipt():
    call("step.sh", "add", "s-race", "--class", "general", "test")
    call("step.sh", "start", "s-race")
    head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
    call("step.sh", "done", "s-race", head)
    call("event.sh", "gate.end", f"gate.sha={head}", "gate.pass=int:1", "gate.fail=int:1", "gate.skip=int:0")
    # Keep an independent failure after the confirmed review reopens completion.
    call("event.sh", "step.fail", "step.id=s-race", "step.try=int:1", "step.evidence=failed gate")
    dispatch("shared-call")
    call("event.sh", "agent.start", "agent.name=primary", "agent.id=primary", "agent.role=reviewer",
         "agent.review.dispatch=shared-call", "agent.review.type=reviewer", "agent.review.family=claude",
         "agent.review.step=s-race", "agent.review.attempt=int:1")
    call("event.sh", *verdict("shared-call", "primary"))
    second, release = park("subagent_stop_hook.sh", key="second", payload=stop("shared-call", "secondary"))
    assert not any(row.get("check", {}).get("dispatch") == "shared-call" for row in rows())
    barrier = scratch / "recorded-conflict.json"
    callback = Path(__file__).with_name("review_arbiter_race_callback.py")
    command = shlex.join(map(str, (sys.executable, callback, kernel, events, origin, release, barrier)))
    primary = spawn("subagent_stop_hook.sh", payload=stop("shared-call", "primary"),
                    env=dict(fixture, ROTATION_AFTER_WRITE_CMD=command))
    first_out, first_err = primary.communicate(timeout=40)
    second_out, second_err = second.communicate(timeout=40)
    assert primary.returncode == second.returncode == 0, (first_out, first_err, second_out, second_err)
    assert barrier.exists(), "second check did not append between receipt emission and arbiter"
    before = json.loads(barrier.read_text())
    log = rows()
    checked = [row for row in log if row.get("check", {}).get("dispatch") == "shared-call"]
    assert [row["id"] for row in checked] == before["checks"], checked
    assert all(row["kind"] == "agent.verified" and row["rotationId"] == origin for row in checked), checked
    assert [row["check"]["agentId"] for row in checked] == ["primary", "secondary"], checked
    assert (state / "rotation.current").read_text().strip() == origin and not any(
        row["kind"] == "rotation.end" for row in log)
    assert [attempt["try"] for attempt in steps(log, origin)[(origin, "s-race")]["tries"]] == [1]
    ledger = Reviews(log, origin)
    review = next(row for row in ledger.report()["dispatches"] if row["dispatch"] == "shared-call")
    assert review["conflicts"] and set(review["observedReviewers"]) == {"primary", "secondary"}, review
    assert not any(row.get("id") == before["result"] for row in ledger.effective), ledger.effective
    advice = [line for line in (first_out + first_err + second_out + second_err).splitlines() if line.startswith("ARBITER ")]
    suggestions = [row for row in log if row["kind"] == "arbiter.suggest"]
    print(f"receipt: {origin}/s-race/1, {before['result']} invalidated by checks {before['checks']}; "
          f"ARBITER={len(advice)}, suggestions={len(suggestions)}")
    assert not advice and not suggestions, f"effective-result guard did not stop advice: {advice}, suggestions={len(suggestions)}"


prepare()
(scratch / "probe.py").write_text('''
import os, sys, time
from pathlib import Path

source = Path(sys.argv.pop(1))
sys.argv[0] = str(source)
sys.path[0] = str(source.parent)
marker = Path(os.environ["RACE_MARKER"])

def park():
    marker.touch()
    limit = time.monotonic() + 40
    while not marker.with_suffix(".release").exists() and time.monotonic() < limit:
        time.sleep(0.02)
    assert marker.with_suffix(".release").exists(), "append boundary was never released"

text = source.read_text()
if os.environ["RACE_POSITION"] == "before":
    line = "fcntl.flock(fd, fcntl.LOCK_EX)"
    assert text.count(line) == 1
    text = text.replace(line, "park()\\n" + line)
elif "kind=rotation.end" in sys.argv:
    assert text.count("os.close(fd)") == 1
    text = text.replace("os.close(fd)", "os.close(fd)\\npark()")
    if os.environ["RACE_POSITION"] == "interrupt-close":
        text = text.replace("\\npark()", "\\npark()\\nraise SystemExit(42)")
exec(compile(text, str(source), "exec"))
''')
try:
    if scenario == "trusted":
        trusted_collision()
    elif scenario == "receipt":
        stale_receipt()
    elif scenario == "retry-close":
        retry_close()
    else:
        crossed_rounds()
finally:
    for release in releases:
        release.touch()
    for task in processes:
        if task.poll() is None:
            task.communicate(timeout=45)
