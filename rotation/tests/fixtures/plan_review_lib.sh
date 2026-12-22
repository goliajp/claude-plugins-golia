# shellcheck shell=bash
# Projects, lanes and bundles without a round yet, a plan's review submitted and collected, and an executor registering,
# for the plan review self-tests. Sourced after best_helper_lib.sh.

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
  printf 'ROTATION_DISPATCH_MODE=enforce\nROTATION_PLAN_REVIEW=%s\n' "$MODE" > "$CONF"
  worker_backend helper "$TMP/path/marspot-peer"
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
  out=$(ROTATION_AGENT_ID="id-$1" kernel agent start "$1" rotation claude-opus-5-6 2>&1); rc=$?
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
