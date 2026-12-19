#!/usr/bin/env bash
#
# rotation kernel — one-time upgrade permits and the dispatch hooks' own failures, against a throwaway project:
#
#   issue     event.sh refuses a permit.issue without id, type, model, effort or step, with a type roles.tsv does not
#             have, or with an id that is not a file name
#   permit    a permit is taken only by a dispatch of the round it was issued in, of its type and step (and attempt
#             when it names one), that passes the model explicitly; one permit, two dispatches racing for it: one
#             permit.use, the other refused; an effort without a model never takes it
#   errors    under enforce, a hook that fails (tiers.tsv without a column, a payload that is not JSON, no python3)
#             still allows the call and writes one line to rotation-state/hook-errors.log, which doctor.sh reports
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KSRC="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
trap 'rm -rf "${TMP:?}"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
count() { if [ -f "$1" ]; then grep -c "\"$2\"" "$1" || true; else echo 0; fi; }

# a copy of the kernel: the error cases break its tables
KDIR="$TMP/kernel"
mkdir -p "$KDIR"
cp -R "$KSRC/bin" "$KSRC"/*.tsv "$KDIR/"
KBIN="$KDIR/bin"

REPO="$TMP/repo"; STATE="$TMP/state"
mkdir -p "$REPO/.claude/rotation" "$STATE"
git -C "$REPO" init -q -b develop
EV="$STATE/events.jsonl"
CONF="$TMP/rotation.conf"
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
henv() { ( cd "$REPO" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$@" ); }
payload() {  # payload <tool_use_id> <description> <subagent_type> [model] [effort]
  python3 -c '
import json, sys
tid, desc, st, model, effort, cwd = sys.argv[1:7]
ti = {"description": desc, "prompt": "p " + tid, "subagent_type": st}
if model: ti["model"] = model
if effort: ti["effort"] = effort
print(json.dumps({"session_id": "s1", "tool_name": "Agent", "tool_use_id": tid, "tool_input": ti, "cwd": cwd}))' "$1" "$2" "$3" "${4:-}" "${5:-}" "$REPO"
}
pre() { payload "$@" | henv bash "$KBIN/dispatch_hook.sh"; }
decision() { python3 -c '
import json, sys
tid = sys.argv[2]
for l in open(sys.argv[1]):
    e = json.loads(l)
    if e["kind"] == "agent.dispatch" and e["dispatch"]["toolUseId"] == tid:
        print(e["dispatch"]["decision"], (e["dispatch"]["expected"] or {}).get("permit"))' "$EV" "$1"; }
issue() { henv bash "$KBIN/event.sh" permit.issue "$@" 2>&1; }
henv bash "$KBIN/manager_log.sh" start >/dev/null
printf 'r-1796000000-aaaa\n' > "$STATE/rotation.current"

# ── issue: required fields ──────────────────────────────────────────────
out=$(issue permit.id=p0 permit.type=worker permit.model=claude-fable-5-2 permit.effort=medium); rc=$?
expect_has "permit.issue without permit.step: refused" "$rc $out" "^2 event.sh: permit.issue needs permit.step="
out=$(issue permit.type=worker permit.model=m permit.effort=e permit.step=s1); rc=$?
expect_has "permit.issue without permit.id: refused" "$rc $out" "^2 .*permit.id="
out=$(issue permit.id=p0 permit.type=nosuch permit.model=m permit.effort=e permit.step=s1); rc=$?
expect_has "permit.issue with a type roles.tsv does not have: refused" "$rc $out" "^2 .*not a type of roles.tsv"
out=$(issue 'permit.id=../x' permit.type=worker permit.model=m permit.effort=e permit.step=s1); rc=$?
expect_has "permit.issue with an id that is not a file name: refused" "$rc $out" "^2 .*permit.id"
expect_eq "nothing issued so far" "$(count "$EV" permit.issue)" "0"

# ── permit: bound to round, type, step; model required; single use ─────
issue permit.id=p-old permit.type=worker permit.model=claude-fable-5-2 permit.effort=medium permit.step=s1 >/dev/null
printf 'r-1796000001-bbbb\n' > "$STATE/rotation.current"
pre t1 "s1#1 old round" rotation:worker fable medium >/dev/null
expect_eq "a permit of an earlier round: not taken, refused" "$(decision t1)" "deny None"
issue permit.id=p1 permit.type=worker permit.model=claude-fable-5-2 permit.effort=medium permit.step=s2 permit.attempt=int:2 >/dev/null
pre t2 "s3#2 other step" rotation:worker fable medium >/dev/null
expect_eq "another step: not taken" "$(decision t2)" "deny None"
pre t3 "s2#1 other attempt" rotation:worker fable medium >/dev/null
expect_eq "the permit's step, another attempt: not taken" "$(decision t3)" "deny None"
pre t4 "s2#2 no step prefix" rotation:worker "" medium >/dev/null
expect_eq "effort without model: not taken" "$(decision t4)" "allow None"
pre t5 "s2#2 the escalation" rotation:worker fable medium >/dev/null
expect_eq "its round, type, step, attempt, model: taken" "$(decision t5)" "allow p1"
expect_eq "…once: one permit.use" "$(count "$EV" permit.use)" "1"
pre t6 "s2#2 again" rotation:worker fable medium >/dev/null
expect_eq "a spent permit is not taken again" "$(decision t6)" "deny None"
issue permit.id=p2 permit.type=worker permit.model=claude-fable-5-2 permit.effort=medium permit.step=s5 >/dev/null
for i in 1 2 3 4; do pre "tr$i" "s5#1 race $i" rotation:worker fable medium >/dev/null & done
wait
expect_eq "four dispatches racing for one permit: one takes it" "$(count "$EV" permit.use)" "2"
expect_eq "…the other three are refused" \
  "$(for i in 1 2 3 4; do decision "tr$i"; done | sort | uniq -c | awk '{printf "%s:%s ", $1, $2}')" "1:allow 3:deny "

# ── errors: the hook fails, the call goes through, the failure is on record ──
ERR="$STATE/hook-errors.log"
# the broken kernel table is read only while ~/.config/rotation is absent; the fixture made one for worker-backend
worker_backend_none
python3 - "$KDIR/tiers.tsv" <<'PY'
import sys
p = sys.argv[1]
rows = [l.split("\t") for l in open(p).read().split("\n") if l and not l.startswith("#")]
h = rows[0].index("effort")
open(p, "w").write("\n".join("\t".join(r[:h] + r[h + 1:]) for r in rows) + "\n")
PY
out=$(pre te1 "s9#1 broken table" rotation:worker sonnet low); rc=$?
expect_eq "tiers.tsv without the effort column: exit 0, no refusal" "$rc [$out]" "0 []"
expect_eq "…one line in hook-errors.log" "$(grep -c . "$ERR" 2>/dev/null || echo 0)" "1"
expect_has "…naming the hook and the error" "$(tail -1 "$ERR")" "dispatch_hook	exit 1: .*TableError: .*tiers.tsv: missing columns effort"
cp "$KSRC/tiers.tsv" "$KDIR/tiers.tsv"
worker_backend subagent
out=$(printf 'not json' | henv bash "$KBIN/dispatch_hook.sh"); rc=$?
expect_eq "a payload that is not JSON: exit 0, no refusal" "$rc [$out]" "0 []"
expect_eq "…a second line" "$(grep -c . "$ERR")" "2"
NOPY="$TMP/nopy"
mkdir -p "$NOPY"
for d in /bin /usr/bin /usr/local/bin /opt/homebrew/bin; do
  [ -d "$d" ] || continue
  for f in "$d"/*; do
    n=$(basename "$f")
    case "$n" in python3*|python) continue ;; esac
    [ -e "$NOPY/$n" ] || ln -s "$f" "$NOPY/$n"
  done
done
out=$(payload tn1 "s9#1 no python" rotation:worker sonnet low | (cd "$REPO" && env -u CODEX_THREAD_ID PATH="$NOPY" CLAUDE_CODE_SESSION_ID=s1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null bash "$KBIN/dispatch_hook.sh")); rc=$?
expect_eq "no python3: exit 0, no refusal" "$rc [$out]" "0 []"
expect_has "…the line says so" "$(tail -1 "$ERR")" "dispatch_hook	python3 not found"
out=$(printf '{"agent_id":"a1","agent_transcript_path":"/x"}' | (cd "$REPO" && env PATH="$NOPY" ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null bash "$KBIN/subagent_stop_hook.sh")); rc=$?
expect_eq "SubagentStop without python3: exit 0" "$rc" "0"
expect_has "…on record too" "$(tail -1 "$ERR")" "subagent_stop_hook	python3 not found"
out=$(henv bash "$KBIN/doctor.sh" 2>&1)
expect_has "doctor.sh reports the hook errors" "$out" "^WARN hook.errors 4 line\(s\) in .*hook-errors.log, last: .*subagent_stop_hook python3 not found"

echo
echo "permit_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
