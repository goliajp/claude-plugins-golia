#!/usr/bin/env bash
# The best-tier roles as marspot helpers: `hardev agent launch` and `hardev agent wait`, and what the review accounting
# makes of them. marspot-peer is the stand-in of fixtures/, first on PATH.
#
#   combos   a Claude and a Codex manager × a Claude and a Codex helper: `wait` takes the verdict from the result, and only
#            then does it clear the redesign
#   verdict  nobody answers for a helper, and a helper without a result confirms nothing
#   launch   the arguments, the task text and the records
#   refusals handwritten helper events, a launch from outside the round, the subagent dispatch of these roles
#   account  no_account moves to the other family; neither having one is a stop
#   check    another model or effort is a deviation, none reported is unverified
#   wait     an interrupted wait, a prompt, no result, a helper that is gone, a closed round, marspot down: each its own
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"

# ── four combinations ───────────────────────────────────────────────────
for manager in claude codex; do
  for helper in claude codex; do
    c="$manager manager, $helper helper"
    fresh "$manager"
    redesign
    eq "$c: the step is held for a redesign" "$(py hold)" redesign
    started reviewer-plan --step s1 --try 1 --task-file "$TASK" --family "$helper"
    eq "$c: launched" "$rc" 0
    eq "$c: pending, the hold stands" "$(py 'hold, row["status"]')" "('redesign', 'pending')"
    if [ "$helper" = codex ]; then finish 1701 gpt-6.3-astra medium; else finish 1701; fi
    collected
    has "$c: wait collects" "$rc $out" "^0 COLLECTED dispatch=$ID type=reviewer-plan status=ok result=$STATE/results/$ID.md"
    eq "$c: the result is kept in the state directory" "$(cat "$STATE/results/$ID.md")" 'REVIEW pass n=0'
    eq "$c: the review counts and clears the hold" "$(py 'hold, row["status"], row["state"]')" "('clear', 'linked', 'completed')"
    eq "$c: the verdict is the result's, under the helper's id" \
      "$(py '[last("design.review")["design"][k] for k in ("reviewer", "verdict", "points", "type")]')" "['marspot-1701', 'pass', 0, 'design']"
    eq "$c: verified against the table row" "$(py 'checks[-1]["kind"], checks[-1]["expected"]["row"]')" \
      "('agent.verified', '$([ "$helper" = codex ] && echo t7 || echo t1)')"
    eq "$c: the helper is stopped" "$(cat "$STANDIN/helpers.json")" '[]'
    collected
    eq "$c: waiting again reports the same and records nothing more" \
      "$rc $(py 'len(of("agent.end")), len(checks), len(of("design.review")), len(of("review.rejected"))')" '0 (1, 1, 1, 0)'
  done
done

# ── whose verdict ───────────────────────────────────────────────────────
fresh claude
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
out=$(submit pass 2>&1); rc=$?
has 'the manager cannot answer for the helper' "$rc $out" '^2 .*recorded only by hardev agent wait'
out=$(submit pass "$ID" 2>&1); rc=$?
has '…nor under the dispatch id' "$rc $out" '^2 .*recorded only by hardev agent wait'
out=$(event design.review design.step=s1 design.reviewer="reviewer-plan-$ID" design.verdict=pass 2>&1); rc=$?
has '…nor under its name alone' "$rc $out" '^2 .*recorded only by hardev agent wait'
out=$(event design.review design.step=s1 design.reviewer=marspot-1701 design.dispatch="$ID" design.verdict=pass hook.event=HelperStop 2>&1); rc=$?
has '…nor claiming the hook' "$rc $out" '^2 .*only by the kernel'
eq 'none of them is on record' "$(py 'len(of("design.review"))')" 0
inject pass
finish 1701
printf 'REVIEW changes n=2\n1. …\n' > "$STANDIN/1701/result.md"
collected
eq "a verdict written into the log is not the helper's: its own counts" \
  "$rc $(py '[(r["verdict"], r["points"], r["authority"]) for r in row["results"]], hold')" "0 ([('fail', 2, 'confirmed')], 'redesign')"
fresh claude
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
inject pass HelperStop
standin patch 1701 '{"state":"stopped"}'
collected
eq 'a helper that wrote no result confirms no earlier verdict' "$rc $(py 'row["status"], hold, len(checks)')" "1 ('pending', 'redesign', 0)"
plant() { mkdir -p "$STATE/results"; echo 'REVIEW pass n=0' > "$STATE/results/$ID.md"; }
for end in stopped gone; do
  fresh claude
  redesign
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  plant
  if [ "$end" = gone ]; then echo '[]' > "$STANDIN/helpers.json"; else standin patch 1701 '{"state":"stopped"}'; fi
  collected
  has "a planted copy of the result is not the helper's, $end without one" \
    "$rc $(py 'last("agent.end")["agent"]["status"], hold, len(checks), len(of("design.review"))') $(flat "$out")" \
    "^[14] \('(fail|abandoned)', 'redesign', 0, 0\) .*result=-"
done
for end in stopped gone; do
  fresh claude
  redesign
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  plant
  sha=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATE/results/$ID.md")
  event x.note check.dispatch="$ID" check.via=helper check.resultSha="$sha" >/dev/null 2>&1
  if [ "$end" = gone ]; then echo '[]' > "$STANDIN/helpers.json"; else standin patch 1701 '{"state":"stopped"}'; fi
  collected
  has "a planted copy vouched for by a handwritten event of another kind is not the helper's, $end" \
    "$rc $(py 'last("agent.end")["agent"]["status"], hold, len([c for c in checks if c["kind"] != "x.note"]), len(of("design.review"))') $(flat "$out")" \
    "^[14] \('(fail|abandoned)', 'redesign', 0, 0\) .*result=-"
done
fresh claude
redesign
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
plant
finish 1701
printf 'REVIEW changes n=1\n' > "$STANDIN/1701/result.md"
collected
eq "a planted copy gives way to the helper's own result" "$rc $(py 'last("design.review")["design"]["verdict"], hold') $(cat "$STATE/results/$ID.md")" \
  "0 ('fail', 'redesign') REVIEW changes n=1"
for first in 'REVIEW pass n=2' 'REVIEW changes n=0' 'The plan is fine: REVIEW pass n=0'; do
  fresh claude
  redesign
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  finish 1701
  printf '%s\n' "$first" > "$STANDIN/1701/result.md"
  collected
  has "no verdict is guessed from '$first'" "$rc $(py 'row["status"], hold') $(flat "$out")" "^0 \('missing', 'redesign'\) .*does not start with"
done

# ── what launch passes and records ──────────────────────────────────────
fresh claude
started reviewer-plan --step s3 --try 2 --task-file "$TASK" --bundle b1
argv=$(standin argv)
flags="$KDIR/bin/claude-md-omit.json"
has 'a claude reviewer-plan leaves the instructions out through a settings file' "$argv" "\"--settings\", \"$flags\", \"--strict-mcp-config\""
eq '…and keeps every settings source, so user hooks and permissions.deny still load' "$(grep -c setting-sources <<<"$argv")" 0
settings() { python3 -c 'import json, sys; s = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }
eq 'the omit file leaves out every instruction file, AGENTS.md among them' "$(settings "$flags" 's["claudeMdExcludes"]')" \
  "['**/CLAUDE.md', '**/CLAUDE.local.md', '**/AGENTS.md', '**/.claude/rules/**', '**/.claude-shared/**', '**/.claude-profile-*/**']"
eq '…keeps auto memory on, so a plan review sees the project memory' "$(settings "$flags" '"autoMemoryEnabled" in s')" False
eq '…turns the rotation plugin off, whose hooks would rewrite kernel.path and take a pending intent' \
  "$(settings "$flags" 's["enabledPlugins"]')" "{'rotation@golia': False}"
eq '…marks the helper for the user hooks and sets nothing else' "$(settings "$flags" 's["env"], sorted(s)')" \
  "({'ROTATION_HELPER': '1'}, ['claudeMdExcludes', 'enabledPlugins', 'env'])"
has 'model, effort, budget and title are explicit' "$argv" \
  '"--model", "claude-fable-5-2", "--effort", "medium", "--budget", "60", .*"--title", "plan-review: s3#2"'
text=$(standin text)
eq 'the task starts with the role file' "$(head -1 <<<"$text")" "Read $KDIR/roles/reviewer-plan.md first and follow it."
has 'the task carries the task file' "$text" '^Review the plan at plan.md.$'
has 'the task says where the verdict is read from' "$text" 'first line of your result file'
has 'launch prints the wait command' "$out" "^wait: .*hardev --project $REPO agent wait $ID$"
eq 'the dispatch record' \
  "$(py '[last("agent.dispatch")["dispatch"][k] for k in ("via","family","type","step","attempt","decision")] + [last("agent.dispatch")["dispatch"]["caller"]["session"]]')" \
  "['helper', 'claude', 'reviewer-plan', 's3', 2, 'allow', 's1']"
eq 'the dispatch is written before the start' "$(py '[e["kind"] for e in events][-2:]')" "['agent.dispatch', 'agent.start']"
mkdir -p "$TMP/wt"
started debug --step s3 --try 2 --task-file "$TASK" --worktree "$TMP/wt"
argv=$(standin argv)
has 'debug runs in the worktree it is given' "$argv" "\"--cwd\", \"$TMP/wt\""
keep="$KDIR/bin/claude-md-keep.json"
has 'debug keeps its instructions and gets only the plugin and env file' "$argv" "\"--settings\", \"$keep\", \"--json\""
eq '…with every settings source' "$(grep -c -e setting-sources -e strict-mcp-config <<<"$argv")" 0
eq 'the keep file turns the rotation plugin off and marks the helper, nothing else' "$(settings "$keep" 's')" \
  "{'enabledPlugins': {'rotation@golia': False}, 'env': {'ROTATION_HELPER': '1'}}"
has 'debug is told the name of its commit trailer' "$(standin text)" "your agent name is debug-$ID"
started designer --task-file "$TASK"
has 'designer gets the keep file too' "$(standin argv)" "\"--settings\", \"$keep\", \"--json\""
started designer --task-file "$TASK" --family codex
eq 'a codex helper gets no settings file' "$(grep -c -e '--settings' <<<"$(standin argv)")" 0
touch "$STANDIN/refuse_settings"
lines() { wc -l < "$1" | tr -d ' '; }
before="$(lines "$STANDIN/starts.jsonl") $(lines "$STANDIN/launched")"
out=$(launch reviewer-plan --step s3 --task-file "$TASK" --try 1 2>&1); rc=$?
has 'marspot refusing the settings file stops the launch and names the ways out' "$rc $(flat "$out")" \
  '^1 .*\(bad_request\): the role.s settings key .* bypass permission mode, or launch with --family codex'
eq '…and no longer offers ROTATION_BEST_VIA=subagent' "$(grep -c ROTATION_BEST_VIA <<<"$out")" 0
eq '…ends the dispatch, starts no helper and tries no other family' \
  "$(py 'last("agent.end")["agent"]["status"], last("agent.end")["agent"]["reason"]') $(lines "$STANDIN/starts.jsonl") $(lines "$STANDIN/launched")" \
  "('abandoned', 'bad_request') $(( ${before% *} + 1 )) ${before#* }"
rm "$STANDIN/refuse_settings"
out=$(launch worker --task-file "$TASK" 2>&1); rc=$?
has 'a role that is not best tier is refused' "$rc $out" '^2 .*dispatch it as a subagent'
out=$(launch reviewer-plan --step s3 --task-file "$TASK" 2>&1); rc=$?
has '--step without --try is refused' "$rc $out" '^2 .*go together'
worker_backend subagent
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
has 'where the worker implementation is subagent, launch stops and says to dispatch a subagent' "$rc $out" \
  '^2 .*worker implementation is subagent.*dispatch this role as a subagent'
eq '…and names no ROTATION_BEST_VIA' "$(grep -c ROTATION_BEST_VIA <<<"$out")" 0
worker_backend helper "$TMP/path/marspot-peer"

# ── refusals ────────────────────────────────────────────────────────────
fresh claude
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
before=$(wc -l < "$EV")
refused() { out=$(event "$@" 2>&1); rc=$?; has "handwritten: ${*/$ID/<id>}" "$rc $out" '^2 event.sh: '; }
refused agent.dispatch dispatch.id=h-0000000000000000 dispatch.via=helper dispatch.decision=allow
refused agent.verified check.dispatch="$ID" check.agentId=marspot-1701
refused agent.unverified check.dispatch="$ID" check.agentId=marspot-1701
refused agent.start agent.name=x agent.id=marspot-9 agent.role=reviewer agent.via=helper
refused agent.start agent.name=x agent.id=x agent.role=reviewer agent.review.family=claude agent.review.type=reviewer-plan \
  agent.review.dispatch="$ID" agent.review.step=s1 agent.review.attempt=int:1
refused agent.end agent.name=x agent.id=marspot-1701 agent.status=ok
refused agent.end agent.name=x dispatch.id="$ID" agent.status=ok
refused agent.end agent.name=x dispatch.id="$ID" hook.event=HelperStop
eq 'none of them reached the log' "$(wc -l < "$EV")" "$before"
out=$(cd "$REPO" && env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID=stranger HARDEV_KERNEL=self ROTATION_PROJECT_DIR="$REPO" \
  ROTATION_STATE_DIR="$STATE" ROTATION_CONF="$CONF" ROTATION_PROJECT_SH=/dev/null "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'a session outside the round cannot launch' "$rc $out" '^3 .*neither this round'
event agent.start agent.name=ex agent.id="$THREAD" agent.role=rotation >/dev/null
MANAGER=codex
started designer --task-file "$TASK"
MANAGER=claude
has 'a registered codex executor can, and takes its own family' "$rc $out" '^0 LAUNCHED .* family=codex '
hook() {
  printf '{"session_id":"s1","tool_name":"Agent","tool_use_id":"tu-%s","cwd":"%s","tool_input":{"subagent_type":"rotation:%s","description":"s1#1 x","prompt":"p"}}' \
    "$1" "$REPO" "$1" | run bash "$BIN/dispatch_hook.sh"
}
for ty in designer reviewer-plan debug; do
  has "the hook refuses an Agent call of $ty and names launch" "$(hook "$ty")" "\"deny\".*hardev agent launch $ty"
done
eq 'a main-tier role is dispatched as before' "$(hook worker)" ''
printf 'ROTATION_DISPATCH_MODE=observe\n' > "$CONF"
has 'observe mode refuses it too, and records the hold' "$(hook designer)$(py 'last("agent.dispatch")["dispatch"]["held"][0]["hold"]')" \
  '"deny".*hardev agent launch designer.*best-via$'
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
worker_backend subagent
eq 'where the worker implementation is subagent the Agent call passes' "$(hook debug)" ''
worker_backend helper "$TMP/path/marspot-peer"

# ── no account ──────────────────────────────────────────────────────────
fresh claude
echo '["claude"]' > "$STANDIN/no_account"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
has 'no claude account: the codex helper is started' "$rc $(flat "$out")" '^0 .*family=codex model=gpt-6.3-astra'
eq 'the first dispatch is abandoned for it' "$(py '[(e["agent"]["status"], e["agent"]["reason"]) for e in of("agent.end")]')" "[('abandoned', 'no_account')]"
eq 'two dispatches, two families' "$(py '[e["dispatch"]["family"] for e in of("agent.dispatch")]')" "['claude', 'codex']"
finish 1701 gpt-6.3-astra medium
collected
eq 'the abandoned dispatch is no review without a result' \
  "$(py '[(r["state"], r["status"]) for r in ledger.report()["dispatches"]], ledger.report()["completed"]')" \
  "([('abandoned', 'abandoned'), ('completed', 'linked')], 1)"
has 'the close report lists it apart' "$(PYTHONPATH="$BIN" PYTHONDONTWRITEBYTECODE=1 python3 -c '
import sys; from dispatch_audit import read_events; from review_accounting import Reviews; from review_report import markdown
print("\n".join(markdown(Reviews(read_events(sys.argv[1]), "r-1").report())))' "$EV")" '^- abandoned dispatches, no review expected: `h-[0-9a-f]{16}` \(reviewer-plan s1#1\)$'
eq 'the close adds no agent.unverified for it' "$(PYTHONDONTWRITEBYTECODE=1 python3 "$BIN/dispatch_audit.py" unverified "$EV" r-1)" ''
fresh codex
echo '["claude","codex"]' > "$STANDIN/no_account"
started designer --task-file "$TASK"
has 'no account in either family: exit 4 with both reasons' "$rc $(flat "$out")" '^4 .*nothing is running.*gpt-6.3-astra.*2026-12-18.*claude-fable-5-2'
eq 'both dispatches are closed' "$(py '[(e["dispatch"]["family"]) for e in of("agent.dispatch")], len(of("agent.end"))')" "(['codex', 'claude'], 2)"
eq 'recover has none to collect' "$(run bash "$BIN/recover.sh" --no-probe 2>&1 | grep -c 'not collected')" 0
touch "$STANDIN/down"
started designer --task-file "$TASK"
has 'marspot down: exit 1, the other family is not tried' "$rc $(py 'len(of("agent.dispatch"))') $(flat "$out")" '^1 3 .*did not start'

# ── what it ran on ──────────────────────────────────────────────────────
checked() { py '(checks[-1]["kind"], checks[-1]["diff"], checks[-1]["actual"]["model"], checks[-1]["actual"]["effort"])'; }
fresh claude
started designer --task-file "$TASK"
standin patch 1701 '{"effective":{"model":"claude-opus-5-5","effort":"medium"}}'
finish 1701; collected
eq 'a claude helper on another model is a deviation' "$(checked)" "('agent.deviation', ['model'], 'claude-opus-5-5', 'medium')"
started designer --task-file "$TASK"
standin patch 1702 '{"effective":{"model":"claude-fable-5-2","effort":"high"}}'
finish 1702; collected
eq 'another effort too' "$(checked)" "('agent.deviation', ['effort'], 'claude-fable-5-2', 'high')"
started designer --task-file "$TASK"
standin patch 1703 '{"effective":null}'
finish 1703; collected
eq 'no effective model reported is unverified' "$(checked)" "('agent.unverified', [], None, None)"
started designer --task-file "$TASK" --family codex
finish 1704 gpt-6.2-sol medium; collected
eq 'a codex helper on another model is a deviation' "$(checked)" "('agent.deviation', ['model'], 'gpt-6.2-sol', 'medium')"
started designer --task-file "$TASK" --family codex
finish 1705; collected
eq 'a codex helper without a rollout is unverified' "$(checked)" "('agent.unverified', [], None, None)"

# ── how a wait ends ─────────────────────────────────────────────────────
fresh claude
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
wait_for "$ID" >/dev/null 2>&1 &
job=$!
until grep -q "helper wait $ID" "$EV"; do kill -0 "$job" 2>/dev/null || break; sleep 0.1; done
kill "$(py 'last("process.start")["process"]["pid"]')"
wait "$job" 2>/dev/null
eq 'a wait that is killed leaves the dispatch open' "$(py 'len(of("agent.end"))')" 0
out=$(run bash "$BIN/recover.sh" --no-probe 2>&1)
has 'recover lists it with the command' "$out" "^  $ID reviewer-plan step=s1#1 helper=repo#1701 .*: hardev agent wait $ID$"
has 'its state comes from the helper list' "$out" "reviewer-plan-$ID .*transcript=alive"
printf '{"1701":{"budget_left_s":300,"running_s":3300}}\n{}\n{"1701":{"state":"stopped"}}\n' > "$STANDIN/steps.jsonl"
echo 'No fixed form here.' > "$STANDIN/1701/result.md"
collected
has 'the next wait collects it' "$rc $(flat "$out")" "^0 .*COLLECTED dispatch=$ID"
eq 'a short budget was extended once' "$(grep -c '^helper extend' "$STANDIN/calls")" 1
eq 'recover no longer lists it' "$(run bash "$BIN/recover.sh" --no-probe 2>&1 | grep -c 'not collected')" 0

started reviewer-plan --step s1 --try 1 --task-file "$TASK"
standin patch 1702 '{"state":"stopped"}'
printf 'Bash command\n\n  make clean\n\nDo you want to proceed?\n ❯ 1. Yes\n   2. No, and tell Claude what to do differently (esc)\n\n Esc to cancel · Tab to amend\n' \
  > "$STANDIN/1702/screen"
collected
has 'stopped at a permission prompt: exit 3 with the question' "$rc $(flat "$out")" '^3 PROMPT .*make clean.*Do you want to proceed'
eq 'at the first look, with nothing recorded' "$(grep -c '^pane read repo#1702' "$STANDIN/calls") $(py 'len(of("agent.end"))')" '1 1'
printf '  $ make clean\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\n  Press enter to confirm or esc to cancel\n' > "$STANDIN/1702/screen"
collected
eq 'the codex form of the prompt too' "$rc" 3
printf 'I could not write the file.\n' > "$STANDIN/1702/screen"
collected
has 'stopped without a result: exit 1 with the end of its screen' "$rc $(flat "$out")" '^1 .*without a result file.*could not write the file.*status=fail result=-'
eq 'recorded as failed' "$(py 'last("agent.end")["agent"]["status"], last("agent.end")["agent"]["reason"]')" "('fail', 'no result file')"
eq 'the close counts it as a review without a result' "$(py 'row["status"]')" missing

started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo '{"1703":null}' > "$STANDIN/steps.jsonl"
collected
eq 'a helper that is gone with no result: exit 4, abandoned' "$rc $(py 'last("agent.end")["agent"]["status"], row["state"]')" "4 ('abandoned', 'abandoned')"
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
echo 'REVIEW pass n=0' > "$STANDIN/1704/result.md"
echo '{"1704":null}' > "$STANDIN/steps.jsonl"
collected
eq 'gone with its result there: collected, unverified' "$rc $(py 'last("agent.end")["agent"]["status"], checks[-1]["kind"]')" "0 ('ok', 'agent.unverified')"

started reviewer-plan --step s1 --try 1 --task-file "$TASK"
touch "$STANDIN/down"
collected
eq 'marspot down: exit 6, the dispatch stays open' "$rc $(py 'ID in str(of("agent.end"))')" '6 False'
mv "$STANDIN/down" "$STANDIN/up"
finish 1705
printf 'r-2\n' > "$STATE/rotation.current"
collected
has 'the round closed first: exit 5, the result is kept' "$rc $(flat "$out")" "^5 .*COLLECTED .*status=late result=$STATE/results/$ID.md"
eq 'one review.rejected under the old round' \
  "$(py '[(e["reviewRejection"]["class"], e["rotationId"]) for e in of("review.rejected")]')" "[('late-end', 'r-1')]"
eq 'no check, and the verdict does not count' "$(py 'ID in str(checks), row["status"]')" "(False, 'pending')"
out=$(wait_for h-ffffffffffffffff 2>&1); rc=$?
has 'an unknown dispatch is a usage error' "$rc $out" '^2 .*no allowed helper dispatch'

# a launch cut off after marspot started the helper: no agent.start on record
fresh claude
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
grep -v '"kind":"agent.start"' "$EV" > "$TMP/cut" && cp "$TMP/cut" "$EV"
finish 1701
collected
eq 'a cut-off launch is found by its label, registered and collected' \
  "$rc $(py 'last("agent.start")["agent"]["id"], last("agent.end")["agent"]["status"]')" "0 ('marspot-1701', 'ok')"
started designer --task-file "$TASK"
grep -v '"id":"marspot-1702"' "$EV" > "$TMP/cut" && cp "$TMP/cut" "$EV"
echo '[]' > "$STANDIN/helpers.json"
collected
eq 'no helper yet and the dispatch is recent: wait again, nothing recorded' "$rc $(py 'len(of("agent.end"))')" '6 1'

# ── an end that cannot be recorded, and a marspot that hangs ────────────
fresh claude
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
finish 1701
mkdir -p "$TMP/noend"
cat > "$TMP/noend/bash" <<STUB
#!/bin/sh
case "\$*" in *autorun_record_with_review_receipt*\ agent.end\ *) exit 1 ;; esac
exec "$(command -v bash)" "\$@"
STUB
chmod +x "$TMP/noend/bash"
out=$(PATH="$TMP/noend:$PATH" wait_for "$ID" 2>&1); rc=$?
has 'an end that is not recorded: exit 6' "$rc $(flat "$out")" '^6 .*could not be recorded'
eq '…the result is copied and the helper still there' "$(cat "$STATE/results/$ID.md") $(grep -c '^helper stop' "$STANDIN/calls")" 'REVIEW pass n=0 0'
echo '[]' > "$STANDIN/helpers.json"
mv "$STANDIN/1701/result.md" "$TMP/away"
cp "$EV" "$TMP/unended"
cp "$STATE/results/$ID.md" "$TMP/copy"
echo 'REVIEW pass n=0, edited' > "$STATE/results/$ID.md"
collected
eq 'helper and result gone, the copy changed since: abandoned' "$rc $(py 'last("agent.end")["agent"]["status"]')" '4 abandoned'
cp "$TMP/unended" "$EV"
cp "$TMP/copy" "$STATE/results/$ID.md"
collected
eq 'helper and result gone, the copy counts: collected, not abandoned' \
  "$rc $(py 'last("agent.end")["agent"]["status"], row["status"], len(checks), len(of("design.review"))')" "0 ('ok', 'linked', 1, 1)"

mkdir "$TMP/quick"
cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$TMP/quick/"
sed 's/^TIMEOUT = 60 /TIMEOUT = 1 /' "$BIN/helper_lib.py" > "$TMP/quick/bin/helper_lib.py"
KERNEL_BIN=$BIN
fresh claude
started reviewer-plan --step s1 --try 1 --task-file "$TASK"
touch "$STANDIN/hang"
BIN="$TMP/quick/bin"
collected
BIN=$KERNEL_BIN
has 'marspot hangs: exit 6, the dispatch stays open' "$rc $(py 'len(of("agent.end"))') $(flat "$out")" '^6 0 .*timeout.*did not answer within 1 s'
mv "$STANDIN/hang" "$STANDIN/hang_start"
BIN="$TMP/quick/bin"
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
BIN=$KERNEL_BIN
ID=$(printf '%s\n' "$out" | sed -n 's/.* agent wait \(h-[0-9a-f]*\).*/\1/p')
has 'a start that hangs: exit 6 with the wait command, not abandoned' "$rc $(py 'len(of("agent.end"))') $(flat "$out")" '^6 0 .*may be running.*agent wait h-'
finish 1702
collected
eq 'the helper it did start is collected' "$rc $(py 'last("agent.end")["agent"]["id"]')" '0 marspot-1702'

# ── the machine's worker implementation ─────────────────────────────────
# PATH without any marspot-peer: worker-backend's path is the only way to the stand-in
nopeer=""
IFS=: read -r -a dirs <<<"$PATH"
for d in "${dirs[@]}"; do [ -x "$d/marspot-peer" ] || nopeer="$nopeer${nopeer:+:}$d"; done
fresh claude
started designer --task-file "$TASK"
has 'helper, no key in the conf: launch designer starts it' "$rc $out" '^0 LAUNCHED .* family=claude '
printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_BEST_VIA=subagent\n' > "$CONF"
started designer --task-file "$TASK"
has 'helper, the conf still says ROTATION_BEST_VIA=subagent: it starts all the same' "$rc $out" '^0 LAUNCHED '
printf 'ROTATION_DISPATCH_MODE=enforce\n' > "$CONF"
PATH="$nopeer" started designer --task-file "$TASK"
has 'worker-backend names the stand-in, none on PATH: launch starts it' "$rc $out" '^0 LAUNCHED '
printf '#!/bin/sh\necho helper\n' > "$HOME/.config/rotation/worker-backend"
started designer --task-file "$TASK"
has 'worker-backend says helper with no path, marspot-peer on PATH: launch starts it' "$rc $out" '^0 LAUNCHED '
printf '#!/bin/sh\nprintf "helper\\tHOME unset, x\\n"\n' > "$HOME/.config/rotation/worker-backend"
started designer --task-file "$TASK"
has 'worker-backend gives a reason, not a path, in its second column: marspot-peer on PATH starts it' "$rc $out" '^0 LAUNCHED '
worker_backend helper "$TMP/path/marspot-peer"
out=$(run env ROTATION_MARSPOT_PEER=/nonexistent "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'a ROTATION_MARSPOT_PEER brought in from outside is not used' "$rc $out" '^0 LAUNCHED '
worker_backend helper "$TMP/path/marspot-peer"

# a subagent of a best-tier type registered by hand: refused where the implementation is helper
fresh claude
register() { run env ROTATION_AGENT_ID="$1" ROTATION_AGENT_TYPE="$2" bash "$BIN/agent_log.sh" start "$1-name" "$3" claude-fable-5-2 2>&1; }
out=$(register d9 designer manager); rc=$?
has 'helper: agent_log.sh start of a designer subagent is refused and names launch' "$rc $(flat "$out")" \
  '^3 .*started as a subagent.*Stop it.*hardev agent launch designer'
eq '…and records no agent.start' "$(py '[e["agent"]["name"] for e in of("agent.start")]')" '[]'
out=$(register r9 reviewer-plan reviewer); rc=$?
eq 'helper: a reviewer-plan subagent is refused too' "$rc" 3
# tables_lib imports shutil: one that raises makes the embedded python fail with neither a refusal nor a TableError
mkdir -p "$TMP/badpy"
echo 'raise RuntimeError("broken")' > "$TMP/badpy/shutil.py"
out=$(run env PYTHONPATH="$TMP/badpy" ROTATION_AGENT_ID=x9 ROTATION_AGENT_TYPE=designer bash "$BIN/agent_log.sh" start x9-name manager claude-fable-5-2 2>&1); rc=$?
eq 'agent_log.sh start: the embedded python failing otherwise is exit 2, not its own 1' "$rc $(py '[e["agent"]["name"] for e in of("agent.start")]')" '2 []'
out=$(register w9 worker worker); rc=$?
eq 'helper: a worker registers as before' "$rc $(py 'last("agent.start")["agent"]["name"]')" '0 w9-name'
started designer --task-file "$TASK"
eq 'launch designer registers it itself, via=helper' "$rc $(py 'last("agent.start")["agent"]["via"], last("agent.start")["agent"]["role"]')" \
  "0 ('helper', 'manager')"
worker_backend subagent
out=$(register d8 designer manager); rc=$?
eq 'subagent: the designer subagent registers as before' "$rc $(py 'last("agent.start")["agent"]["name"]')" '0 d8-name'
worker_backend helper "$TMP/path/marspot-peer"

# a claude helper in a directory with a dot: marspot would not see it stop
fresh claude
mkdir -p "$REPO/.tmp/worktrees/x"
before=$(wc -l < "$EV")
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'claude, --worktree under .tmp/worktrees: refused with the reason' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $REPO/.tmp/worktrees/x: the path has a dot in it.*--family codex"
eq '…nothing recorded, nothing started' "$(wc -l < "$EV") $(grep -c . "$STANDIN/starts.jsonl" 2>/dev/null || echo 0)" "$before 0"
started debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" --family codex
has 'the same worktree with --family codex: started' "$rc $out" '^0 LAUNCHED .* family=codex '
first=$ID
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'the same launch again without --family: EXISTS for the codex one, not the dot refusal' "$rc $(flat "$out")" \
  "^0 EXISTS dispatch=$first .*wait: .*agent wait $first"
# the check reads the real path: a link without a dot to a dotted directory is refused, the other way round is not
ln -s "$REPO/.tmp/worktrees/x" "$TMP/xlink"
out=$(launch debug --step s2 --try 1 --task-file "$TASK" --worktree "$TMP/xlink" 2>&1); rc=$?
has 'claude, --worktree a link to a dotted directory: refused, naming the real path' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $REPO/.tmp/worktrees/x: the path has a dot"
mkdir -p "$TMP/plain"
ln -s "$TMP/plain" "$TMP/x.link"
started debug --step s3 --try 1 --task-file "$TASK" --worktree "$TMP/x.link"
has 'claude, --worktree a dotted link to a directory without a dot: started' "$rc $out" '^0 LAUNCHED .* family=claude '
fresh codex
echo '["codex"]' > "$STANDIN/no_account"
out=$(launch debug --step s1 --try 1 --task-file "$TASK" --worktree "$REPO/.tmp/worktrees/x" 2>&1); rc=$?
has 'codex has no account, claude is tried in the dotted worktree: refused, exit 4' "$rc $(flat "$out")" \
  '^4 .*gpt-6.3-astra.*a claude helper cannot run in .*the path has a dot in it'
eq '…only the codex dispatch, ended; no claude start' \
  "$(py '[(e["dispatch"]["family"]) for e in of("agent.dispatch")], len(of("agent.end"))') $(grep -c '"claude"' "$STANDIN/starts.jsonl")" \
  "(['codex'], 1) 0"
DOTTED="$TMP/a.b/repo"
mkdir -p "$DOTTED/.claude/rotation"
git -C "$DOTTED" init -q -b develop
fresh claude
REAL_REPO=$REPO
REPO=$DOTTED
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
REPO=$REAL_REPO
has 'claude, a project under a dotted directory, no --worktree: refused' "$rc $(flat "$out")" \
  "^2 agent launch: a claude helper cannot run in $TMP/a.b/repo: the path has a dot"
rm -rf "${REPO:?}/.tmp"

# a designer between two rounds: the trigger has published the next round, no executor is registered yet
fresh claude
python3 - "$EV" "$STATE/rotations.jsonl" <<'PY'
import json, sys
open(sys.argv[1], "a").write(json.dumps({"id": "e1", "ts": 2, "at": "x", "kind": "rotation.end", "rotationId": "r-1", "next": "r-2"}) + "\n")
open(sys.argv[2], "a").write(json.dumps({"rotationId": "r-2", "at": "x", "ts": 2}) + "\n")
PY
started designer --task-file "$TASK"
eq 'between two rounds the manager launches a designer, in the next round' "$rc $(py 'last("agent.dispatch")["rotationId"]')" '0 r-2'
# …and before the project's first round
n=$((n + 1))
STATE="$TMP/state-$n"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
started designer --task-file "$TASK"
eq 'before the first round the manager launches a designer, in no round' "$rc $(py 'last("agent.dispatch")["rotationId"]')" '0 None'
finish 1702
collected
has '…and wait collects it' "$rc $out" "^0 COLLECTED dispatch=$ID type=designer status=ok"
out=$(launch debug --task-file "$TASK" 2>&1); rc=$?
has 'before the first round other types still need a round' "$rc $out" '^3 .*no round is in progress'

before=$(py 'len(of("agent.dispatch"))')
out=$(run env CLAUDE_CODE_AGENT_ID=a1 "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'before the first round a subagent of the manager session launches no designer' "$rc $(flat "$out")" \
  "^3 .*only the lane's registered manager session launches a designer"
out=$(run env CLAUDE_CODE_SESSION_ID=s2 "$BIN/hardev" agent launch designer --task-file "$TASK" 2>&1); rc=$?
has 'before the first round another session launches no designer' "$rc $(flat "$out")" \
  "^3 .*only the lane's registered manager session launches a designer"
eq '…and neither records a dispatch' "$(py 'len(of("agent.dispatch"))')" "$before"

# the machine switched to subagent while a helper runs: wait still reaches marspot-peer, not worker-backend's reason text
fresh claude
started designer --task-file "$TASK"
hid=$(py 'last("agent.start")["agent"]["id"]')
worker_backend subagent
finish "${hid#marspot-}"
collected
has 'switched to subagent while a helper runs: wait collects it with marspot-peer from PATH' "$rc $out" "^0 COLLECTED dispatch=$ID "
worker_backend helper "$TMP/path/marspot-peer"

echo
echo "best_helper_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
