#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
export HOME="$scratch/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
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

# The receipt for a replacement tag that is not the met head itself: each scenario writes both logs afresh.
scenario() {
  python3 - "$@" <<'PYTHON'
import hashlib
import json
import subprocess
import sys
from pathlib import Path

name, holders, bound, shape = sys.argv[1:5]
flags = set(sys.argv[5:])
key = hashlib.sha256(name.encode()).hexdigest()[:4]
seq = int(hashlib.sha256(name.encode()).hexdigest()[:6], 16) % 900 + 100
old, new, merger = f"r-{seq}0-{key}", f"r-{seq}1-{key}", f"r-{seq}2-{key}"


def git(*args):
    return subprocess.check_output(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], text=True).strip()


tree = git("rev-parse", "HEAD^{tree}")
base = git("rev-parse", "HEAD")
commit = lambda message, *parents: git("commit-tree", tree, *sum((["-p", p] for p in parents), []), "-m", message)
returned_commit = commit("old " + name, base)
repaired = commit("repaired " + name, returned_commit)
side = commit("base moved " + name, base)
merged = commit("merge " + name, repaired, side)
met_head, target = repaired, merged
if shape == "hook":
    target = commit("hook " + name, merged)
elif shape == "unrelated":
    met_head = commit("elsewhere " + name, side)
git("tag", f"lane/biz/{old}", returned_commit)
git("tag", f"lane/biz/{new}", target)
short = lambda sha: git("rev-parse", "--short", sha)
page = b"goal: Repair tools\nkind: goal\npredicate: echo pending\nexpect: fixed\nbaseline: broken\nrounds: 5\n"
version = hashlib.sha256(page).hexdigest()
biz, main = [], []
for bundle in sorted(set(holders.split(",")) | set(bound.split(","))):
    biz += [dict(kind="bundle.open", ts=90, bundleProtocol=2, bundle=dict(id=bundle, sha256=version, expect="fixed")),
            dict(kind="bundle.accept", ts=91, bundle=dict(id=bundle, rounds=5, sha256=version))]
biz += [dict(kind="rplan.start", ts=100, rotationId=old, rplan=dict(bundle=b, n=1)) for b in holders.split(",")]
biz += [dict(kind="lane.ready", ts=101, tag=f"lane/biz/{old}", ready=dict(rid=old, head=short(returned_commit))),
        dict(kind="rotation.end", ts=102, rotationId=old, trigger="self")]
biz += [dict(kind="rplan.start", ts=103, rotationId=new, rplan=dict(bundle=b, n=2)) for b in bound.split(",")]
first = bound.split(",")[0]
biz.append(dict(kind="bundle.close", ts=104, rotationId=new, head=met_head, bundleProtocol=2,
                bundle=dict(id=first, result="met", sha256=version)))
if "bad-reading" in flags:
    biz.append(dict(kind="bundle.reading", ts=106, rotationId=new, head=target, bundleProtocol=2,
                    bundle=dict(id=first, sha256=version, reading="broken", exit=0)))
if "good-reading" in flags:
    biz.append(dict(kind="bundle.reading", ts=106, rotationId=new, head=target, bundleProtocol=2,
                    bundle=dict(id=first, sha256=version, reading="fixed", exit=0)))
biz += [dict(kind="lane.ready", ts=110, tag=f"lane/biz/{new}", ready=dict(rid=new, head=short(target))),
        dict(kind="rotation.end", ts=111, rotationId=new, trigger="self")]
main.append(dict(kind="lane.returned", ts=105, id="105-00000001", tag=f"lane/biz/{old}"))
if "twice" in flags:
    main.append(dict(kind="lane.returned", ts=105, id="105-00000002", tag=f"lane/biz/{old}"))
if "moved" in flags:
    biz.append(dict(kind="lane.return.moved", ts=107, id="107-00000003", tag=f"lane/biz/{old}",
                    move=dict(returned="105-00000001", to=first, basis="the defect is in " + first)))
if "withdrawn" in flags:
    main.append(dict(kind="lane.return.withdrawn", ts=108, id="108-00000004", tag=f"lane/biz/{old}",
                     withdrawal=dict(returned="105-00000001", basis="an intermediate tag")))
main += [dict(kind="lane.merge.end", ts=112, rotationId=merger, tag=f"lane/biz/{new}", merge=dict(status="ok", commit=target)),
         dict(kind="rotation.end", ts=113, rotationId=merger, trigger="self", next="r-999-eeee", head=target),
         dict(kind="report.saved", ts=114, report=dict(rid=merger))]
state = Path(".claude/rotation-state")
for log, rows in ((state / "lanes/biz/events.jsonl", biz), (state / "events.jsonl", main)):
    log.write_text("".join(json.dumps(dict(id=row.pop("id", f"{row['ts']}-{i:08x}"), **row)) + "\n"
                           for i, row in enumerate(rows)))
print(f"lane/biz/{new} lane/biz/{old} {merger}")
PYTHON
}
# accept_case NAME HOLDERS BOUND SHAPE [FLAGS…]: build the scenario, verify the merging round, sign; exit code in rc
accept_case() {
  local tags
  tags=$(scenario "$@")
  set -- $tags
  printf '%s\n' r-999-eeee > .claude/rotation-state/rotation.current
  "$BIN/hardev" manager start >/dev/null 2>&1
  "$BIN/hardev" manager verify --rid "$3" 1=pass 2=pass 3=pass 4=pass 5=pass 6=pass 7=pass 8=pass 9=pass >/dev/null 2>&1
  rc=0
  "$BIN/hardev" lane accept "$1" --replaces "$2" --rid "$3" > receipt.log 2>&1 || rc=$?
  receipt=$*
}
receipts() { grep -c '"kind":"lane.accepted"' .claude/rotation-state/events.jsonl || true; }
need() { grep -Fq -- "$1" receipt.log || { echo "FAIL receipt: [$1] not in:" >&2; cat receipt.log >&2; exit 1; }; }

accept_case merged tools tools merge
[ "$rc" -eq 0 ] && [ "$(receipts)" -eq 1 ] || { cat receipt.log; echo 'FAIL a met head merged with the base was not accepted' >&2; exit 1; }
accept_case hooked tools tools hook
[ "$rc" -eq 0 ] && [ "$(receipts)" -eq 1 ] || { cat receipt.log; echo 'FAIL a close hook commit after the merge' >&2; exit 1; }
accept_case unrelated tools tools unrelated
[ "$rc" -eq 3 ] || { cat receipt.log; exit 1; }
need 'is not an ancestor of the ready head'
accept_case misread tools tools merge bad-reading
[ "$rc" -eq 3 ] || { cat receipt.log; exit 1; }
need "tools reads 'broken' at the ready head"
need "expected 'fixed'"
accept_case wellread tools tools merge good-reading
[ "$rc" -eq 0 ] || { cat receipt.log; exit 1; }
printf 'ROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation-lanes/biz/rotation.conf
accept_case unread tools tools merge
[ "$rc" -eq 3 ] || { cat receipt.log; exit 1; }
need 'lane biz is in enforce and has no reading of tools at the ready head'
accept_case enforced tools tools merge good-reading
[ "$rc" -eq 0 ] || { cat receipt.log; exit 1; }
# a source lane whose configuration cannot be read is refused, not taken as a lane without a mode
cp .claude/rotation-lanes/biz/rotation.conf biz.conf.kept
printf 'not a setting\n' >> .claude/rotation-lanes/biz/rotation.conf
accept_case unreadable tools tools merge
[ "$rc" -eq 2 ] && [ "$(receipts)" -eq 0 ] || { cat receipt.log; echo 'FAIL an unreadable source lane mode was not refused' >&2; exit 1; }
need 'lane accept: cannot read the bundle mode of lane biz'
mv biz.conf.kept .claude/rotation-lanes/biz/rotation.conf
printf 'ROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation-lanes/biz/rotation.conf
echo 'lane_accept_self_test: the met head may be an ancestor of the ready head'

accept_case unmoved tools,cargo shelf merge
[ "$rc" -eq 3 ] || { cat receipt.log; exit 1; }
need 'is held by cargo, tools, but the replacement round'
need 'is bound to shelf'
need "lane move-return $(echo "$receipt" | cut -d' ' -f2) --to shelf"
accept_case moved tools,cargo shelf merge moved
[ "$rc" -eq 0 ] || { cat receipt.log; exit 1; }
python3 - <<'PYTHON'
import json
from pathlib import Path

row = json.loads(Path(".claude/rotation-state/events.jsonl").read_text().splitlines()[-1])
assert row["kind"] == "lane.accepted" and row["acceptance"]["moved"] == "107-00000003", row
assert row["acceptance"]["bundle"] == "shelf", row
PYTHON
echo 'lane_accept_self_test: the replacement round must be bound to the bundle that holds the return'

accept_case withdrawn tools tools merge withdrawn
[ "$rc" -eq 3 ] || { cat receipt.log; exit 1; }
need 'was withdrawn by 108-00000004; there is nothing to accept'
accept_case repeated tools tools merge
[ "$rc" -eq 0 ] || { cat receipt.log; exit 1; }
set -- $receipt
"$BIN/hardev" lane accept "$1" --replaces "$2" --rid "$3" > receipt.log 2>&1
[ "$(receipts)" -eq 1 ] || { echo 'FAIL a repeated receipt was written again' >&2; exit 1; }
accept_case doubled tools tools merge twice
[ "$rc" -eq 0 ] || { cat receipt.log; exit 1; }
set -- $receipt
"$BIN/hardev" lane accept "$1" --replaces "$2" --rid "$3" > receipt.log 2>&1 || { cat receipt.log; exit 1; }
"$BIN/hardev" lane accept "$1" --replaces "$2" --rid "$3" > receipt.log 2>&1 || { cat receipt.log; exit 1; }
python3 - <<'PYTHON'
import json
from pathlib import Path

rows = [json.loads(l) for l in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()]
settled = [row["acceptance"]["returned"] for row in rows if row["kind"] == "lane.accepted"]
assert settled == ["105-00000002", "105-00000001"], settled
PYTHON
echo 'lane_accept_self_test: withdrawn, repeated and doubled returns'
