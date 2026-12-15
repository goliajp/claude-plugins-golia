"""Exercise racing submissions via event.sh and the actual file lock."""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time


bin_dir, state, scratch = map(Path, sys.argv[1:])
event_log = state / "events.jsonl"
python = sys.executable


def event(*args, env=None):
    return subprocess.Popen(["bash", str(bin_dir / "event.sh"), *args], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def register(generation, actor, step):
    process = event("agent.start", f"agent.name={actor}", f"agent.id={actor}", "agent.role=reviewer",
                    "agent.review.family=codex", "agent.review.type=reviewer", f"agent.review.dispatch={generation}",
                    f"agent.review.step={step}", "agent.review.attempt=int:1")
    output = process.communicate(timeout=30)
    assert process.returncode == 0, output


def result(generation, actor, step, env=None):
    return event("review.result", f"review.dispatch={generation}", f"review.step={step}",
                 "review.try=int:1", f"review.reviewer={actor}", "review.verdict=fail", "review.points=int:1", env=env)


def records(generation):
    return [row for row in map(json.loads, event_log.read_text().splitlines())
            if any((row.get(key) or {}).get("dispatch") == generation for key in ("review", "reviewRejection"))]


register("race-duplicate", "race-id", "s-race")
with event_log.open("a") as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    first = result("race-duplicate", "race-id", "s-race")
    second = result("race-duplicate", "race-id", "s-race")
for process in (first, second):
    process.communicate(timeout=30)
assert sorted((first.returncode, second.returncode)) == [0, 2]
duplicate = records("race-duplicate")
assert sorted((row["kind"] for row in duplicate)) == ["review.rejected", "review.result"]
assert any(row.get("reviewRejection", {}).get("class") == "duplicate" for row in duplicate)
assert all(row["rotationId"] == "r-review" for row in duplicate)

register("race-round", "handover-id", "s-handover")
wrapper = scratch / "review-wrapper"
wrapper.mkdir()
ready = scratch / "review-append-ready"
shim = wrapper / "python3"
shim.write_text('#!/usr/bin/env bash\n'
                'case "$1" in */event_json.py) : > "$REVIEW_RACE_READY" ;; esac\n'
                'exec "$REVIEW_RACE_PYTHON" "$@"\n')
shim.chmod(0o755)
env = dict(os.environ, PATH=f"{wrapper}:{os.environ['PATH']}", REVIEW_RACE_READY=str(ready), REVIEW_RACE_PYTHON=python)
with event_log.open("a") as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    blocked = result("race-round", "handover-id", "s-handover", env)
    until = time.monotonic() + 15
    while not ready.is_file() and time.monotonic() < until:
        time.sleep(0.02)
    assert ready.is_file(), "review writer never reached the append process"
    (state / "rotation.current").write_text("r-handover\n")
output = blocked.communicate(timeout=30)
assert blocked.returncode == 2, output
handover = records("race-round")
assert len(handover) == 1 and handover[0]["kind"] == "review.rejected", handover
assert handover[0]["rotationId"] == "r-review", handover
assert handover[0]["reviewRejection"]["class"] == "round-changed", handover
