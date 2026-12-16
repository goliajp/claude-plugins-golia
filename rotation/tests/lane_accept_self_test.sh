#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
unset ROTATION_PROJECT_DIR ROTATION_LANE
cd "$scratch"
git init -q
git commit -q --allow-empty -m fixture
printf '.claude/\n*.log\n' >> .git/info/exclude
bash "$BIN/init.sh" >/dev/null
bash "$BIN/init.sh" --lane biz >/dev/null
old=lane/biz/r-100-aaaa
new=lane/biz/r-102-cccc
git tag "$old"
git commit -q --allow-empty -m repaired
git tag "$new"
closed=r-103-dddd
manager=fixture-manager
printf '%s\n' r-104-eeee > .claude/rotation-state/rotation.current
python3 - "$old" "$new" "$closed" <<'PYTHON'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

old, new, merger = sys.argv[1:]
ancestor = subprocess.check_output(["git", "rev-parse", "HEAD^"], text=True).strip()
head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
state = Path(".claude/rotation-state")
bundle_dir = Path(".claude/bundles/biz/tools")
bundle_dir.mkdir(parents=True)
page = b"goal: Repair tools\nkind: goal\npredicate: echo pending\nexpect: fixed\nbaseline: broken\nrounds: 1\n"
version = hashlib.sha256(page).hexdigest()
(bundle_dir / f"bundle.{version[:8]}.md").write_bytes(page)
successor = bundle_dir.parent / "successor"
successor.mkdir()
(successor / "bundle.md").write_bytes(page)

def put(log, rows):
    log.write_text("".join(json.dumps(dict(id=f"{row['ts']}-abcdef01", **row)) + "\n" for row in rows))
put(state / "lanes/biz/events.jsonl", [
    dict(kind="bundle.open", ts=90, bundleProtocol=2, bundle=dict(id="tools", sha256=version, expect="fixed")),
    dict(kind="bundle.accept", ts=91, bundle=dict(id="tools", rounds=1, sha256=version)),
    dict(kind="rplan.start", ts=100, rotationId="r-100-aaaa", rplan=dict(bundle="tools", n=1)),
    dict(kind="lane.ready", ts=101, tag=old, ready=dict(rid="r-100-aaaa", head=ancestor)),
    dict(kind="rotation.end", ts=102, rotationId="r-100-aaaa", trigger="self"),
    dict(kind="rplan.start", ts=103, rotationId="r-102-cccc", rplan=dict(bundle="tools", n=2)),
    dict(kind="bundle.close", ts=104, rotationId="r-102-cccc", head=head, bundle=dict(id="tools", result="met")),
    dict(kind="lane.ready", ts=105, tag=new, ready=dict(rid="r-102-cccc", head=head)),
])
put(state / "events.jsonl", [
    dict(kind="lane.returned", ts=102, tag=old),
    dict(kind="lane.merge.end", ts=106, rotationId=merger, tag=new, merge=dict(status="ok", commit=head)),
    dict(kind="rotation.end", ts=107, rotationId=merger, trigger="self", next="r-104-eeee", head=head),
    dict(kind="report.saved", ts=108, report=dict(rid=merger)),
])
PYTHON
[ "$("$BIN/hardev" --lane biz round next)" = 'DECIDE tools' ]
rc=0
CODEX_THREAD_ID="$manager" "$BIN/hardev" lane accept "$new" --replaces "$old" --rid "$closed" > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 3 ]
grep -q 'nine passing checks' refusal.log
rc=0
CODEX_THREAD_ID=executor "$BIN/hardev" manager verify --rid "$closed" 1=pass > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ]
grep -q 'current manager session' refusal.log
export XDG_STATE_HOME="$scratch/permits"
printf 'ROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation/rotation.conf
unset CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID ROTATION_AGENT_FAMILY
manager_call() {
    local args
    args=$(python3 - "$@" <<'PYTHON'
import json
import os
import shlex
import sys

print(json.dumps({
    "hook_event_name": "PreToolUse", "tool_name": "Bash", "session_id": "original",
    "cwd": os.getcwd(), "tool_use_id": "test-verify",
    "tool_input": {"command": shlex.join(["hardev", *sys.argv[1:]])},
}))
PYTHON
)
    printf '%s\n' "$args" | "$BIN/manager_permit_hook.sh"
    CLAUDE_CODE_SESSION_ID=original "$BIN/hardev" "$@"
}
manager_call manager start >/dev/null
rc=0
CODEX_THREAD_ID=executor "$BIN/hardev" manager verify --rid "$closed" 1=pass > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ]
grep -q 'requires the current manager session' refusal.log
manager_call manager verify --rid "$closed" 1=pass 2=pass 3=pass 4=pass 5=pass 6=pass 7=pass 8=pass 9=pass >/dev/null
printf '%s\n' r-105-ffff > .claude/rotation-state/rotation.current
CLAUDE_CODE_SESSION_ID=other CODEX_THREAD_ID="$manager" ROTATION_AGENT_FAMILY=codex \
  "$BIN/hardev" manager start --takeover 'continue the receipt' >/dev/null
CLAUDE_CODE_SESSION_ID=other CODEX_THREAD_ID="$manager" ROTATION_AGENT_FAMILY=codex \
  "$BIN/hardev" lane accept "$new" --replaces "$old" --rid "$closed"
CODEX_THREAD_ID="$manager" "$BIN/hardev" lane accept "$new" --replaces "$old" --rid "$closed"
[ "$(grep -c '"kind":"lane.accepted"' .claude/rotation-state/events.jsonl)" -eq 1 ]
[ "$("$BIN/hardev" --lane biz round next)" = OPEN ]
python3 - "$old" "$new" <<'PYTHON'
import json
from pathlib import Path
import sys

row = json.loads(Path(".claude/rotation-state/events.jsonl").read_text().splitlines()[-1])
assert row["kind"] == "lane.accepted" and row["tag"] == sys.argv[2]
assert row["acceptance"]["replaces"] == sys.argv[1] and row["acceptance"]["bundle"] == "tools"
assert row["acceptance"]["managerSession"] == "codex:fixture-manager"
assert row["acceptance"]["verifiedBy"] == "original"
PYTHON
echo 'lane_accept_self_test: returned replacement requires a formal receipt'

printf 'ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation-lanes/biz/rotation.conf
# A newer return still needs a decision, even if the bundle closed unmet earlier.
python3 - "$new" <<'PYTHON'
import json
from pathlib import Path
import sys

state = Path(".claude/rotation-state")
with (state / "lanes/biz/events.jsonl").open("a") as out:
    out.write(json.dumps(dict(kind="bundle.close", ts=109, bundle=dict(id="tools", result="unmet"))) + "\n")
with (state / "events.jsonl").open("a") as out:
    out.write(json.dumps(dict(kind="lane.returned", ts=110, id="110-new", tag=sys.argv[1])) + "\n")
PYTHON
[ "$("$BIN/hardev" --lane biz round next)" = 'DECIDE tools' ]
export CODEX_THREAD_ID="$manager"
"$BIN/hardev" --lane biz manager start >/dev/null
"$BIN/hardev" --lane biz bundle check tools >/dev/null
"$BIN/hardev" --lane biz bundle close tools --next split:successor >/dev/null
[ "$("$BIN/hardev" --lane biz round next)" = OPEN ]
"$BIN/hardev" --lane biz bundle open successor >/dev/null
[ "$("$BIN/hardev" --lane biz round next)" = 'BIND successor r1' ]
echo 'lane_accept_self_test: an unmet decision settles the returned bundle'
