#!/usr/bin/env bash
# The plan review made before a round opens: `hardev agent launch reviewer-plan --plan FILE [--bundle B]` records it as
# plan.review outside any round, and ROTATION_PLAN_REVIEW=observe|enforce looks for it when an executor registers.
# marspot-peer is the stand-in of fixtures/, first on PATH. Every case runs with a Claude and with a Codex manager.
#
#   guard    enforce refuses the executor, observe registers it with a warning: no finished review, a plan changed since,
#            a bundle of the same name in another lane, reviews that were no plan review, a review with no end on record,
#            a review an earlier round has used
#   pass     a valid review opens its round, and the round's next executor too; the newest review being of another bundle
#            takes nothing away
#   record   the events of such a dispatch carry no round, on a cold start, between rounds and with a round open by the
#            time it is collected; an interrupted wait records one plan.review; nobody writes one by hand; one file has
#            one path however it was named; --task-file stays required; only rotation.conf sets ROTATION_PLAN_REVIEW
#
# usage: plan_review_self_test.sh [claude | codex]    only the cases of that manager
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"

KINDS='("agent.dispatch", "agent.start", "agent.verified", "plan.review", "agent.end")'
# the marspot-peer answers are fixed, so a wait whose agent.end cannot be written is the way to stop one halfway
mkdir -p "$TMP/noend"
cat > "$TMP/noend/bash" <<STUB
#!/bin/sh
case "\$*" in *autorun_record_with_review_receipt*\ agent.end\ *) exit 1 ;; esac
exec "$(command -v bash)" "\$@"
STUB
chmod +x "$TMP/noend/bash"

# hardev in the current lane. The main lane's state is at its default place, so that a second lane finds its own
kernel() {
  if [ -z "$LANE" ]; then run "$BIN/hardev" "$@"; else run env -u ROTATION_STATE_DIR "$BIN/hardev" --lane "$LANE" "$@"; fi
}
# a manager's decision; a Claude manager's call has the receipt its permit hook leaves
manage() {
  local args=("$@")
  [ -z "$LANE" ] || args=(--lane "$LANE" "$@")
  if [ "$MANAGER" = claude ]; then
    python3 -c 'import json, shlex, sys
print(json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Bash", "session_id": "s1", "cwd": sys.argv[1],
                  "tool_use_id": "tu-1", "tool_input": {"command": shlex.join(["hardev", *sys.argv[2:]])}}))' \
      "$REPO" ${args[@]+"${args[@]}"} | run bash "$BIN/manager_permit_hook.sh"
  fi
  kernel "$@" > "$TMP/manage.out" 2>&1 || { echo "fixture: hardev $* failed"; cat "$TMP/manage.out"; exit 1; }
}
enter() {
  LANE=$1
  STATE="$REPO/.claude/rotation-state${LANE:+/lanes/$LANE}"
  EV="$STATE/events.jsonl"
  mkdir -p "$STATE"
}
# a project without a round: <manager> <plain | bundles> <off | observe | enforce>
project() {
  MANAGER=$1 MODE=$3 ID=""
  rm -rf "${REPO:?}/.claude" "${STANDIN:?}"
  mkdir -p "$REPO/.claude/rotation" "$STANDIN"
  printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_BEST_VIA=helper\nROTATION_PLAN_REVIEW=%s\n' "$MODE" > "$CONF"
  [ "$2" = plain ] || printf 'ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=enforce\n' >> "$CONF"
  PLAN="$REPO/.claude/plan.md"
  echo 'Make x appear.' > "$PLAN"
  enter ""
  manage manager start
}
# the files of a bundle in the current lane; its round plan is PLAN
bundle() {
  local dir="$REPO/.claude/bundles/${LANE:-main}/$1"
  mkdir -p "$dir"
  printf 'goal: %s\nkind: goal\npredicate: echo done\nexpect: done\nbaseline: pending\nrounds: 2\n' "$1" > "$dir/bundle.md"
  PLAN="$dir/r1.plan.md"
  printf '%s\n' '# Round 1' '- goal: Fixture' '- expect: done' '- budget: 1 round' '## step tool' '- intent: Check' \
    '- claim: test/' '- accept: `echo done`' '- expect: done' '- baseline: pending' > "$PLAN"
}
bind() { manage bundle open "$1"; manage round bind "$1"; }
# the round in progress ends and the next one is named, the way trigger.sh leaves it: <closing> <next>
close_round() {
  printf '{"at":"x","ts":1,"id":"end-%s","kind":"rotation.end","rotationId":"%s","next":"%s"}\n' "$1" "$1" "$2" >> "$EV"
  printf '%s\n' "$2" > "$REPO/.claude/autorun-intent"
  printf '{"rotationId":"%s"}\n' "$2" >> "$STATE/rotations.jsonl"
}
sha() { python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"; }
work() { py '(lambda d: "%s %s" % (d.get("work"), d.get("rev")))(last("agent.dispatch").get("dispatch") or {})'; }
current() { py 'last("rotation.start").get("rotationId")'; }

# the helper of the last launch answers with a line; a Codex one leaves its rollout
answers() {
  local n
  n=$(py '"".join(e["agent"]["helper"]["id"] for e in of("agent.start") if ID and (e.get("dispatch") or {}).get("id") == ID)')
  [ -n "$n" ] || return 0
  if [ "$MANAGER" = codex ]; then finish "$n" gpt-6.3-astra medium; else finish "$n"; fi
  printf '%s\n' "$1" > "$STANDIN/$n/result.md"
}
# SETUP is `ready`, or what went wrong before the case could ask its question
submitted() {
  started reviewer-plan --plan "$PLAN" --task-file "$TASK" "$@"
  SETUP=ready
  [ "$rc" = 0 ] && [ -n "$ID" ] || SETUP="launch exit $rc: $(printf '%s\n' "$out" | tail -1)"
}
reviewed() {
  submitted "$@"
  [ "$SETUP" = ready ] || return 0
  answers 'REVIEW pass n=0'
  collected
  [ "$rc $(py '[p["plan"].get("verdict") for p in of("plan.review") if p["plan"].get("dispatch") == ID]')" = "0 ['pass']" ] \
    || SETUP="wait exit $rc: $(flat "$out")"
}

# an executor registers. GOT: opened | refused, warned | silent, and the review the round is opened on
opens() {
  local said=silent
  out=$(ROTATION_AGENT_ID="id-$1" kernel agent start "$1" rotation claude-opus-5-5 2>&1); rc=$?
  ! grep -qiE 'plan[ ._-]?review' <<<"$out" || said=warned
  GOT=$(py "(lambda a, r: ('opened' if a == 1 and len(r) == 1 and $rc == 0 else 'refused' if not a and not r and $rc else
    f'exit $rc, {a} agent.start, {len(r)} rotation.start') + ' $said ' + str(r[0].get('planReview') if r else None))(
    len([e for e in of('agent.start') if e['agent']['name'] == '$1']),
    [e for e in of('rotation.start') if e.get('rotationAgent') == '$1'])" | tr '\n' ' ' | sed 's/ $//')
}
blocked() {
  opens "${2:-ex}"
  if [ "$MODE" = enforce ]; then eq "$1: refused" "$SETUP, $GOT" 'ready, refused warned None'
  else eq "$1: observe warns" "$SETUP, $GOT" 'ready, opened warned None'; fi
}
passes() { opens "${2:-ex}"; eq "$1" "$SETUP, $GOT" "ready, opened silent $ID"; }
# the rounds on the five events of the dispatch, and what must not be there
outside() {
  eq "$1" "$SETUP, $(py "([(k, [e['rotationId'] for e in of(k) if ID and ID in json.dumps(e)]) for k in $KINDS],
    len([e for e in of('process.start') if ID and ID in json.dumps(e)]), len(of('review.rejected')), len(of('design.review')))")" \
    "ready, ([('agent.dispatch', [None]), ('agent.start', [None]), ('agent.verified', [None]), ('plan.review', [None]), ('agent.end', [None])], 0, 0, 0)"
}

for manager in ${1:-claude codex}; do
  # ── what opens no round ───────────────────────────────────────────────
  for mode in enforce observe; do
    c="$manager manager, $mode"
    project "$manager" plain "$mode"
    submitted
    blocked "$c: a review still running, no round yet"
    if [ "$mode" = enforce ]; then
      answers 'REVIEW pass n=0'
      collected
      passes "$c: …collected, it opens the first round" ex2
    fi

    project "$manager" plain "$mode"
    reviewed
    first=$(work)
    echo 'Make y appear too.' >> "$PLAN"
    blocked "$c: the plan changed after its review"
    if [ "$mode" = enforce ]; then
      reviewed
      passes "$c: …the review of the new version opens it" ex2
      now=$(work)
      [ "$first" = "$now" ] || now="$now differs"
      has "$c: …as another piece of work" "$now" "^[^ ]+\.plan\.plan(\.md)?\.$(sha "$PLAN" | cut -c1-8) 1 differs$"
    fi

    project "$manager" bundles "$mode"
    bundle b1
    reviewed --bundle b1
    enter two
    bundle b1
    manage manager start
    bind b1
    blocked "$c: the review is of another lane's b1"

    project "$manager" plain "$mode"
    close_round r-1 r-2
    started reviewer-plan --task-file "$TASK" --bundle b1
    answers 'REVIEW pass n=0'
    collected
    SETUP="$rc"
    started reviewer-plan --step s1 --try 1 --task-file "$TASK"
    answers 'REVIEW pass n=0'
    collected
    SETUP="$SETUP $rc $(py 'len(of("design.review")), len(of("plan.review"))')"
    [ "$SETUP" != '0 0 (1, 0)' ] || SETUP=ready
    blocked "$c: a consultation and a step's review passed, the plan has none"

    project "$manager" plain "$mode"
    submitted
    answers 'REVIEW pass n=0'
    [ "$SETUP" != ready ] || {
      out=$(PATH="$TMP/noend:$PATH" wait_for "$ID" 2>&1); rc=$?
      SETUP="$rc $(py 'len(of("plan.review")), len(of("agent.end"))')"
      [ "$SETUP" != '6 (1, 0)' ] || SETUP=ready
    }
    blocked "$c: the review has no end on record"
    if [ "$mode" = enforce ]; then
      collected
      eq "$c: …the same wait again ends it, with one plan.review" \
        "$SETUP, $rc $(py 'len(of("plan.review")), len(checks), [e["agent"]["status"] for e in of("agent.end")]')" "ready, 0 (1, 1, ['ok'])"
      passes "$c: …and it opens the round" ex2
    fi

    project "$manager" plain "$mode"
    reviewed
    opens ex
    [ "$SETUP, $GOT" != "ready, opened silent $ID" ] || SETUP=used
    close_round "$(current)" r-2
    [ "$SETUP" != used ] && SETUP="not used before ($SETUP, $GOT)" || SETUP=ready
    blocked "$c: an earlier round has used the review" ex2
  done

  # ── what opens one ────────────────────────────────────────────────────
  c="$manager manager"
  project "$manager" bundles enforce
  bundle b1
  reviewed --bundle b1
  session=s1
  [ "$manager" = claude ] || session="codex:$THREAD"
  eq "$c: what plan.review says" \
    "$SETUP, $(py '[(last("plan.review").get("plan") or {}).get(k) for k in ("lane", "bundle", "path", "sha256", "verdict", "reviewer", "dispatch")] + [last("plan.review").get("managerSession")]')" \
    "ready, ['main', 'b1', '${PLAN#"$REPO"/}', '$(sha "$PLAN")', 'pass', 'marspot-1701', '$ID', '$session']"
  bind b1
  passes "$c: the review of the bound bundle opens its round"
  kernel agent end ex >/dev/null 2>&1
  passes "$c: the round's second executor registers on the same review" ex2
  eq "$c: …in the same round" "$SETUP, $(py 'len({e["rotationId"] for e in of("rotation.start")}), len(of("rotation.start"))')" 'ready, (1, 2)'

  project "$manager" bundles enforce
  bundle a
  reviewed --bundle a
  mine=$ID
  kept=$SETUP
  bundle b
  reviewed --bundle b
  [ "$kept" = ready ] || SETUP=$kept
  bind a
  ID=$mine
  passes "$c: the newest review is bundle b's, the round is bound to a"

  # ── how it is recorded ────────────────────────────────────────────────
  project "$manager" plain off
  reviewed
  outside "$c: on a cold start none of its events names a round"
  project "$manager" plain off
  close_round r-1 r-2
  reviewed
  outside "$c: nor between two rounds"
  project "$manager" plain off
  submitted
  opens ex
  answers 'REVIEW pass n=0'
  collected
  outside "$c: nor when a round has opened before it is collected, and no late end"

  project "$manager" plain off
  before=$(wc -l < "$EV")
  out=$(event plan.review plan.path="$PLAN" plan.verdict=pass 2>&1); rc=$?
  eq "$c: a handwritten plan.review is refused" "$rc $(($(wc -l < "$EV") - before))" '2 0'

  project "$manager" plain off
  ln -s .claude/plan.md "$REPO/link.md"
  for PLAN in "$REPO/.claude/plan.md" .claude/plan.md .claude/../.claude/plan.md link.md "$TMP/outside.md"; do
    [ "$PLAN" != "$TMP/outside.md" ] || echo 'Make x appear.' > "$PLAN"
    reviewed
  done
  rm "$REPO/link.md"
  eq "$c: the path is relative to the project, however the file was named, and absolute outside it" \
    "$SETUP, $(py '[e["plan"].get("path") for e in of("plan.review")]')" \
    "ready, ['.claude/plan.md', '.claude/plan.md', '.claude/plan.md', '.claude/plan.md', '$TMP/outside.md']"

  project "$manager" plain off
  submitted
  before=$(wc -l < "$EV")
  out=$(launch reviewer-plan --plan "$PLAN" 2>&1); rc=$?
  has "$c: --plan without --task-file is a usage error" \
    "$SETUP, $rc $(($(wc -l < "$EV") - before)) $(flat "$out")" '^ready, 2 0 .*required: --task-file'

  project "$manager" plain enforce
  opens ex
  SETUP=$GOT
  sed -i.bak '/PLAN_REVIEW/d' "$CONF"
  export ROTATION_PLAN_REVIEW=enforce
  opens ex2
  unset ROTATION_PLAN_REVIEW
  eq "$c: enforce in rotation.conf refuses, in the environment it does nothing" "$SETUP, $GOT" \
    'refused warned None, opened silent None'
done

echo
echo "plan_review_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
