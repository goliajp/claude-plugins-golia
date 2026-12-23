"""Exercise both review races and an append implementation with the flock removed."""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time


bin_dir, state, scratch = map(Path, sys.argv[1:4])
scenario = sys.argv[4]
without_lock = sys.argv[5:] == ["--without-lock"]
event_log = state / "events.jsonl"
original = (state / "rotation.current").read_text().strip()
probe = scratch / "review-append-probe.py"
wrapper = scratch / f"review-wrapper-{scenario}-{without_lock}"
wrapper.mkdir()
shim = wrapper / "python3"
shim.write_text('#!/usr/bin/env bash\n'
                'case "$1" in */event_json.py) exec "$REVIEW_RACE_PYTHON" "$REVIEW_RACE_PROBE" "$@" ;; esac\n'
                'exec "$REVIEW_RACE_PYTHON" "$@"\n')
shim.chmod(0o755)
probe.write_text(r'''
import fcntl, os, sys
from pathlib import Path

source = Path(sys.argv.pop(1))
sys.argv[0] = str(source)
sys.path[0] = str(source.parent)
marker = os.environ["REVIEW_RACE_READY"]

def actual_lock(fd):
    Path(marker + ".trying").touch()
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        Path(marker + ".blocked").touch()
        fcntl.flock(fd, fcntl.LOCK_EX)
    Path(marker + ".acquired").touch()

def removed_lock(fd):
    Path(marker + ".trying").touch()
    Path(marker + ".acquired").touch()

text = source.read_text()
line = "fcntl.flock(fd, fcntl.LOCK_EX)"
assert text.count(line) == 1
replacement = "removed_lock(fd)" if os.environ.get("REVIEW_RACE_WITHOUT_LOCK") == "1" else "actual_lock(fd)"
if marker.endswith("/second-failure"):
    replacement += "\nwhile not Path(marker + '.release').exists(): __import__('time').sleep(0.01)"
exec(compile(text.replace(line, replacement), str(source), "exec"))
''')
names = ("first", "second") if scenario == "duplicate" else ("handover",)
generation = f"race-{scenario}-{without_lock}"
actor = f"actor-{generation}"
step = f"step-{generation}"


def event(*args, env=None):
    return subprocess.Popen(["bash", str(bin_dir / "event.sh"), *args], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def probed(marker, *args, payload=None):
    env = dict(os.environ, PATH=f"{wrapper}:{os.environ['PATH']}", REVIEW_RACE_READY=str(marker),
               REVIEW_RACE_PROBE=str(probe), REVIEW_RACE_PYTHON=sys.executable,
               REVIEW_RACE_WITHOUT_LOCK="1" if without_lock else "0")
    process = subprocess.Popen(["bash", *args], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    if payload:
        process.stdin.write(json.dumps(payload))
    process.stdin.close()
    process.stdin = None
    return process


def result(marker):
    return probed(marker, str(bin_dir / "event.sh"), "review.result", f"review.dispatch={generation}", f"review.step={step}",
                  "review.try=int:1", f"review.reviewer={actor}", "review.verdict=fail", "review.points=int:1", "review.sha=HEAD")


def observe_blocked(process, marker):
    trying, blocked, acquired = (Path(f"{marker}.{status}") for status in ("trying", "blocked", "acquired"))
    until = time.monotonic() + 15
    while not (blocked.exists() or acquired.exists()) and process.poll() is None and time.monotonic() < until:
        time.sleep(0.02)
    assert trying.exists(), f"{scenario}: review writer never reached event_json flock"
    assert blocked.exists() and not acquired.exists() and process.poll() is None, (
        f"{scenario}: review writer did not block while the parent held the append lock")


def checked_event(*args):
    process = event(*args)
    output = process.communicate(timeout=30)
    assert process.returncode == 0, output


def second_failure_before_done():
    checked_event("step.add", f"step.id={step}", "step.class=general", f"step.text=race {without_lock}")
    checked_event("step.start", f"step.id={step}")
    first = generation + "-first"
    for ident in (first, generation):
        checked_event("agent.start", f"agent.name={ident}", f"agent.id={ident}", "agent.role=reviewer",
                      "agent.review.family=codex", "agent.review.type=reviewer", f"agent.review.dispatch={ident}",
                      f"agent.review.step={step}", "agent.review.attempt=int:1")
    checked_event("review.result", f"review.step={step}", f"review.dispatch={first}", f"review.reviewer={first}",
                  "review.verdict=fail", "review.sha=HEAD", "review.points=int:1")
    marker = wrapper / "second-failure"
    second = probed(marker, str(bin_dir / "event.sh"), "review.result",
                    f"review.step={step}", f"review.dispatch={generation}", f"review.reviewer={generation}",
                    "review.verdict=fail", "review.sha=HEAD", "review.points=int:1")
    completion = None
    try:
        until = time.monotonic() + 15
        while not Path(f"{marker}.acquired").exists() and second.poll() is None and time.monotonic() < until:
            time.sleep(0.02)
        assert Path(f"{marker}.acquired").exists(), "second failure never acquired the append lock"
        done_marker = wrapper / "done"
        completion = probed(done_marker, str(bin_dir / "step.sh"), "done", step, "HEAD")
        observe_blocked(completion, done_marker)
    finally:
        Path(f"{marker}.release").touch()
        second_output = second.communicate(timeout=30)
        done_output = completion.communicate(timeout=30) if completion else None
    assert second.returncode == 0, second_output
    assert completion.returncode == 2 and "held for redesign" in done_output[1], done_output
    rows = [e for e in map(json.loads, event_log.read_text().splitlines()) if e.get("step", {}).get("id") == step]
    assert [(e["kind"]) for e in rows[-2:]] == ["step.redesign", "step.rejected"], rows


if scenario == "rework":
    second_failure_before_done()
    raise SystemExit


if scenario == "step-round":
    marker = wrapper / "step"
    try:
        with event_log.open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            process = probed(marker, str(bin_dir / "event.sh"), "step.add", f"step.id={step}", "step.text=race")
            observe_blocked(process, marker)
            (state / "rotation.current").write_text("r-handover\n")
        result = process.communicate(timeout=30)
        assert process.returncode == 2 and "rotation closed or changed" in result[1], result
    finally:
        (state / "rotation.current").write_text(original + "\n")
    raise SystemExit


if scenario == "hook":
    manager = event("manager.start", "managerSession=s1")
    assert manager.wait(timeout=10) == 0
    payload = {"session_id": "s1", "hook_event_name": "PreToolUse", "tool_name": "Agent",
               "tool_use_id": generation, "tool_input": {"subagent_type": "rotation:reviewer",
               "description": f"{step}#1 review",
               "prompt": f"Read {bin_dir.parent}/roles/reviewer.md first. fixture"}}
    dispatch = subprocess.run(["bash", str(bin_dir / "dispatch_hook.sh")],
                              input=json.dumps(payload), capture_output=True, text=True, timeout=15)
    assert dispatch.returncode == 0 and not dispatch.stdout, dispatch
    transcript = scratch / f"agent-{actor}.jsonl"
    transcript.write_text(json.dumps({"type": "assistant", "effort": "medium",
                                       "message": {"model": "claude-opus-5-6"}}) + "\n")
    transcript.with_suffix(".meta.json").write_text(json.dumps({"toolUseId": generation}))
    hook = {"session_id": "s1", "hook_event_name": "SubagentStop", "agent_id": actor,
            "agent_type": "rotation:reviewer", "agent_transcript_path": str(transcript)}
family = "claude" if scenario == "hook" else "codex"
registration = event("agent.start", f"agent.name={actor}", f"agent.id={actor}", "agent.role=reviewer",
                     f"agent.review.family={family}", "agent.review.type=reviewer", f"agent.review.dispatch={generation}",
                     f"agent.review.step={step}", "agent.review.attempt=int:1")
output = registration.communicate(timeout=30)
assert registration.returncode == 0, output
processes = []
try:
    with event_log.open("a") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        for name in names:
            marker = wrapper / name
            processes.append(probed(marker, str(bin_dir / "subagent_stop_hook.sh"), payload=hook)
                             if scenario == "hook" else result(marker))
        for process, name in zip(processes, names):
            observe_blocked(process, wrapper / name)
        if scenario in ("round", "hook"):
            (state / "rotation.current").write_text("r-handover\n")
finally:
    for process in processes:
        process.communicate(timeout=30)

rows = [row for row in map(json.loads, event_log.read_text().splitlines())
        if any((row.get(key) or {}).get("dispatch") == generation for key in ("review", "reviewRejection"))]
assert all(row["rotationId"] == original for row in rows)
if scenario == "duplicate":
    assert sorted(process.returncode for process in processes) == [0, 2]
    assert sorted(row["kind"] for row in rows) == ["review.rejected", "review.result"]
    assert any(row.get("reviewRejection", {}).get("class") == "duplicate" for row in rows)
elif scenario == "round":
    assert processes[0].returncode == 2 and len(rows) == 1
    assert rows[0]["kind"] == "review.rejected" and rows[0]["reviewRejection"]["class"] == "round-changed"
else:
    assert processes[0].returncode == 0 and len(rows) == 2, rows
    assert all(row["kind"] == "review.rejected" and row["reviewRejection"]["class"] == "late-end"
               and row["reviewRejection"]["observedRound"] == "r-handover" for row in rows)
    assert {row["reviewRejection"]["requestedKind"] for row in rows} == {"agent.end", "agent.verified"}
    assert not any(row.get("kind") in ("agent.end", "agent.verified") and
                   (row.get("dispatch") or row.get("check") or {}).get("id", (row.get("check") or {}).get("dispatch")) == generation
                   for row in map(json.loads, event_log.read_text().splitlines()))
(state / "rotation.current").write_text(original + "\n")
