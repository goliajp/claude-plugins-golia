# shellcheck shell=bash
# ── ROTATION_DISPATCH_STEP, tryCount and causes ─────────────────────────
fresh claude
started designer --task-file "$TASK"
eq 'step rule not set: a designer launched without --step is launched as before' "$rc $(py 'last("agent.dispatch")["dispatch"]["step"]')" "0 None"
started reviewer-plan --step round --try 1 --task-file "$TASK"
eq 'step rule not set: a reviewer-plan on round#1 is launched, step round' "$rc $(py 'last("agent.dispatch")["dispatch"]["step"]')" "0 round"
fresh claude
echo 'ROTATION_DISPATCH_STEP=require' >> "$CONF"
started designer --task-file "$TASK"
has 'require: a designer launched without --step exits 2' "$rc $out" '^2 .*ROTATION_DISPATCH_STEP=require: give --step and --try'
eq '…and nothing is dispatched' "$(py 'len(of("agent.dispatch"))')" 0
started reviewer-plan --step round --try 1 --task-file "$TASK"
has 'require: a reviewer-plan launched on the step round exits 2' "$rc $out" '^2 .*for example final-review'
eq '…and nothing is dispatched' "$(py 'len(of("agent.dispatch"))')" 0
started designer --step round --try 1 --task-file "$TASK"
eq 'require: a designer on round#1 is launched' "$rc $(py 'last("agent.dispatch")["dispatch"]["step"]')" "0 round"
started reviewer-plan --task-file "$TASK"
eq 'require: a reviewer-plan without --step is launched as before' "$rc $(py 'last("agent.dispatch")["dispatch"]["step"]')" "0 None"
fresh claude
run bash "$BIN/step.sh" add s3 --class general tries >/dev/null || exit 1
run bash "$BIN/step.sh" start s3 >/dev/null || exit 1
run bash "$BIN/step.sh" fail s3 log:first >/dev/null || exit 1
run bash "$BIN/step.sh" retry s3 --as retry-same >/dev/null || exit 1
started reviewer-plan --step s3 --try 14804 --task-file "$TASK"
eq 'launch: a review of a step of 2 tries with --try 14804 records tryCount 2 and tryMismatch' \
  "$rc $(py 'last("agent.dispatch")["dispatch"].get("tryCount"), last("agent.dispatch")["dispatch"].get("tryMismatch")')" "0 (2, True)"
started reviewer-plan --step s3 --try 2 --task-file "$TASK" --rev 2
eq 'launch: --try 2 records tryCount 2 and no tryMismatch' \
  "$rc $(py 'last("agent.dispatch")["dispatch"].get("tryCount"), "tryMismatch" in last("agent.dispatch")["dispatch"]')" "0 (2, False)"
started reviewer-plan --step s3 --try 14804 --task-file "$TASK" --rev 3 --family codex
eq 'launch: a codex helper review carries tryCount on its agent.dispatch, not on its agent.start' \
  "$rc $(py 'last("agent.dispatch")["dispatch"].get("tryCount"), "tryCount" in last("agent.start")["agent"]["review"]')" "0 (2, False)"
started reviewer-plan --step s9 --try 1 --task-file "$TASK"
eq 'launch: a step not registered records neither' "$rc $(py '"tryCount" in last("agent.dispatch")["dispatch"]')" "0 False"
started designer --step s3 --try 14804 --task-file "$TASK"
eq 'launch: a designer records neither' "$rc $(py '"tryCount" in last("agent.dispatch")["dispatch"]')" "0 False"
for result in 'REVIEW changes n=2\ncauses: test, behavior\n' 'REVIEW changes n=2\n' 'REVIEW changes n=1\ncauses: style\n' \
  'REVIEW changes n=1\ncauses: rule\ncauses: data\n' 'REVIEW changes n=3\ncauses: \n'; do
  fresh claude
  started reviewer-plan --step s1 --try 1 --task-file "$TASK"
  finish 1701
  printf "$result" > "$STANDIN/1701/result.md"
  collected
  got="$rc $(py 'last("design.review")["design"]["verdict"], last("design.review")["design"]["points"], last("design.review")["design"].get("causes", "-")')"
  case "$result" in
    *behavior*) eq 'causes: test, behavior is copied, verdict and points as without it' "$got" "0 ('fail', 2, ['test', 'behavior'])" ;;
    *style*) eq 'causes: style is copied as it is' "$got" "0 ('fail', 1, ['style'])" ;;
    *rule*) eq 'two causes lines: the first is copied' "$got" "0 ('fail', 1, ['rule'])" ;;
    *causes*) eq 'a causes line without words: no causes field' "$got" "0 ('fail', 3, '-')" ;;
    *) eq 'no causes line: no causes field' "$got" "0 ('fail', 2, '-')" ;;
  esac
done
