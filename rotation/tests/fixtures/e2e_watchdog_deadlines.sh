# shellcheck shell=bash

event_ts() {
  python3 - "$EV" "$1" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as log:
    events = [json.loads(line) for line in log]
latest = next(event for event in reversed(events) if event["kind"] == sys.argv[2])
print(latest["ts"])
PYTHON
}

check_stale_deadline() {
  local tag=$1 started_at out rc
  # executor silent: registered, then nothing — STALE once --stale seconds passed (1800 by default; 2 here)
  started_at=$(event_ts rotation.start) || exit 1
  out=$(ROTATION_NOW="$started_at" w --stale 2); rc=$?
  expect_eq "$tag watchdog right after the registration: OK" "$rc" 0
  expect_has "$tag OK line" "$out" '^OK '
  out=$(ROTATION_NOW="$((started_at + 2))" w --stale 2); rc=$?
  expect_eq "$tag no event since the registration for --stale seconds: STALE (11)" "$rc" 11
  expect_has "$tag STALE line: the last sign of life is the registration" "$out" '^STALE no event and no commit for [0-9]+ s \(last: event rotation.start at .*\) · agent=ag-x$'
}

check_remote_deadline() {
  local tag=$1 seg_log=$2 ended_at resumed_at out rc
  # WAKE without a wait on record: a remote.end followed by silence for --wake seconds
  kenv "$KERNEL/adapter_run.sh" preflight -q >/dev/null 2>&1
  out=$(kenv "$KERNEL/adapter_run.sh" close-segment "$HEAD" plan "$VERDICTS/none.json" 2>&1); rc=$?
  expect_eq "$tag a segment with its end on record (exit 0)" "$rc" 0
  ended_at=$(event_ts remote.end) || exit 1
  ROTATION_NOW="$((ended_at + 1))" w --wake 2 >/dev/null; rc=$?
  expect_eq "$tag no WAKE right after the remote.end" "$rc" 0
  out=$(ROTATION_NOW="$((ended_at + 2))" w --wake 2); rc=$?
  expect_eq "$tag remote.end and nothing from the executor for --wake seconds: WAKE (10)" "$rc" 10
  expect_has "$tag WAKE line counts from the remote.end" "$out" "^WAKE remote.end kind=close.plan sha=$HEAD log=$seg_log is on record and no executor event followed for [0-9]+ s since remote.end .* · agent=ag-x$"
  expect_has "$tag page: the silence after the remote.end" "$(page sess-mgr)" "^last remote.end: .* kind=close.plan sha=$HEAD · executor moved since=no$"

  # QUOTA: the reset passed and nothing followed; the manager continuing the executor answers it
  kenv "$KERNEL/event.sh" quota.hit "quota.resets=int:$(( $(date +%s) - 1 ))" quota.agent=ag-x >/dev/null
  out=$(w); rc=$?
  expect_eq "$tag quota.hit whose reset passed, nothing after: QUOTA (12)" "$rc" 12
  expect_has "$tag QUOTA line" "$out" '^QUOTA resets=.* passed, no event since .* · agent=ag-x$'
  senv sess-mgr "$KERNEL/manager_log.sh" resume ag-x quota rot-x >/dev/null
  resumed_at=$(event_ts manager.resume) || exit 1
  ROTATION_NOW="$((resumed_at + 1))" w --wake 2 >/dev/null; rc=$?
  expect_eq "$tag manager.resume recorded: no QUOTA, and the WAKE clock restarted" "$rc" 0
  expect_has "$tag page: the quota is answered" "$(page sess-mgr)" '^quota.hit: .* agent=ag-x resets=.* · due=yes · events since=yes$'
}
