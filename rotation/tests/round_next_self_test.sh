#!/usr/bin/env bash
set -eu
TESTS="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$TESTS/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
export HOME="$scratch/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$TESTS/fixtures/worker_backend.sh"; worker_backend subagent
unset ROTATION_PROJECT_DIR ROTATION_LANE
cd "$scratch"
git init -q
bash "$BIN/init.sh" --shims hardev >/dev/null
printf '\nROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
python3 - "$TESTS/fixtures/round_next_cases.json" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

cases = json.loads(Path(sys.argv[1]).read_text())
state = Path(".claude/rotation-state")
failed = []
for case in cases:
    (state / "rotation.current").write_text(case["rid"] + "\n")
    events = "".join(json.dumps(row) + "\n" for row in case["events"])
    path = state / "events.jsonl"
    path.write_text(events)
    others = []
    for name, rows in case.get("logs", {}).items():
        other = state / "lanes" / name / "events.jsonl"
        other.parent.mkdir(parents=True, exist_ok=True)
        other.write_text("".join(json.dumps(row) + "\n" for row in rows))
        others.append(other)
    for family in ("CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID"):
        env = {key: value for key, value in os.environ.items()
               if key not in ("CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID")}
        env[family] = "fixture-manager"
        run = subprocess.run(["bash", ".claude/rotation/round.sh", "next"], env=env, text=True, capture_output=True)
        actual = run.stdout.strip()
        if actual != case["action"]:
            failed.append(f"{case['name']} ({family}): expected {case['action']!r}, got {actual!r} {run.stderr.strip()}")
        elif case.get("stderr", "") not in run.stderr:
            failed.append(f"{case['name']} ({family}): stderr lacks {case['stderr']!r}: {run.stderr.strip()!r}")
    assert path.read_text() == events, case["name"]
    for other in others:
        other.unlink()
for line in failed:
    print("FAIL " + line)
if failed:
    raise SystemExit(f"round_next_self_test: {len(failed)} of {2 * len(cases)} replays failed")
print(f"round_next_self_test: {len(cases)} replay cases passed")
PY

expect_refusal() {
  local rc=0
  "$@" > refusal.log 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || { cat refusal.log; exit 1; }
}
log=.claude/rotation-state/events.jsonl
marker=.claude/rotation-state/rotation.current
export CODEX_THREAD_ID=round-manager
"$BIN/hardev" manager start >/dev/null
sed -i.bak '/round.attributed/d' "$log"
"$BIN/hardev" round attribute r-101-bbbb tools --basis 'verified repair'
"$BIN/hardev" round attribute r-101-bbbb tools --basis 'verified repair'
expect_refusal "$BIN/hardev" round attribute r-101-bbbb tools --basis 'different evidence'
[ "$(grep -c '"kind":"round.attributed"' "$log")" -eq 1 ]
[ "$("$BIN/hardev" round next)" = UNBOUND ]
"$BIN/hardev" round bind --none merge 'late merge declaration'
[ "$("$BIN/hardev" round next)" = 'UNBUNDLED merge' ]
grep -q '"late":true' "$log"
expect_refusal "$BIN/hardev" round bind --none merge 'already declared'
: > "$log"
: > "$marker"
"$BIN/hardev" manager start >/dev/null
expect_refusal "$BIN/hardev" round bind --none repair --for missing 'gate recovery'
"$BIN/hardev" round bind --none close-only -- --quick 'close out, --help included'
[ "$("$BIN/hardev" round next)" = 'UNBUNDLED close-only' ]
expect_refusal "$BIN/hardev" round bind --none merge 'second declaration'
python3 - "$log" "$marker" <<'PY'
import json
import sys
from pathlib import Path

rows = map(json.loads, Path(sys.argv[1]).read_text().splitlines())
row, = [event for event in rows if event["kind"] == "round.unbundled"]
assert row["rotationId"] == Path(sys.argv[2]).read_text().strip()
assert row["kind"] == "round.unbundled"
assert row["round"] == {"kind": "close-only", "text": "--quick close out, --help included"}
PY
echo 'round_next_self_test: replay and round write checks passed'
