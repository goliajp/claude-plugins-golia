#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
export HOME="$scratch/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${scratch:?}"' EXIT
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
unset ROTATION_PROJECT_DIR ROTATION_LANE
cd "$scratch"
git init -q
git commit -q --allow-empty -m fixture
printf '.claude/\n*.log\nhome/\n' >> .git/info/exclude  # the apple python writes its bytecode cache under HOME
bash "$BIN/init.sh" >/dev/null
printf '\nROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
unset CLAUDE_CODE_SESSION_ID ROTATION_AGENT_FAMILY
export CODEX_THREAD_ID=bundle-manager
"$BIN/hardev" manager start >/dev/null
mkdir -p .claude/bundles/main/{fix-tools,another}
cat > .claude/bundles/main/fix-tools/bundle.md <<'PAGE'
# Fix tools
goal: Update the fixture
kind: batch
predicate: printf '%s\n' 'same=2 of 2'
expect: same=2 of 2
baseline: same=1 of 2
rounds: 1
PAGE
cp .claude/bundles/main/fix-tools/bundle.md .claude/bundles/main/another/bundle.md
"$BIN/hardev" bundle open fix-tools >/dev/null
if "$BIN/hardev" bundle open another > refusal.log 2>&1; then
  echo 'FAIL a second active bundle was accepted' >&2
  exit 1
fi
grep -Fq 'bundle: fix-tools is open: park it (hardev bundle park fix-tools --basis …) or close it first' refusal.log
[ "$("$BIN/hardev" round next)" = 'BIND fix-tools r1' ]
python3 - <<'PYTHON'
import hashlib
import json
from pathlib import Path

rows = list(map(json.loads, Path(".claude/rotation-state/events.jsonl").read_text().splitlines()))
opened, accepted = [row for row in rows if row["kind"].startswith("bundle.")]
assert (opened["kind"], accepted["kind"]) == ("bundle.open", "bundle.accept")
assert opened["id"] != accepted["id"]
body = opened["bundle"]
assert body["id"] == "fix-tools" and body["lane"] == "main" and body["kind"] == "batch"
assert body["text"] == "Update the fixture" and body["predicate"].startswith("printf")
assert body["expect"] == "same=2 of 2" and body["baseline"] == "same=1 of 2"
frozen = Path(accepted["bundle"]["file"])
assert frozen.stat().st_mode & 0o222 == 0
assert hashlib.sha256(frozen.read_bytes()).hexdigest() == accepted["bundle"]["sha256"]
assert accepted["bundle"]["rounds"] == 1
PYTHON
echo 'bundle_open_self_test: frozen page and paired events passed'
cat > .claude/bundles/main/fix-tools/r1.plan.md <<'PAGE'
# Round 1
- goal: Update the fixture
- expect: Fewer stale fixtures
- budget: 1 round
## step tools
- intent: Update one fixture
- claim: test/
- accept: `make test`
- expect: 2
- baseline: 1
PAGE
"$BIN/hardev" round bind fix-tools --n 1 >/dev/null
[ "$("$BIN/hardev" round next)" = 'BOUND fix-tools' ]
if "$BIN/hardev" round bind fix-tools > refusal.log 2>&1; then
  echo 'FAIL a round was bound twice' >&2
  exit 1
fi
python3 - <<'PYTHON'
import json
from pathlib import Path

state = Path(".claude/rotation-state")
rows = list(map(json.loads, (state / "events.jsonl").read_text().splitlines()))
opened, accepted, plan, bound = [row for row in rows if row["kind"].startswith(("bundle.", "rplan."))]
assert (plan["kind"], bound["kind"]) == ("rplan.accept", "rplan.start")
assert plan["rotationId"] == bound["rotationId"] == (state / "rotation.current").read_text().strip()
assert plan["rplan"] == bound["rplan"]
assert plan["rplan"]["bundleVersion"] == accepted["bundle"]["sha256"]
PYTHON
echo 'bundle_open_self_test: mechanical plan check and single binding passed'

printf 'ROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation/rotation.conf
"$BIN/hardev" manager start >/dev/null
"$BIN/hardev" round prompt | grep -q '^## step tools$'
CLAUDE_CODE_SESSION_ID=first-manager ROTATION_AGENT_ID=exec-first "$BIN/hardev" agent start first rotation opus >/dev/null
ROTATION_MANAGER_IDLE=1 "$BIN/hardev" agent end first rotation opus >/dev/null
CODEX_THREAD_ID=second-manager ROTATION_AGENT_ID=exec-second "$BIN/hardev" agent start second rotation opus >/dev/null
python3 - <<'PYTHON'
import json
from pathlib import Path

rows = [json.loads(line) for line in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()]
pairs = [row for row in rows if row["kind"] in ("agent.start", "rotation.start")]
assert [row["kind"] for row in pairs] == ["agent.start", "rotation.start"] * 2
assert len({row["rotationId"] for row in pairs}) == 1
assert [row["managerSession"] for row in pairs] == ["first-manager"] * 2 + ["codex:second-manager"] * 2
PYTHON
rc=0
AUTORUN_EVENT_HEAD_MODE=full "$BIN/hardev" event add rotation.end trigger=self next=r-100-aaaa > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 3 ]
grep -q '^TRIG-13 FAIL' refusal.log
"$BIN/hardev" step add parsed --class mech --plan .claude/bundles/main/fix-tools/r1.plan.md 'test the binding' >/dev/null

(cd / && "$BIN/hardev" --project "$scratch" bundle check fix-tools >/dev/null)
"$BIN/hardev" bundle check fix-tools >/dev/null
"$BIN/hardev" bundle close fix-tools >/dev/null
python3 - <<'PYTHON'
import json
import subprocess
from pathlib import Path

rows = [json.loads(line) for line in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()]
reading, = [row for row in rows if row["kind"] == "bundle.reading"]
closed, = [row for row in rows if row["kind"] == "bundle.close"]
assert reading["head"] == subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
assert reading["rotationId"] == closed["rotationId"]
assert reading["bundle"]["reading"] == closed["bundle"]["reading"] == "same=2 of 2"
assert closed["bundle"]["auto"] is True and closed["bundle"]["result"] == "met"
PYTHON
git commit -q --allow-empty -m 'Move the close head'
"$BIN/hardev" bundle check fix-tools >/dev/null
"$BIN/hardev" bundle check fix-tools >/dev/null
[ "$(grep -c '"kind":"bundle.close"' .claude/rotation-state/events.jsonl)" -eq 1 ]
[ "$(grep -c '"kind":"bundle.reading"' .claude/rotation-state/events.jsonl)" -eq 2 ]
"$BIN/hardev" state bundle fix-tools --json > state-bundle.log
"$BIN/hardev" state plan --json > state-plan.log
python3 - <<'PYSTATE'
import json
from pathlib import Path

bundle = json.loads(Path("state-bundle.log").read_text())
plan = json.loads(Path("state-plan.log").read_text())
rows = list(map(json.loads, Path(".claude/rotation-state/events.jsonl").read_text().splitlines()))
events = [row for row in rows if row["kind"] == "bundle.reading"]
for reading, event in zip(bundle["readings"], events):
    assert all(reading[key] == event[key] for key in ("id", "head", "rotationId"))
assert len(bundle["readings"]) == len(events) == 2
assert bundle["reading"] == plan["bundles"][0]["reading"] == "same=2 of 2"
PYSTATE

"$BIN/hardev" trigger gate > trigger.log 2>&1 || true
grep -q '^TRIG-13 PASS' trigger.log
rc=0
"$BIN/hardev" bundle close fix-tools --next retry > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ]
grep -q 'already met; use hardev bundle revise' refusal.log


"$BIN/hardev" bundle revise fix-tools --basis 'Review found a new requirement' --rounds 1 >/dev/null
"$BIN/hardev" bundle revise fix-tools --basis 'Review found a new requirement' --rounds 1 >/dev/null
[ "$(grep -c '"kind":"bundle.revise"' .claude/rotation-state/events.jsonl)" -eq 1 ]
rc=0
CODEX_THREAD_ID=implementation "$BIN/hardev" bundle revise fix-tools --basis 'extra budget' --rounds 1 > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ]
grep -Fq 'current manager session' refusal.log

: > .claude/rotation-state/events.jsonl
: > .claude/rotation-state/rotation.current
rc=0
ROTATION_AGENT_ID=exec-refused "$BIN/hardev" agent start third rotation opus > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 3 ]
grep -Fq 'bind the current round before dispatch' refusal.log
[ ! -s .claude/rotation-state/events.jsonl ]
rc=0
"$BIN/hardev" step add refused 'check early admission' > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 3 ]
grep -Fq 'BUNDLE REFUSED' refusal.log
[ ! -s .claude/rotation-state/events.jsonl ]
printf 'ROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
"$BIN/hardev" step add observed 'check nonblocking admission' > observation.log 2>&1
grep -Fq 'BUNDLE OBSERVE' observation.log
echo 'bundle_open_self_test: observe, enforce and same-round handoff passed'

: > .claude/rotation-state/events.jsonl
: > .claude/rotation-state/rotation.current
[ "$("$BIN/hardev" recover --no-probe | tail -n 1)" = OPEN ]
ROTATION_AGENT_ID=exec-observed "$BIN/hardev" agent start observed rotation opus > observation.log 2>&1
grep -Fq 'BUNDLE OBSERVE' observation.log
"$BIN/hardev" trigger gate > trigger.log 2>&1 || true
grep -Fq 'TRIG-13 OBSERVE' trigger.log
"$BIN/hardev" watch --once --stale 86400 > watch.log 2>&1
grep -Fq 'BUNDLE OBSERVE UNBOUND' watch.log
printf 'ROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation/rotation.conf
"$BIN/hardev" trigger gate > trigger.log 2>&1 || true
grep -Fq 'TRIG-13 FAIL' trigger.log
rc=0
"$BIN/hardev" watch --once --stale 86400 > watch.log 2>&1 || rc=$?
[ "$rc" -eq 19 ]
grep -q '^UNBOUND ' watch.log
"$BIN/hardev" manager start >/dev/null
"$BIN/hardev" bundle open fix-tools >/dev/null
"$BIN/hardev" round bind fix-tools >/dev/null
grep -E '"kind":"rplan.start".*"late":true' .claude/rotation-state/events.jsonl
echo 'bundle_open_self_test: recovery, watchdog and trigger modes passed'

: > .claude/rotation-state/rotation.current
cat > .claude/rotation-state/events.jsonl <<'LEGACY'
{"kind":"bundle.accept","bundle":{"id":"legacy","rounds":10,"sha256":"old-page"}}
{"kind":"rplan.start","rotationId":"r-200-aaaa","rplan":{"bundle":"legacy","n":1}}
{"kind":"rotation.end","rotationId":"r-200-aaaa"}
LEGACY
"$BIN/hardev" manager start >/dev/null
"$BIN/hardev" bundle close legacy --next split --legacy-basis 'Migration inventory' >/dev/null
python3 - <<'PYTHON'
import json
from pathlib import Path

rows = [json.loads(line) for line in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()]
last = rows[-1]
assert last["kind"] == "bundle.close" and last["bundle"]["reading"] == "1 of 10 planned rounds bound"
assert last["bundle"]["next"] == "split" and last["bundle"]["result"] == "unmet"
assert last["bundle"]["source"] == "legacy-migration" and last["bundle"]["auto"] is False
assert not any(row["kind"] == "bundle.reading" for row in rows)
PYTHON
echo 'bundle_open_self_test: migration records an unmet split without a predicate receipt'

# Exhaust the budget with a nonzero predicate that still emits an observation.
: > .claude/rotation-state/events.jsonl
: > .claude/rotation-state/rotation.current
"$BIN/hardev" manager start >/dev/null
cat > .claude/bundles/main/another/bundle.md <<'PAGE'
# Another bundle
goal: Recover a failed check
kind: goal
predicate: printf '%s\n' 'still failing'; exit 1
expect: passed
baseline: failing
rounds: 1
PAGE
cp .claude/bundles/main/fix-tools/r1.plan.md .claude/bundles/main/another/r1.plan.md
"$BIN/hardev" bundle open another >/dev/null
"$BIN/hardev" round bind another >/dev/null
cat > "$scratch/.claude/adapter.sh" <<'ADAPTER'
echo 'incomplete adapter output'
exit "$ADAPTER_EXIT"
ADAPTER
for code in 64 75 124 255; do
  rc=0
  ADAPTER_EXIT=$code ROTATION_BUNDLE_CHECK_CMD="$scratch/.claude/adapter.sh" \
    "$BIN/hardev" bundle check another > refusal.log 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
  grep -q "adapter exited $code without an admissible result" refusal.log
done
if grep -q '"kind":"bundle.reading"' .claude/rotation-state/events.jsonl; then
  echo 'FAIL adapter interruption recorded a bundle reading' >&2
  exit 1
fi
"$BIN/hardev" bundle check another >/dev/null
grep -E '"kind":"bundle.reading".*"exit":1' .claude/rotation-state/events.jsonl
AUTORUN_EVENT_HEAD_MODE=full "$BIN/hardev" event add rotation.end trigger=self next=r-300-aaaa >/dev/null
printf 'r-300-aaaa\n' > .claude/rotation-state/rotation.current
[ "$("$BIN/hardev" round next)" = 'DECIDE another' ]
cp .claude/bundles/main/another/r1.plan.md .claude/bundles/main/another/r2.plan.md
rc=0
"$BIN/hardev" round bind another > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] || { echo "rc=$rc"; cat refusal.log; exit 1; }
grep -Fq 'round: DECIDE another: another has used 1 of 1 rounds: hardev bundle revise another --rounds N --basis …, or hardev bundle close another' refusal.log
"$BIN/hardev" round bind --none repair --for another 'Repair the predicate' >/dev/null
[ "$("$BIN/hardev" round next)" = 'UNBUNDLED repair' ]
git commit -q --allow-empty -m 'Advance the integration head'
"$BIN/hardev" bundle check another >/dev/null
"$BIN/hardev" bundle close another --next drop >/dev/null
grep -E '"kind":"bundle.close".*"result":"unmet"' .claude/rotation-state/events.jsonl
echo 'bundle_open_self_test: decision allows a maintenance round and an unmet receipt at the new head'

printf 'ROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
printf 'r-400-bbbb\n' > .claude/rotation-state/rotation.current
"$BIN/hardev" event add rotation.end trigger=self next=r-401-cccc >/dev/null
ROTATION_AGENT_ID=stale-marker-executor "$BIN/hardev" agent start recovery rotation opus > stale-marker.log 2>&1
grep -q '^BUNDLE OBSERVE: the round changed' stale-marker.log
[ "$(cat .claude/rotation-state/rotation.current)" = r-400-bbbb ]
grep -E '"kind":"agent.start".*"id":"stale-marker-executor"' .claude/rotation-state/events.jsonl
echo 'bundle_open_self_test: observe admits registration before the round marker advances'

# A returned bundle may be parked, and a parked one with a return no longer blocks another bundle's revise.
: > .claude/rotation-state/rotation.current
printf 'ROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
python3 - <<'PYTHON'
import hashlib
import json
from pathlib import Path

page = b"goal: Hold a return\nkind: goal\npredicate: echo fixed\nexpect: fixed\nbaseline: broken\nrounds: 2\n"
version = hashlib.sha256(page).hexdigest()
for name in ("held", "later"):
    folder = Path(".claude/bundles/main") / name
    folder.mkdir(parents=True)
    (folder / "bundle.md").write_bytes(page)
rows = []
for name in ("held", "later"):
    rows += [dict(kind="bundle.open", ts=500, bundleProtocol=2, bundle=dict(id=name, sha256=version, expect="fixed")),
             dict(kind="bundle.accept", ts=500, bundle=dict(id=name, rounds=2, sha256=version))]
rows += [dict(kind="rplan.start", ts=510, rotationId="r-510-aaaa", rplan=dict(bundle="later", n=1)),
         dict(kind="bundle.close", ts=511, rotationId="r-510-aaaa", bundleProtocol=2, bundle=dict(id="later", result="met", sha256=version)),
         dict(kind="rotation.end", ts=512, rotationId="r-510-aaaa", trigger="self"),
         dict(kind="rplan.start", ts=520, rotationId="r-520-bbbb", rplan=dict(bundle="held", n=1)),
         dict(kind="bundle.close", ts=521, rotationId="r-520-bbbb", bundleProtocol=2, bundle=dict(id="held", result="met", sha256=version)),
         dict(kind="lane.ready", ts=522, tag="lane/main/r-520-bbbb", ready=dict(rid="r-520-bbbb", head="0")),
         dict(kind="rotation.end", ts=522, rotationId="r-520-bbbb", trigger="self"),
         dict(kind="lane.returned", ts=523, tag="lane/main/r-520-bbbb")]
Path(".claude/rotation-state/events.jsonl").write_text(
    "".join(json.dumps(dict(id=f"{row['ts']}-{i:08x}", **row)) + "\n" for i, row in enumerate(rows)))
PYTHON
printf 'r-600-cccc\n' > .claude/rotation-state/rotation.current
"$BIN/hardev" manager start >/dev/null 2>&1
[ "$("$BIN/hardev" round next)" = 'BIND held r2 (returned lane/main/r-520-bbbb)' ]
rc=0
"$BIN/hardev" bundle revise later --basis 'reopen while held waits' > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] || { cat refusal.log; exit 1; }
grep -Fq 'bundle: held has an unsettled return lane/main/r-520-bbbb: bind its replacement round, move the return (hardev lane move-return lane/main/r-520-bbbb --to later --basis …), have the merging lane withdraw it (hardev lane withdraw lane/main/r-520-bbbb --basis …), or park held' refusal.log
rc=0
"$BIN/hardev" bundle park later --basis 'nothing to park' > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] || { cat refusal.log; exit 1; }
grep -Fq 'bundle: later is met and has no unsettled return; there is nothing to park' refusal.log
rc=0
"$BIN/hardev" round bind later > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] || { cat refusal.log; exit 1; }
grep -Fq 'later is met; hardev bundle revise later --basis … reopens it' refusal.log
rc=0
"$BIN/hardev" round bind ghost > refusal.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] || { cat refusal.log; exit 1; }
grep -Fq 'no bundle ghost in this lane' refusal.log
"$BIN/hardev" bundle park held --basis 'the manager defers this return' > park.log 2>&1 || { cat park.log; exit 1; }
"$BIN/hardev" round next > next.log 2> note.log
grep -Fq 'note: held is parked with an unsettled return lane/main/r-520-bbbb' note.log
"$BIN/hardev" bundle revise later --basis 'reopen while held waits' > revise.log 2>&1 || { cat revise.log; exit 1; }
[ "$("$BIN/hardev" round next 2>/dev/null)" = 'BIND later r2' ]
"$BIN/hardev" state bundle held --json > state-held.log
python3 - <<'PYTHON'
import json
from pathlib import Path

view = json.loads(Path("state-held.log").read_text())
assert view["state"] == "parked" and view["deferredReturn"] == "lane/main/r-520-bbbb" and view["returnedTag"] == "", view
PYTHON
echo 'bundle_open_self_test: a parked bundle holds its return without blocking'
python3 - "$BIN" <<'PYTHON'
import sys

sys.path.insert(0, sys.argv[1])
from bundle_page import PageError, page_fields

page = b"goal: g\npredicate: p\nexpect: e\nbaseline: b\nrounds: 2\n"
assert "delivery" not in page_fields(page)
assert page_fields(page + b"delivery: on-met\n")["delivery"] == "on-met"
try:
    page_fields(page + b"delivery: weekly\n")
    raise AssertionError("a delivery value other than on-met or each-round was accepted")
except PageError as problem:
    assert str(problem) == "bundle delivery must be on-met or each-round", problem
PYTHON
echo 'bundle_open_self_test: the delivery field takes on-met or each-round'
python3 - "$BIN" <<'PYTHON'
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, sys.argv[1])
os.environ.pop("ROTATION_WINDOW_LOGS", None)
from bundle_append import checked_bundle
from round_append import checked_round
from round_state import RoundState

work = Path(tempfile.mkdtemp())
head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
(work / "intent").write_text("r-900-aaaa\n")
os.environ.update(AUTORUN_EVENT_INTENT=str(work / "intent"), AUTORUN_EVENT_ROTATIONS=str(work / "none"),
                  AUTORUN_EVENT_INITIAL=str(work / "initial"), AUTORUN_EVENT_VCS="git",
                  AUTORUN_EVENT_PROJECT=os.getcwd(), AUTORUN_EVENT_REF="HEAD")
log = work / "events.jsonl"
rows = [dict(kind="bundle.open", bundleProtocol=2, bundle=dict(id="b", sha256="v" * 64)),
        dict(kind="bundle.accept", bundle=dict(id="b", sha256="v" * 64, rounds=2))]
log.write_text("".join(json.dumps(row) + "\n" for row in rows))


def refusal(check, record):
    stream = io.StringIO()
    with contextlib.redirect_stderr(stream):
        out, rc = check(record, str(log))
    assert out == [] and rc, (record, out, rc)
    return stream.getvalue()


def bind(n=1, version="v" * 64, plan_head=head, record_head=head, bundle="b"):
    return dict(kind="rplan.start", rotationId="r-900-aaaa", head=record_head, managerStart="x",
                rplan=dict(bundle=bundle, n=n, bundleVersion=version, head=plan_head))


texts = [
    (bind(bundle="ghost"), "round: no bundle ghost in this lane"),
    (bind(version="w" * 64), "round: b was revised after this plan was frozen (plan: wwwwwwww, accepted: vvvvvvvv); run hardev round bind again"),
    (bind(n=2), 'round: round next says "BIND b r1", not BIND b r2: b is the lane\'s open bundle'),
    (bind(plan_head="0" * 40, record_head="0" * 40), "round: HEAD moved while binding; run hardev round bind again"),
    (bind(plan_head="1" * 40), f"round: the plan was frozen at 111111111 but the lane HEAD is {head[:9]}; run hardev round bind again"),
]
for record, text in texts:
    said = refusal(checked_round, record)
    assert text in said, (text, said)
with log.open("a") as out:
    out.write(json.dumps(dict(kind="rplan.start", rotationId="r-900-aaaa", rplan=dict(bundle="b", n=1))) + "\n")
said = refusal(checked_bundle, dict(kind="bundle.park", rotationId="r-900-aaaa", managerStart="x", bundleProtocol=2,
                                    bundle=dict(id="b", basis="x")))
assert "bundle: b is bound to the active round r-900-aaaa; park it after the round closes" in said, said
both_open = RoundState([dict(kind="bundle.accept", bundle=dict(id=name, sha256="v", rounds=1)) for name in ("a", "b")])
assert both_open.explain("") == "a and b are both open; park or close one", both_open.explain("")
returned = RoundState([dict(kind="bundle.accept", bundle=dict(id=name, sha256="v", rounds=1)) for name in ("a", "b")])
returned.bundles["a"].protocol = returned.bundles["b"].protocol = 2
returned.bundles["a"].returned, returned.bundles["b"].returned = "T1", "T2"
assert returned.explain("") == ("a (returned T1) and b (returned T2) both wait for a replacement round; park all but one "
                                "(hardev bundle park …), or move or withdraw a return"), returned.explain("")
PYTHON
echo 'bundle_open_self_test: each refusal names its real reason'
