#!/usr/bin/env bash
set -eu
TESTS="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$TESTS/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
unset ROTATION_PROJECT_DIR ROTATION_LANE
cd "$scratch"
git init -q
bash "$BIN/init.sh" --shims hardev >/dev/null
python3 - "$TESTS/fixtures/round_next_cases.json" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

cases = json.loads(Path(sys.argv[1]).read_text())
state = Path(".claude/rotation-state")
for case in cases:
    (state / "rotation.current").write_text(case["rid"] + "\n")
    events = "".join(json.dumps(row) + "\n" for row in case["events"])
    path = state / "events.jsonl"
    path.write_text(events)
    actual = subprocess.check_output(["bash", ".claude/rotation/round.sh", "next"], text=True).strip()
    assert actual == case["action"], (case["name"], case["action"], actual)
    assert path.read_text() == events, case["name"]
print(f"round_next_self_test: {len(cases)} replay cases passed")
PY
