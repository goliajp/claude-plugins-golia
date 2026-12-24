#!/usr/bin/env bash
#
# rotation kernel — the event kinds table (kinds.tsv) and the common event id, against a throwaway repository:
#
#   inject   after an executor.waiting on a remote marker, an executor.waiting on workers, a quota.hit and a
#            remote.end, each a WAKE / QUOTA on its own, one event of every kind 2.6.0 adds (and one with no row)
#            leaves `watchdog.sh --once` byte for byte as it was: none of them is the executor's activity
#   activity an executor kind with a row (executor.note, via `executor.*`) still counts as activity: it clears the WAKE
#   event    event.sh refuses a kind's missing required field, warns about a kind with no row and records it, refuses it
#            once rotation.conf sets ROTATION_EVENT_KINDS without naming it, refuses the reserved key id; every event
#            autorun_record_event writes carries id=<ts>-<8 hex>
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
. "$SCRIPT_DIR/fixtures/timestamps.sh"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
REPO="$TMP/repo"
EV="$TMP/events.jsonl"
ROT="$TMP/rotations.jsonl"
NOW=$(date +%s)
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "[$3] not in [$2]" ;; esac; }

g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
export GIT_COMMITTER_DATE="$((NOW - 86400)) +0000"
mkdir -p "$REPO/.claude/rotation"
g init -q -b develop
printf '.claude/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
C0=$(g rev-parse --short HEAD)
printf '{"rotationId":"r-test","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' "$((NOW - 3600))" "$C0" > "$ROT"
printf '#!/bin/sh\n[ -f "$1" ] || exit 1\ngrep -qE -- "$2" "$1"\n' > "$TMP/grep_seen.sh"
chmod +x "$TMP/grep_seen.sh"

agent() { printf '"agent":{"name":"%s","role":"%s","model":"m"%s}' "$1" "$2" "${3:+,$3}"; }
run() {
  ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
    ROTATION_REPO="$REPO" HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" ROTATION_BASE_BRANCH=develop \
    ROTATION_MANAGER_ACTIVE="$TMP/no-marker" ROTATION_CONF=/dev/null ROTATION_NOW="$NOW" \
    ROTATION_REMOTE_GREP_CMD="$TMP/grep_seen.sh" ROTATION_CLAUDE_CONFIG_DIRS="$TMP/cfg" "$@"
}
watch() { run "$BIN/watchdog.sh" --once --stale 100000 "$@" 2>&1; echo "rc=$?"; }

# one event of each kind 2.6.0 adds, with its required fields, and one kind with no row
NEW_KINDS='plan.revise|"plan":{"text":"t","basis":"b"}
bundle.open|"bundle":{"id":"b1","text":"t","lane":"main"}
bundle.accept|"bundle":{"id":"b1","sha256":"00"}
bundle.revise|"bundle":{"id":"b1","text":"t","basis":"b"}
bundle.close|"bundle":{"id":"b1","result":"met"}
rplan.accept|"rplan":{"bundle":"b1","n":1,"sha256":"00","stage":"final"}
rplan.start|"rplan":{"bundle":"b1","n":1,"version":"00"}
rplan.revise|"rplan":{"bundle":"b1","n":1,"text":"t","basis":"b"}
account.switch|"account":{"text":"to account 3"}
notice.relayed|"notice":{"agent":"a1","to":"ag-ex"}
step.try|"step":{"id":"s1","try":2,"attempt":2}
step.fail|"step":{"id":"s1","try":1,"evidence":"log"}
step.branch|"step":{"id":"s1","branch":"b"}
step.replan|"step":{"id":"s1","from":"a","to":"b"}
step.features|"step":{"id":"s1","files":1,"source":"vcs"}
step.misclassified|"step":{"id":"s1","direction":"under"}
step.reclass|"step":{"id":"s1","from":"general","to":"hard"}
arbiter.suggest|"arbiter":{"key":"k","action":"pass","step":"s1"}
review.result|"review":{"step":"s1","verdict":"pass","reviewer":"rv"}
debug.result|"debug":{"step":"s1","cause":"code"}
lane.return.withdrawn|"tag":"lane/b/r-1-aaaa","withdrawal":{"returned":"1-a","basis":"b"}
lane.return.moved|"tag":"lane/b/r-1-aaaa","move":{"returned":"1-a","to":"b2","basis":"b"}
lane.delivered|"tag":"lane/b/r-1-aaaa","delivery":{"held":"1-a","basis":"b"}
zz.unlisted|"x":{"y":1}'

# scenario <name>: write the events that make it a WAKE or QUOTA
scenario() {
  : > "$EV"
  rm -rf "${TMP:?}/state" "${TMP:?}/cfg"
  ev 3500 rotation.end '"trigger":"self"'
  ev 3000 agent.start "$(agent rotation-1 rotation '"id":"ag-ex"'),\"managerSession\":\"sess-A\""
  case "$1" in
    waiting-remote)
      echo "RESULT done" > "$TMP/job.log"
      ev 900 remote.start "\"remote\":{\"kind\":\"gate\",\"log\":\"$TMP/job.log\"}"
      ev 800 executor.waiting "\"remote\":{\"log\":\"$TMP/job.log\",\"marker\":\"^RESULT\"}" ;;
    waiting-workers)
      ev 1000 agent.start "$(agent w-a worker '"id":"ag-wa"')"
      ev 990 executor.waiting '"workers":["w-a"]'
      ev 800 agent.end "$(agent w-a worker '"id":"ag-wa","status":"ok"')" ;;
    quota)
      ev 800 quota.hit "\"quota\":{\"resets\":$((NOW - 600))}" ;;
    remote-end)
      ev 900 remote.start '"remote":{"kind":"gate","log":"/x/g.log","sha":"abc"}'
      ev 800 remote.end '"remote":{"kind":"gate","log":"/x/g.log","sha":"abc","status":"ok"}' ;;
  esac
}

for sc in waiting-remote waiting-workers quota remote-end; do
  scenario "$sc"
  base=$(watch)
  case "$sc" in quota) want="rc=12" ;; *) want="rc=10" ;; esac
  expect_has "inject $sc: without injection it is a hit" "$base" "$want"
  while IFS='|' read -r kind fields; do
    scenario "$sc"
    ev 100 "$kind" "$fields"
    expect_eq "inject $sc + $kind: watchdog output unchanged" "$(watch)" "$base"
  done <<< "$NEW_KINDS"
done

# activity: an executor kind with a row still counts
scenario waiting-workers
ev 100 executor.note '"note":{"text":"merged w-a"}'
out=$(watch)
expect_has "activity: executor.note after the waiting clears the WAKE" "$out" "rc=0"

# event.sh: required fields, a kind with no row, the reserved id, the id written
evsh() { run bash "$BIN/event.sh" "$@" 2>&1 | tr "\n" " "; echo "rc=${PIPESTATUS[0]}"; }
: > "$EV"
expect_has "event: bundle.open without bundle.text is refused" "$(evsh bundle.open bundle.id=b1)" "needs bundle.text= rc=2"
expect_has "event: rplan.start without rplan.version is refused" "$(evsh rplan.start rplan.bundle=b1 rplan.n=int:1)" "needs rplan.version= rc=2"
expect_has "event: account.switch needs account.text" "$(evsh account.switch)" "needs account.text= rc=2"
expect_has "event: notice.relayed needs notice.agent and notice.to" "$(evsh notice.relayed notice.agent=a1)" "needs notice.to= rc=2"
expect_has "event: review.result needs step, verdict, reviewer" "$(evsh review.result review.step=s1)" "needs review.verdict= review.reviewer= rc=2"
: > "$EV"
out=$(evsh zz.unlisted x.y=1)
expect_has "event: a kind with no row is warned about" "$out" "unknown kind 'zz.unlisted'"
expect_has "…and recorded" "$out rows=$(grep -c '"kind":"zz.unlisted"' "$EV")" "rc=0 rows=1"
out=$(evsh step.replann step.id=s1)
expect_has "event: the warning about a mistyped kind names the near one" "$out" "did you mean step.replan? Recorded"
expect_has "…exit 0" "$out" "rc=0"
kconf() { ROTATION_CONF="$TMP/kinds.conf" ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
  HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" bash "$BIN/event.sh" "$@" >/dev/null 2>&1; echo "$?"; }
printf 'ROTATION_CONF_KERNEL=1\nROTATION_EVENT_KINDS=zz.unlisted capacity.*\n' > "$TMP/kinds.conf"
expect_eq "event: a kind ROTATION_EVENT_KINDS names, or a family of it, is written; another is not" \
  "$(kconf zz.unlisted x.y=1) $(kconf capacity.sample x.y=1) $(kconf capacityx.sample x.y=1) $(kconf zz.other x.y=1)" "0 0 2 2"
before=$(wc -l < "$EV")
out=$(ROTATION_CONF="$TMP/kinds.conf" ROTATION_PROJECT_DIR="$REPO" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state" \
  HARDEV_EVENTS_LOG="$EV" HARDEV_ROTATIONS_LOG="$ROT" bash "$BIN/event.sh" step.replann step.id=s1 2>&1)
expect_has "event: the refusal names the near kind" "$out" "did you mean step.replan? Nothing was recorded"
expect_eq "…and nothing is" "$(wc -l < "$EV")" "$before"
printf 'ROTATION_CONF_KERNEL=1\nROTATION_EVENT_KINDS=\n' > "$TMP/kinds.conf"
expect_eq "event: the key set to nothing refuses every kind with no row, and only those" \
  "$(kconf zz.unlisted x.y=1) $(kconf executor.note note.text=t)" "2 0"
expect_has "event: the key in the environment alone changes nothing" "$(ROTATION_EVENT_KINDS=zz.a evsh zz.unlisted x.y=1)" "rc=0"
expect_has "event: the key id is reserved" "$(evsh step.note step.id=s1 id=x)" "reserved or empty"
run bash "$BIN/event.sh" bundle.open bundle.id=b1 bundle.text=goal >/dev/null 2>&1
id=$(tail -1 "$EV" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id"))')
ts=$(tail -1 "$EV" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("ts"))')
case "$id" in "$ts"-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ok "event: id is <ts>-<8 hex> ($id)" ;; *) bad "event: id is <ts>-<8 hex>" "got [$id] ts [$ts]" ;; esac
run bash "$BIN/event.sh" bundle.open bundle.id=b2 bundle.text=goal >/dev/null 2>&1
id2=$(tail -1 "$EV" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id"))')
[ "$id" != "$id2" ] && ok "event: two events, two ids" || bad "event: two events, two ids" "$id $id2"

# the rows of the kinds the lane corrections add, exactly
while IFS= read -r want; do
  if grep -Fxq -- "$want" "$BIN/../kinds.tsv"; then ok "row: ${want%%	*}"; else bad "row: ${want%%	*}" "[$want] not in kinds.tsv"; fi
done <<'ROWS'
lane.return.withdrawn	manager	no	tag withdrawal.returned withdrawal.basis	hardev lane withdraw
lane.return.moved	manager	no	tag move.returned move.to move.basis	hardev lane move-return
lane.held	executor	yes	tag held.rid held.head held.bundle	lane_close.sh: closed without delivery
lane.delivered	manager	no	tag delivery.held delivery.basis	hardev lane deliver
ROWS

echo "kinds_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
