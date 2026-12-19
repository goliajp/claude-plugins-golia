#!/usr/bin/env bash
#
# rotation kernel — corrections of lane returns: hardev lane withdraw (the merging lane), hardev lane move-return
# (the tag's lane), the refusals of hardev event add, and the torajs upgrade order on a reconstructed log.
#
# exit: 0 every case passed · 1 otherwise

set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
export HOME="$scratch/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
trap 'rm -rf "${scratch:?}"' EXIT
unset ROTATION_PROJECT_DIR ROTATION_LANE CLAUDE_CODE_SESSION_ID ROTATION_AGENT_FAMILY CODEX_THREAD_ID
cd "$scratch"
git init -q
git -c user.name=t -c user.email=t@t commit -q --allow-empty -m fixture
printf '.claude/\n*.log\n' >> .git/info/exclude
bash "$BIN/init.sh" >/dev/null
bash "$BIN/init.sh" --lane biz >/dev/null
main_log=.claude/rotation-state/events.jsonl
biz_log=.claude/rotation-state/lanes/biz/events.jsonl
inbox=.claude/autorun-inbox.md
fail() { echo "FAIL $*" >&2; [ ! -f out.log ] || sed 's/^/  /' out.log >&2; exit 1; }
# expect_rc CODE CMD...: run CMD, keep its output in out.log, require the exit code
expect_rc() {
  local want=$1 rc=0
  shift
  "$@" > out.log 2>&1 || rc=$?
  [ "$rc" -eq "$want" ] || fail "exit $rc, expected $want: $*"
}
count() { grep -c "\"kind\":\"$1\"" "$2" || true; }
lines() { if [ -f "$inbox" ]; then wc -l < "$inbox" | tr -d ' '; else echo 0; fi; }
as() { CODEX_THREAD_ID="$1" "${@:2}"; }

python3 - <<'PYTHON'
import hashlib
import json
from pathlib import Path

state = Path(".claude/rotation-state")
page = b"goal: Repair tools\nkind: goal\npredicate: echo pending\nexpect: fixed\nbaseline: broken\nrounds: 5\n"
version = hashlib.sha256(page).hexdigest()
for name in ("tools", "successor"):
    folder = Path(".claude/bundles/biz") / name
    folder.mkdir(parents=True)
    (folder / "bundle.md").write_bytes(page)
    (folder / f"bundle.{version[:8]}.md").write_bytes(page)


def put(log, rows):
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_text("".join(json.dumps(dict(id=row.pop("id", f"{row['ts']}-abcdef01"), **row)) + "\n" for row in rows))


def opened(name, ts):
    return [dict(kind="bundle.open", ts=ts, bundleProtocol=2, bundle=dict(id=name, sha256=version, expect="fixed")),
            dict(kind="bundle.accept", ts=ts, id=f"{ts}-abcdef02", bundle=dict(id=name, rounds=5, sha256=version))]


put(state / "lanes/biz/events.jsonl", [
    *opened("tools", 90),
    dict(kind="bundle.accept", ts=91, bundle=dict(id="legacy", rounds=2, sha256="legacy-page")),
    dict(kind="rplan.start", ts=100, rotationId="r-100-aaaa", rplan=dict(bundle="tools", n=1)),
    dict(kind="lane.ready", ts=101, tag="lane/biz/r-100-aaaa", ready=dict(rid="r-100-aaaa", head="0")),
    dict(kind="rotation.end", ts=102, rotationId="r-100-aaaa", trigger="self"),
    dict(kind="rplan.start", ts=103, rotationId="r-103-bbbb", rplan=dict(bundle="tools", n=2)),
    dict(kind="lane.ready", ts=104, tag="lane/biz/r-103-bbbb", ready=dict(rid="r-103-bbbb", head="0")),
    dict(kind="rotation.end", ts=105, rotationId="r-103-bbbb", trigger="self"),
    *opened("successor", 106),
])
put(state / "events.jsonl", [
    dict(kind="lane.returned", ts=110, id="110-00000001", tag="lane/biz/r-100-aaaa", returned=dict(reason="a")),
    dict(kind="lane.returned", ts=111, id="111-00000001", tag="lane/biz/r-103-bbbb", returned=dict(reason="b")),
    dict(kind="lane.returned", ts=112, id="112-00000001", tag="lane/biz/r-103-bbbb", returned=dict(reason="c")),
])
PYTHON
old=lane/biz/r-100-aaaa
twice=lane/biz/r-103-bbbb

# the mode unset in both lanes: withdraw works for the lane's last manager start, move-return does not
as merger "$BIN/hardev" manager start >/dev/null
before=$(lines)
expect_rc 0 as merger "$BIN/hardev" lane withdraw "$old" --basis 'an intermediate tag'
grep -q "LANE RETURN WITHDRAWN $old" out.log || fail 'withdraw did not report the withdrawal'
[ "$(count lane.return.withdrawn "$main_log")" -eq 1 ] || fail 'withdraw wrote no event'
[ "$(lines)" -eq $((before + 1)) ] || fail 'withdraw wrote no inbox row'
grep -Fq "$old return withdrawn · an intermediate tag" "$inbox" || fail 'the inbox row lacks the withdrawal'
python3 - <<'PYTHON'
import json
from pathlib import Path

row = [json.loads(l) for l in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()][-1]
assert row["kind"] == "lane.return.withdrawn", row
assert row["withdrawal"] == {"basis": "an intermediate tag", "returned": "110-00000001"}, row
assert "managerProof" not in row and row["managerSession"] == "codex:merger", row
PYTHON
expect_rc 0 as merger "$BIN/hardev" lane withdraw "$old" --basis 'an intermediate tag'
grep -q 'already withdrawn (' out.log || fail 'a second withdrawal did not say it was done'
[ "$(count lane.return.withdrawn "$main_log")" -eq 1 ] || fail 'a second withdrawal wrote again'
[ "$(lines)" -eq $((before + 1)) ] || fail 'a second withdrawal wrote an inbox row'
expect_rc 3 as merger "$BIN/hardev" lane withdraw lane/biz/r-999-ffff --basis 'never returned'
grep -Fq 'lane withdraw: lane/biz/r-999-ffff has no recorded return in this lane'"'"'s log (a return is withdrawn by the lane that recorded it)' out.log \
  || fail 'withdrawing a tag never returned'
expect_rc 2 as intruder "$BIN/hardev" lane withdraw "$twice" --basis 'not the manager'
grep -q '^manager: ' out.log || fail 'a non-manager withdrawal'
expect_rc 2 as merger "$BIN/hardev" --lane biz lane move-return "$twice" --to successor --basis 'no mode'
grep -Fq 'lane move-return: lane biz has ROTATION_BUNDLE_MODE unset; returns are attributed to bundles only in observe or enforce. Set it in' out.log \
  || fail 'move-return without a mode'
[ "$(count lane.return.moved "$biz_log")" -eq 0 ] || fail 'move-return wrote without a mode'
echo 'lane_return_self_test: withdraw with the mode unset, refusals'

# two unsettled returns of one tag: the later one first
expect_rc 0 as merger "$BIN/hardev" lane withdraw "$twice" --basis 'later'
expect_rc 0 as merger "$BIN/hardev" lane withdraw "$twice" --basis 'earlier'
python3 - <<'PYTHON'
import json
from pathlib import Path

rows = [json.loads(l) for l in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()]
taken = [row["withdrawal"]["returned"] for row in rows if row["kind"] == "lane.return.withdrawn"]
assert taken == ["110-00000001", "112-00000001", "111-00000001"], taken
PYTHON
echo 'lane_return_self_test: two returns of one tag are withdrawn latest first'

# observe in biz: move-return
printf 'ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation-lanes/biz/rotation.conf
printf '%s\n' r-200-cccc > .claude/rotation-state/lanes/biz/rotation.current
as manager "$BIN/hardev" --lane biz manager start >/dev/null
python3 - <<'PYTHON'
import json
from pathlib import Path

state = Path(".claude/rotation-state")
with (state / "lanes/biz/events.jsonl").open("a") as out:
    for row in (dict(kind="rplan.start", ts=120, rotationId="r-120-dddd", rplan=dict(bundle="tools", n=3)),
                dict(kind="rplan.start", ts=120, rotationId="r-120-dddd", rplan=dict(bundle="legacy", n=1)),
                dict(kind="lane.ready", ts=121, tag="lane/biz/r-120-dddd", ready=dict(rid="r-120-dddd", head="0")),
                dict(kind="rotation.end", ts=122, rotationId="r-120-dddd", trigger="self")):
        out.write(json.dumps(dict(id=f"{row['ts']}-0000000a", **row)) + "\n")
with (state / "events.jsonl").open("a") as out:
    out.write(json.dumps(dict(kind="lane.returned", ts=123, id="123-00000001", tag="lane/biz/r-120-dddd")) + "\n")
PYTHON
moved=lane/biz/r-120-dddd
[ "$("$BIN/hardev" --lane biz round next)" = "BIND tools r4 (returned $moved)" ] || fail 'the return is not on tools'
expect_rc 3 as manager "$BIN/hardev" --lane biz lane move-return "$moved" --to missing --basis 'no such bundle'
grep -Fq 'lane move-return: no accepted bundle missing in lane biz' out.log || fail 'move-return to a missing bundle'
expect_rc 3 as manager "$BIN/hardev" --lane biz lane move-return "$moved" --to legacy --basis 'legacy target'
grep -Fq 'legacy is a legacy bundle; returns are tracked only on v2 bundles' out.log || fail 'move-return to a legacy bundle'
grep -Fq 'bundle revise legacy' out.log || fail 'the legacy refusal does not say how to convert'
expect_rc 3 as manager "$BIN/hardev" --lane biz lane move-return lane/main/r-120-dddd --to successor --basis 'other lane'
grep -Fq 'is not a delivered tag of lane biz' out.log || fail 'move-return of another lane'"'"'s tag'
expect_rc 0 as manager "$BIN/hardev" --lane biz lane move-return "$moved" --to successor --basis 'the defect is in successor'
grep -q "LANE RETURN MOVED $moved → successor" out.log || fail 'move-return did not report'
expect_rc 0 as manager "$BIN/hardev" --lane biz lane move-return "$moved" --to successor --basis 'again'
[ "$(count lane.return.moved "$biz_log")" -eq 1 ] || fail 'a repeated move wrote again'
[ "$("$BIN/hardev" --lane biz round next)" = "BIND successor r1 (returned $moved)" ] || fail 'the moved return is not on successor'
"$BIN/hardev" --lane biz state bundle successor --json > state.log
python3 - <<'PYTHON'
import json
from pathlib import Path

rows = [json.loads(l) for l in Path(".claude/rotation-state/lanes/biz/events.jsonl").read_text().splitlines()]
move, = [row for row in rows if row["kind"] == "lane.return.moved"]
assert move["move"]["returned"] == "123-00000001" and move["move"]["to"] == "successor", move
assert move["move"]["basis"] == "the defect is in successor", move
view = json.loads(Path("state.log").read_text())
assert view["returnedTag"] == "lane/biz/r-120-dddd", view
assert view["returns"] == [{"tag": "lane/biz/r-120-dddd", "returned": "123-00000001", "movedBy": move["id"]}], view
PYTHON
# a return settled by an unmet close cannot be moved
python3 - <<'PYTHON'
import json
from pathlib import Path

with Path(".claude/rotation-state/lanes/biz/events.jsonl").open("a") as out:
    out.write(json.dumps(dict(id="4102444800-0000000b", kind="bundle.close", ts=4102444800, bundle=dict(id="successor", result="unmet"))) + "\n")
PYTHON
expect_rc 3 as manager "$BIN/hardev" --lane biz lane move-return "$moved" --to tools --basis 'after unmet'
grep -Fq "lane move-return: $moved has no unsettled return (never returned, withdrawn, accepted, or settled by bundle close unmet)" out.log \
  || fail 'moving a return settled by an unmet close'
expect_rc 3 as merger "$BIN/hardev" lane withdraw "$moved" --basis 'after unmet'
grep -Fq "the return of $moved was already settled by bundle close unmet on successor" out.log || fail 'withdrawing a settled return'
echo 'lane_return_self_test: move-return in observe'

# enforce: only the registered manager decides
printf 'ROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation-lanes/biz/rotation.conf
printf 'ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation/rotation.conf
as merger "$BIN/hardev" manager start >/dev/null
as manager "$BIN/hardev" --lane biz manager start >/dev/null
python3 - <<'PYTHON'
import json
from pathlib import Path

with Path(".claude/rotation-state/events.jsonl").open("a") as out:
    out.write(json.dumps(dict(kind="lane.returned", ts=140, id="140-00000001", tag="lane/biz/r-100-aaaa")) + "\n")
PYTHON
main_before=$(wc -l < "$main_log")
biz_before=$(wc -l < "$biz_log")
expect_rc 2 as intruder "$BIN/hardev" lane withdraw "$old" --basis 'not the manager'
grep -q '^manager: ' out.log || fail 'enforce: a non-manager withdrawal'
expect_rc 2 as intruder "$BIN/hardev" --lane biz lane move-return "$old" --to successor --basis 'not the manager'
grep -q '^manager: ' out.log || fail 'enforce: a non-manager move'
expect_rc 2 as intruder "$BIN/hardev" --lane biz lane deliver "$old" --basis 'not the manager'
grep -q '^manager: ' out.log || fail 'enforce: a non-manager delivery'
[ "$(wc -l < "$main_log")" -eq "$main_before" ] && [ "$(wc -l < "$biz_log")" -eq "$biz_before" ] || fail 'enforce: a refusal wrote'
expect_rc 0 as merger "$BIN/hardev" lane withdraw "$old" --basis 'the manager'
python3 - <<'PYTHON'
import json
from pathlib import Path

row = [json.loads(l) for l in Path(".claude/rotation-state/events.jsonl").read_text().splitlines()][-1]
assert row["kind"] == "lane.return.withdrawn" and row["managerProof"], row
assert row["withdrawal"]["returned"] == "140-00000001", row
PYTHON
echo 'lane_return_self_test: enforce requires the manager'

# hardev event add cannot write the corrections
for kind in lane.return.withdrawn lane.return.moved lane.delivered lane.held; do
  expect_rc 2 as merger "$BIN/hardev" event add "$kind" tag="$old" withdrawal.returned=x withdrawal.basis=y move.returned=x \
    move.to=y move.basis=z delivery.held=x delivery.basis=y held.rid=x held.head=y held.bundle=z
  grep -Fq "$kind is recorded by hardev lane" out.log || fail "event add $kind"
done
echo 'lane_return_self_test: event add refuses the corrections'

# the torajs upgrade order on a reconstructed log: a legacy bundle parked by a v2 park, a tag it shared with
# another legacy bundle returned, a legacy bundle open with two rounds bound
python3 - <<'PYTHON'
import json
from pathlib import Path

state = Path(".claude/rotation-state")


def put(log, rows):
    log.write_text("".join(json.dumps(dict(id=row.pop("id", f"{row['ts']}-{i:08x}"), **row)) + "\n"
                           for i, row in enumerate(rows)))


put(state / "lanes/biz/events.jsonl", [
    dict(kind="bundle.accept", ts=200, bundle=dict(id="fnctor", rounds=6, sha256="fnctor-page")),
    dict(kind="bundle.accept", ts=201, bundle=dict(id="small", rounds=1, sha256="small-page")),
    dict(kind="rplan.start", ts=210, rotationId="r-210-44e4", rplan=dict(bundle="fnctor", n=4)),
    dict(kind="rplan.start", ts=210, rotationId="r-210-44e4", rplan=dict(bundle="small", n=1)),
    dict(kind="lane.ready", ts=211, tag="lane/biz/r-210-44e4", ready=dict(rid="r-210-44e4", head="0")),
    dict(kind="rotation.end", ts=212, rotationId="r-210-44e4", trigger="self"),
    dict(kind="bundle.close", ts=230, bundle=dict(id="small", result="unmet", reading="split")),
    dict(kind="bundle.park", ts=240, bundleProtocol=2, bundle=dict(id="fnctor", basis="later")),
    dict(kind="bundle.open", ts=250, bundle=dict(id="captured", lane="biz", text="captured stack")),
    dict(kind="bundle.accept", ts=251, bundle=dict(id="captured", rounds=5, sha256="captured-page")),
    dict(kind="rplan.start", ts=260, rotationId="r-260-1d6d", rplan=dict(bundle="captured", n=1)),
    dict(kind="lane.ready", ts=261, tag="lane/biz/r-260-1d6d", ready=dict(rid="r-260-1d6d", head="0")),
    dict(kind="rotation.end", ts=262, rotationId="r-260-1d6d", trigger="self"),
    dict(kind="rplan.start", ts=270, rotationId="r-270-2bb6", rplan=dict(bundle="captured", n=2)),
    dict(kind="lane.ready", ts=271, tag="lane/biz/r-270-2bb6", ready=dict(rid="r-270-2bb6", head="0")),
    dict(kind="rotation.end", ts=272, rotationId="r-270-2bb6", trigger="self"),
])
put(state / "events.jsonl", [
    dict(kind="lane.merge.end", ts=215, tag="lane/biz/r-210-44e4", merge=dict(status="ok", commit="0")),
    dict(kind="lane.returned", ts=220, id="220-0722488e", tag="lane/biz/r-210-44e4"),
    dict(kind="lane.returned", ts=263, id="263-3f28af4f", tag="lane/biz/r-260-1d6d"),
])
folder = Path(".claude/bundles/biz/captured")
folder.mkdir(parents=True)
(folder / "bundle.md").write_text("# Captured stack\ngoal: Own the captured stack\npredicate: echo pending\n"
                                  "expect: owned\nbaseline: shared\nrounds: 5\ndelivery: on-met\n")
(folder / "r3.plan.md").write_text("# Round 3\n- goal: Own the captured stack\n- expect: Fewer shared frames\n"
                                   "- budget: 1 round\n## step tools\n- intent: Update one fixture\n- claim: test/\n"
                                   "- accept: `make test`\n- expect: 2\n- baseline: 1\n")
PYTHON
printf '%s\n' r-300-aaaa > .claude/rotation-state/lanes/biz/rotation.current
as manager "$BIN/hardev" --lane biz manager start >/dev/null 2>&1
as merger "$BIN/hardev" manager start >/dev/null 2>&1
next() { "$BIN/hardev" --lane biz round next; }
[ "$(next)" = 'BIND captured r3' ] || fail "torajs step 2: $(next)"
expect_rc 0 as manager "$BIN/hardev" --lane biz bundle revise captured --basis 'convert to the v2 page'
[ "$(next)" = 'BIND captured r3 (returned lane/biz/r-260-1d6d)' ] || fail "torajs step 5: $(next)"
expect_rc 0 as merger "$BIN/hardev" lane withdraw lane/biz/r-260-1d6d --basis 'an intermediate tag, never meant to merge'
[ "$(next)" = 'BIND captured r3' ] || fail "torajs step 6: $(next)"
expect_rc 0 as manager "$BIN/hardev" --lane biz lane move-return lane/biz/r-210-44e4 --to captured --basis 'the defect belongs to captured'
[ "$(next)" = 'BIND captured r3 (returned lane/biz/r-210-44e4)' ] || fail "torajs step 7: $(next)"
expect_rc 0 as manager "$BIN/hardev" --lane biz round bind captured --n 3
# step 9: the page's delivery line, through the revise, holds r3 at its close until captured is met
held=$(ROTATION_LANE_LABEL=biz ROTATION_WINDOW_LOGS="$PWD/$biz_log:$PWD/$main_log" \
  python3 "$BIN/round_view.py" delivery "$biz_log" r-300-aaaa "$PWD")
[ "$held" = 'hold captured r3' ] || fail "torajs step 9: lane_close would deliver r3 ($held)"
"$BIN/hardev" --lane biz state bundle fnctor --json > state.log
python3 - <<'PYTHON'
import json
from pathlib import Path

view = json.loads(Path("state.log").read_text())
assert view["state"] == "parked" and view["returnedTag"] is None, view
PYTHON
echo 'lane_return_self_test: the torajs upgrade order'
