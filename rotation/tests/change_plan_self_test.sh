#!/usr/bin/env bash
#
# rotation kernel — a change-plan ruling in a round bound under bundle protocol 2, where nobody accepts a round plan by
# hand: the ruling checks, freezes and accepts the plan file revised in place, against a throwaway repository.
#
# exit: 0 every case passed · 1 otherwise

set -u
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
export HOME="$T/home"; mkdir -p "$HOME"
trap 'rm -rf "${T:?}"' EXIT
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
unset ROTATION_PROJECT_DIR ROTATION_LANE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_AGENT_ID ROTATION_AGENT_FAMILY
export CODEX_THREAD_ID=manager-1
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; printf '     %s\n' "$2"; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }

mkdir "$T/repo"; cd "$T/repo" || exit 1
git init -q -b develop
git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m fixture
printf '.claude/\n' >> .git/info/exclude
bash "$BIN/init.sh" >/dev/null
printf '\nROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=enforce\n' >> .claude/rotation/rotation.conf
"$BIN/hardev" manager start >/dev/null || exit 1
B=.claude/bundles/main/tools
mkdir -p "$B"
cat > "$B/bundle.md" <<'PAGE'
# Tools
goal: Update the fixture
kind: batch
predicate: printf '%s\n' 'same=2 of 2'
expect: same=2 of 2
baseline: same=1 of 2
rounds: 1
PAGE
plan() {
  cat > "$B/r1.plan.md" <<PAGE
# Round 1
- goal: Update the fixture
- expect: Fewer stale fixtures
- budget: 1 round
## step tools
- intent: $1
- claim: test/
- accept: \`make test\`
- expect: 2
- baseline: $2
PAGE
}
plan first 1
"$BIN/hardev" bundle open tools >/dev/null && "$BIN/hardev" round bind tools >/dev/null || exit 1
EV=.claude/rotation-state/events.jsonl
RID=$(cat .claude/rotation-state/rotation.current)
printf '{"kind":"step.carry","rotationId":"%s","id":"1-a","ts":1,"step":{"id":"tools","ordinal":2,"reviews":[],"planVersion":"old","text":"tools","class":"general"}}\n' "$RID" >> "$EV"
rule() { "$BIN/hardev" step rule tools change-plan --plan "$1" --reason revised 2>&1; echo "rc=$?"; }
count() { grep -c "\"kind\":\"$1\"" "$EV"; }

plan second ''
out=$(rule "$B/r1.plan.md#tools")
expect_has "a revised plan that fails the mechanical check is refused, saying what" "$out" "field baseline is empty or missing"
plan second 1
cp "$B/r1.plan.md" "$B/r2.plan.md"
expect_has "a copy beside the round's plan file is refused, naming the file" "$(rule "$B/r2.plan.md#tools")" "r1.plan.md, revised in place"
rm -f "${B:?}/r2.plan.md"
expect_eq "…nothing accepted so far but the binding" "$(count rplan.accept) $(count step.ruling)" "1 0"
out=$(rule "$B/r1.plan.md#tools")
expect_has "the plan revised in place is taken by the ruling itself" "$out" "rc=0"
expect_eq "…with one more acceptance, and the step replanned" "$(count rplan.accept) $(count step.ruling) $(count step.replan)" "2 1 1"
out=$(PYTHONPATH="$BIN" python3 -B - "$EV" "$RID" <<'PY'
import hashlib, json, sys
from pathlib import Path
from measured_lib import judge
events = [json.loads(l) for l in open(sys.argv[1])]
body = [e["rplan"] for e in events if e["kind"] == "rplan.accept"][-1]
frozen = Path(body["file"])
assert frozen.stat().st_mode & 0o222 == 0 and hashlib.sha256(frozen.read_bytes()).hexdigest() == body["sha256"]
assert body["stage"] == "final" and body["n"] == 1 and "intent: second" in frozen.read_text()
print(judge(events, sys.argv[2], "main", ".")[1])
PY
)
expect_eq "…the accepted copy is frozen, and the round is judged by it" "$?" 0
case "$out" in *"accepted again"*|*"no longer has"*) bad "…not as a plan accepted behind the binding" "$out" ;; *) ok "…not as a plan accepted behind the binding" ;; esac

echo
echo "change_plan_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
