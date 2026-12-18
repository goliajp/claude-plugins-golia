#!/usr/bin/env bash
# A cancel that comes while a launch is under way, what cancel says, and the remark `wait` makes on a helper that looks
# finished. marspot-peer is the stand-in of fixtures/, first on PATH. Every case runs with a Claude and a Codex manager.
#
#   refused  a cancel, or a higher rev, while marspot is about to refuse the start: one end on record, the quota command
#            not asked, the other family not tried, exit 4
#   read     a plan's launch that read the log before another launch's review was cancelled is stopped by that cancel
#   says     cancel names itself in its errors, and says that a plan's launch run again after QUOTA-WAIT starts the review
#   remark   a running helper with a result file and no output for over 5 minutes gets one line; what `wait` does and
#            collects stays the same
#
# usage: cancel_race_self_test.sh [claude | codex]    only the cases of that manager
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"
. "$HERE/fixtures/plan_review_lib.sh"
. "$HERE/fixtures/work_lib.sh"
gated_marspot

QUOTA="$TMP/quota.sh"
cat > "$QUOTA" <<'SH'
#!/bin/sh
cat >/dev/null
echo asked >> "$STANDIN/asked"
echo "{\"decision\":\"${1:-switch_family}\",\"waitS\":60,\"why\":\"later\"}"
SH
chmod +x "$QUOTA"
asked() { if [ -f "$STANDIN/asked" ]; then wc -l < "$STANDIN/asked" | tr -d ' '; else echo 0; fi; }
no_account() { echo "[\"$manager\"]" > "$STANDIN/no_account"; }

# a launch held at marspot's door; then `race` runs, and the door opens: LRC and LOUT are the launch's
held_launch() {
  local job
  touch "$STANDIN/gate_start"
  rm -f "${TMP:?}/release" "${STANDIN:?}/starting"
  ( launch "$@" > "$TMP/held.out" 2>&1; echo $? > "$TMP/held.rc" ) &
  job=$!
  appears "$STANDIN/starting" || echo "fixture: the start never came"
  newest
  race
  rm -f "${STANDIN:?}/gate_start"
  touch "$TMP/release"
  wait "$job"
  LRC=$(cat "$TMP/held.rc") LOUT=$(cat "$TMP/held.out")
}

# a kernel whose launch waits for $TMP/go once it has read the log
pause_kernel '[("helper_launch.py", "    family = a.family or (\"codex\"", "read")]'
cat > "$PAUSE_KERNEL/pause_hook.py" <<'PY'
import os
import time


def _pause(name):
    if os.environ.get("PAUSE_AT") == name:
        open(os.environ["PAUSE_DIR"] + "/at." + name, "w").close()
        for _ in range(300):
            if os.path.exists(os.environ["PAUSE_DIR"] + "/go"):
                return
            time.sleep(0.1)
PY

for manager in ${1:-claude codex}; do
  c="$manager manager"

  # ── the start is refused after the dispatch has ended ─────────────────
  for kind in plan work step; do
    for refusal in no_account limit_count; do
      project "$manager" plain off
      printf 'ROTATION_QUOTA_CMD=%s\n' "$QUOTA" >> "$CONF"
      close_round r-1 r-2
      if [ $refusal = no_account ]; then no_account; else echo '{"error":"limit_count"}' > "$STANDIN/limit"; fi
      case $kind in
        plan) args=(reviewer-plan --plan "$PLAN" --task-file "$TASK") ;;
        work) args=(designer --work w1 --task-file "$TASK") ;;
        step) args=(designer --step s1 --try 1 --task-file "$TASK") ;;
      esac
      race() { cancel "$(py 'last("agent.dispatch")["dispatch"]["work"]')" > "$TMP/cancel.out" 2>&1; crc=$?; }
      held_launch ${args[@]+"${args[@]}"}
      eq "$c, $kind: a cancel while marspot answers $refusal: cancel, launch, helpers, dispatches, asked, ends" \
        "$crc $LRC $(launched) $(py 'len(of("agent.dispatch"))') $(asked) $(ends_of "$ID")" \
        "0 4 0 1 0 [('abandoned', 'cancelled')]"
      has "$c, $kind: …and the launch says so" "$LOUT" "^agent launch: $ID ended abandoned/cancelled while marspot answered its start"
    done
  done

  project "$manager" plain off
  close_round r-1 r-2
  no_account
  race() {
    rm -f "${STANDIN:?}/gate_start" "${STANDIN:?}/no_account"
    launch designer --work w1 --rev 2 --task-file "$TASK" > "$TMP/higher.out" 2>&1; crc=$?
    no_account
  }
  held_launch designer --work w1 --task-file "$TASK"
  eq "$c: a higher rev while marspot answers no_account: the lower launch stops, one end, one helper" \
    "$crc $LRC $(launched) $(ends_of "$ID")" "0 4 1 [('abandoned', 'stale')]"

  project "$manager" plain off
  close_round r-1 r-2
  no_account
  race() { :; }
  held_launch designer --work w1 --task-file "$TASK"
  eq "$c: without a cancel the other family is started as before" "$LRC $(launched) $(ends_of "$ID")" \
    "0 1 [('abandoned', 'no_account')]"

  # ── a cancel after the launch read the log ────────────────────────────
  project "$manager" plain off
  submitted
  first=$ID
  W=$(py 'last("agent.dispatch")["dispatch"]["work"]')
  rm -f "${TMP:?}/go" "${TMP:?}/at.read"
  ( BIN=$PAUSE_KERNEL PAUSE_AT=read PAUSE_DIR=$TMP run "$PAUSE_KERNEL/hardev" agent launch reviewer-plan --plan "$PLAN" \
      --task-file "$TASK" > "$TMP/held.out" 2>&1; echo $? > "$TMP/held.rc" ) &
  job=$!
  appears "$TMP/at.read" || SETUP="the launch never read the log"
  cancel "$W" >/dev/null 2>&1; crc=$?
  touch "$TMP/go"
  wait "$job"
  eq "$c: a cancel after a second launch of the plan read the log stops that launch too" \
    "$SETUP $crc $(cat "$TMP/held.rc") $(launched) $(ends_of "$first")" "ready 0 2 1 [('abandoned', 'cancelled')]"
  submitted
  eq "$c: …a launch that starts after the cancel goes" "$SETUP $(launched)" 'ready 2'

  # ── what cancel says ──────────────────────────────────────────────────
  project "$manager" plain off
  close_round r-1 r-2
  as() { run env -u CODEX_THREAD_ID -u CLAUDE_CODE_SESSION_ID "$@" "$BIN/hardev" agent cancel w1; }
  badly=$(cancel 'no such' 2>&1); codes=$?
  other=$(as CLAUDE_CODE_SESSION_ID=s2 2>&1); codes="$codes $?"
  nobody=$(as 2>&1); codes="$codes $?"
  printf '{"at":"x","ts":1,"id":"end-r-2","kind":"rotation.end","rotationId":"r-2","next":"r-3"}\n' >> "$EV"
  between=$(cancel w1 2>&1); codes="$codes $?"
  eq "$c: cancel's errors start with agent cancel, the exit codes stay" \
    "$codes $(printf '%s\n' "$badly" "$other" "$nobody" "$between" | grep -c '^agent cancel: ')" '2 3 2 3 4'

  project "$manager" plain off
  printf 'ROTATION_QUOTA_CMD=%s wait\n' "$QUOTA" >> "$CONF"
  no_account
  launch reviewer-plan --plan "$PLAN" --task-file "$TASK" >/dev/null 2>&1; rc=$?
  said=$(cancel "$(py 'last("agent.dispatch")["dispatch"]["work"]')" 2>&1); crc=$?
  has "$c: cancelling a plan told QUOTA-WAIT says that the same launch run again starts it" "$rc $crc $said" \
    '^7 0 CANCELLED work=[^ ]+ rev=1: .*same launch run again, as QUOTA-WAIT .*starts the review'

  # ── a helper that looks finished ──────────────────────────────────────
  # some polls find it running, with <quiet_s> and <yes | no> a result file; then it has stopped
  watched() {
    local n i
    project "$manager" plain off
    submitted
    n=$(py 'last("agent.start")["agent"]["helper"]["id"]')
    answers 'REVIEW pass n=0'
    [ "$2" = yes ] || rm -f "${STANDIN:?}/${n:?}/result.md"
    standin patch "$n" "{\"state\":\"running\",\"quiet_s\":$1}"
    for i in 1 2 3 4 5; do echo '{}'; done > "$STANDIN/steps.jsonl"
    echo "{\"$n\":{\"state\":\"stopped\"}}" >> "$STANDIN/steps.jsonl"
    collected
  }
  remarks() { printf '%s\n' "$out" | grep -c '^agent wait: .* has a result file and no output for .* still reports it running'; }
  watched 301 yes
  eq "$c: a quiet running helper with a result gets one line, then is collected as ever" \
    "$SETUP $rc $(remarks) $(py '[p["plan"]["verdict"] for p in of("plan.review")]') $(ends_of "$ID")" "ready 0 1 ['pass'] [('ok', None)]"
  watched 300 yes
  eq "$c: …none at 5 minutes" "$SETUP $rc $(remarks)" 'ready 0 0'
  watched 3000 no
  eq "$c: …none without a result file" "$SETUP $rc $(remarks)" 'ready 1 0'
done

echo
echo "cancel_race_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
