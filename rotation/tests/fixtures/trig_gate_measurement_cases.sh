# ── 90-93: a measurement round its bound round plan completed (no commit) ──
CONF="$TMP/rotation.conf"
REAL_SHA=$(g rev-parse --short HEAD); mk_stamps
MB="$REPO/.claude/bundles/main/m1"; mkdir -p "$MB"
printf '# r1 of m1\n\n## step s1\n- accept: `cat x`\n- expect: 1\n' > "$MB/r1.plan.md"
MSHA=$(shasum -a 256 "$MB/r1.plan.md" | cut -d' ' -f1)
cp "$MB/r1.plan.md" "$MB/r1.plan.${MSHA:0:8}.md"; chmod 444 "$MB/r1.plan.${MSHA:0:8}.md"
mk_measured() {  # mk_measured [step.done evidence]
  local now; now=$(date +%s)
  {
    printf '{"id":"%s-aaaa0001","ts":%d,"kind":"rplan.accept","rotationId":"r-prev","rplan":{"bundle":"m1","n":1,"stage":"final","sha256":"%s","file":".claude/bundles/main/m1/r1.plan.%s.md"}}\n' "$((now-1100))" "$((now-1100))" "$MSHA" "${MSHA:0:8}"
    printf '{"id":"%s-aaaa0002","ts":%d,"kind":"rplan.start","rotationId":"r-x","rplan":{"bundle":"m1","n":1,"version":"%s","sha256":"%s"}}\n' "$((now-1000))" "$((now-1000))" "${MSHA:0:8}" "$MSHA"
    printf '{"id":"%s-aaaa0003","ts":%d,"kind":"step.add","rotationId":"r-x","step":{"id":"s1","text":"measure"}}\n' "$((now-900))" "$((now-900))"
    if [ "$#" -gt 0 ]; then
      printf '{"id":"%s-aaaa0004","ts":%d,"kind":"step.done","rotationId":"r-x","step":{"id":"s1","evidence":"%s"}}\n' "$((now-800))" "$((now-800))" "$1"
    fi
  } > "$TMP/events.jsonl"
  MDONE="$((now-800))-aaaa0004"
}
record_measurement() {
  local evidence=$1 sha=$2
  mk_measured
  if ! run_gate bash "$BIN/step.sh" done s1 "$evidence" >/dev/null; then
    bad "step.sh records $evidence" 'step.sh done failed'
    return
  fi
  if MDONE=$(python3 - "$TMP/events.jsonl" "$evidence" "$sha" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
done = [row for row in rows if row['kind'] == 'step.done']
assert len(done) == 1, done
step = done[0]['step']
assert step['evidence'] == sys.argv[2] and (step.get('sha') or '') == sys.argv[3], step
print(done[0]['id'])
PY
  ); then
    ok "step.sh preserves the evidence and sha fields for $evidence"
  else
    bad "step.sh records correct fields for $evidence" 'unexpected persisted evidence'
  fi
  mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
}
record_event_measurement() {
  mk_measured
  run_gate bash "$BIN/event.sh" step.done step.id=s1 "step.evidence=$1" "step.sha=$fixture_sha" >/dev/null || exit 1
  MDONE=$(python3 - "$TMP/events.jsonl" "$1" "$fixture_sha" <<'PY'
import json, sys
event = next(event for line in open(sys.argv[1]) for event in [json.loads(line)] if event['kind'] == 'step.done')
arg = sys.argv[2]
expected = int(arg[4:]) if arg.startswith('int:') else arg
assert type(event['step']['evidence']) is type(expected) and event['step']['evidence'] == expected, event
assert event['step']['sha'] == sys.argv[3], event
print(event['id'])
PY
  ) || exit 1
  mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
}
numeric_commit() {
  local tree full short nonce=28
  tree=$(g mktree </dev/null) || return
  while [ "$nonce" -lt 284 ]; do
    full=$(GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_AUTHOR_DATE='1700000000 +0000' \
      GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.com GIT_COMMITTER_DATE='1700000000 +0000' \
      g commit-tree "$tree" -m "measurement sha fixture $nonce") || return
    short=$(g rev-parse --short=7 "$full") || return
    if [[ "$short" =~ ^[0-9]+$ ]] && [ "$(g rev-parse --verify "$short^{commit}")" = "$full" ]; then
      printf '%s %s\n' "$short" "$full"
      return 0
    fi
    nonce=$((nonce + 1))
  done
  return 1
}
reading_case() {
  mk_measured "$2"
  mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
  run_case "$1 ($2)" 0 'TRIG-1 PASS commits=0; measurement round'
}
mk_log "$TMP/rot.jsonl" 1200 0
mk_measured "reading 1 (log /tmp/m.log)"
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case "90 measurement round complete, 0 commits, 20 min: TRIG-1 passes" 0 'TRIG-1 PASS commits=0; measurement round: r1 of m1'
run_case "90b …TRIG-2 does not apply its floor" 0 'TRIG-2 PASS .*the floor is not applied'
run_case "90c …closed: names the step.done event" 0 "TRIG-3 PASS axis=A closed=$MDONE"
chmod u+w "$MB/r1.plan.${MSHA:0:8}.md"; echo "- tampered" >> "$MB/r1.plan.${MSHA:0:8}.md"
run_case "91 the frozen copy no longer has the accepted sha256: TRIG-1 enforces" 1 'TRIG-1 FAIL commits=0'
cp "$MB/r1.plan.md" "$MB/r1.plan.${MSHA:0:8}.md"
mk_measured '1234567'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92 a bare all-digit value has no reading marker: not complete' 1 'TRIG-1 FAIL commits=0'
fixture_sha=$(g rev-parse HEAD)
g update-ref refs/tags/1234567 "$fixture_sha" || exit 1
g update-ref refs/tags/reading "$fixture_sha" || exit 1
g update-ref refs/tags/reading=1234567 "$fixture_sha" || exit 1
record_measurement '1234567' "$fixture_sha"
run_case '92a a real commit reference with 1234567 as its spelling: not complete' 1 'TRIG-1 FAIL commits=0'
record_measurement 'reading 1234567' ''
run_case '92b the reading marker makes 1234567 a measurement despite a same-named ref' 0 'TRIG-1 PASS commits=0; measurement round'
record_measurement 'reading=1234567' ''
run_case '92c the assignment-style marker takes precedence over a same-named ref' 0 'TRIG-1 PASS commits=0; measurement round'
record_measurement '1234567 reading: 1234567 (log /tmp/m123.log)' "$fixture_sha"
run_case '92d a real commit and an explicit reading can coexist in the same evidence' 0 'TRIG-1 PASS commits=0; measurement round'
record_measurement '1234567 1234567 B' "$fixture_sha"
run_case '92d2 evidence typed as a commit can carry a separate unit-marked value' 0 'TRIG-1 PASS commits=0; measurement round'
record_measurement '1234567 B' "$fixture_sha"
run_case '92d3 a unit after the typed commit token does not make it a reading' 1 'TRIG-1 FAIL commits=0'
mk_measured '1234567 B'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92e a number and a separate byte unit remain a legacy reading' 0 'TRIG-1 PASS commits=0; measurement round'
mk_measured '1234567b'
run_case '92f an attached letter does not supply a unit or a reading' 1 'TRIG-1 FAIL commits=0'
mk_measured 'log /tmp/1234567/reading=72.log; status=128'
run_case '92g path names and status numbers do not supply a reading' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading: -1.25e-3 ms (log /tmp/m123.log)'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92h a marked signed decimal with an exponent is a reading' 0 'TRIG-1 PASS commits=0; measurement round'
mk_measured '1234567%'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92i the percent suffix is a complete numeric unit' 0 'TRIG-1 PASS commits=0; measurement round'
mk_measured '1234567 %'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92i2 a legacy percentage needs the percent suffix against the number' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading: 1234567 %'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92i3 an explicit reading can carry a space before its unit' 0 'TRIG-1 PASS commits=0; measurement round'
mk_measured 'log /tmp/4%2F/report or 1234567%2F'
run_case '92j a percent-encoded path component does not supply a reading' 1 'TRIG-1 FAIL commits=0'
reading_case '92k a commit description can also carry a unit-marked measurement' 'commit abc1234: p99 22 ms'
record_event_measurement 'reading: 1234567'
run_case '92l a public event can mark a reading beside an independent sha field' 0 'TRIG-1 PASS commits=0; measurement round'
record_event_measurement 'reading=1234567'
run_case '92m assignment syntax also works beside an independent sha field' 0 'TRIG-1 PASS commits=0; measurement round'
record_event_measurement 'reading 1234567'
run_case '92n an older commit ref named reading does not type its next token' 1 'TRIG-1 FAIL commits=0'
record_event_measurement 'int:1234567'
out=$(run_gate bash "$GATE" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF 'TRIG-1 FAIL commits=0' <<<"$out" && ! grep -qF 'Traceback' <<<"$out"; then
  ok '92o non-text evidence leaves TRIG-1 in force without a parser error'
else
  bad '92o non-text evidence' "rc=$rc $out"
fi
if pair=$(numeric_commit); then
  read -r short full <<<"$pair"
  printf 'actual numeric commit: short=%s full=%s\n' "$short" "$full"
  record_measurement "$short" "$full"
  run_case '92p a real numeric Git abbreviation is commit evidence only' 1 'TRIG-1 FAIL commits=0'
  record_measurement "reading: $full" ''
  run_case '92p2 a reading marker cannot turn a full SHA into a measurement' 1 'TRIG-1 FAIL commits=0'
else
  bad '92p a real numeric Git abbreviation' 'no verified all-digit abbreviation in the bounded fixture'
fi
reading_case '92q an explicit reading supports attached time units' 'reading: 12ms'
reading_case '92r an explicit reading supports an attached ratio unit' 'reading=1.5x'
reading_case '92s an explicit percentage can end a sentence' 'reading: 93%.'
g update-ref refs/tags/Reading "$fixture_sha" || exit 1
record_measurement 'Reading 5' ''
run_case '92t a case-insensitive marker wins over a same-named commit ref' 0 'TRIG-1 PASS commits=0; measurement round'
record_event_measurement 'Reading: 5'
run_case '92u a case-insensitive explicit reading works beside an independent sha' 0 'TRIG-1 PASS commits=0; measurement round'
reading_case '92v legacy units can follow a measurement label' 'p99 12ms'
reading_case '92w a legacy ratio may stand alone' '1.5x'
reading_case '92x a unit-marked value can end a sentence' 'build took 12 s.'
reading_case '92y a metric assignment can carry a unit-marked value' 'p99=12 ms'
reading_case '92z a legacy reading can carry a rate unit' 'rss 2 MB/s'
reading_case '92aa a legacy byte unit accepts lowercase k' '12 kB'
reading_case '92ab a legacy percentage can end a sentence' '93%.'
reading_case '92ac a landed commit description follows the same reading rule' 'landed abc1234: p99 22 ms'
mk_measured 'log /tmp/12ms/op and /tmp/p99=12ms/report and archive/93%.'
run_case '92ad unit-shaped substrings in paths do not count' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading: 12widgets'
run_case '92ae an unknown suffix is not a reading unit' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading: 1.2.3'
mk_handoff "$GOOD_AXIS" "closed: $MDONE measured the reading" "$GOOD_GATE"
run_case '92af a malformed decimal cannot supply a marked reading by prefix' 1 'TRIG-1 FAIL commits=0'
reading_case '92ag a colon-delimited metric can carry an attached unit' 'p99:12ms'
reading_case '92ah a slash can delimit a legacy unit' 'p99 12ms/op'
mk_measured 'reading: 2336685f'
run_case '92ai a marked abbreviated SHA is not a reading' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading 1234567abc'
run_case '92aj a spaced marker cannot accept an attached arbitrary suffix' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading: 1234567_run.log'
run_case '92ak a marked filename is not a reading' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading:1234567/foo'
run_case '92al a slash after a bare marked number is not a boundary' 1 'TRIG-1 FAIL commits=0'
mk_measured 'reading 1e5e5'
run_case '92am a repeated exponent cannot supply a reading by prefix' 1 'TRIG-1 FAIL commits=0'
reading_case '92an a slash can delimit a marked rate unit' 'reading: 12ms/op'
g update-ref -d refs/tags/Reading || exit 1
g update-ref -d refs/tags/1234567 || exit 1
g update-ref -d refs/tags/reading || exit 1
g update-ref -d refs/tags/reading=1234567 || exit 1
mk_measured "ok"
run_case "94 a done step whose evidence has no number (ok): not complete" 1 'TRIG-1 FAIL commits=0'
mk_measured "commit 105c312"
run_case "94b a number only inside a sha: not complete" 1 'TRIG-1 FAIL commits=0'
mk_measured "reading 1 (log /tmp/m.log)"
sed -i.bak 's/"kind":"step.done","rotationId":"r-x","step":{"id":"s1","evidence":"reading 1 (log \/tmp\/m.log)"}/"kind":"step.drop","rotationId":"r-x","step":{"id":"s1","reason":"not needed"}/' "$TMP/events.jsonl"
run_case "95 every step dropped: not complete (N1)" 1 'TRIG-1 FAIL commits=0'
mk_measured "reading 1 (log /tmp/m.log)"
printf '# r1 of m1\n\n## step s1\n- accept: `cat x`\n- expect: 1\n\n## step s2\n- accept: `cat y`\n- expect: 2\n' > "$MB/r1.plan.v2.md"
MSHA2=$(shasum -a 256 "$MB/r1.plan.v2.md" | cut -d' ' -f1)
printf '{"id":"%s-aaaa0005","ts":%d,"kind":"rplan.accept","rotationId":"r-x","rplan":{"bundle":"m1","n":1,"stage":"final","sha256":"%s","file":".claude/bundles/main/m1/r1.plan.v2.md"}}\n' "$(date +%s)" "$(( $(date +%s) - 700 ))" "$MSHA2" >> "$TMP/events.jsonl"
run_case "96 the plan accepted again after the start, no new start: not complete (S-2)" 1 'TRIG-1 FAIL commits=0'
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
measured_why() { run_gate env ROTATION_WINDOW_LOGS="$TMP/events.jsonl" ROTATION_CLAUDE_DIR="$REPO/.claude" "$@" python3 "$BIN/measured_lib.py" r-x main; }
same "96b …outside enforce the hint is to bind the new version" "$(measured_why)" "NO r1 of m1 was accepted again since the start: run rplan start"
same "96c …under enforce before the round opened, the same" "$(measured_why ROTATION_PLAN_REVIEW=enforce)" "NO r1 of m1 was accepted again since the start: run rplan start"
printf '{"id":"%s-aaaa0006","ts":%d,"kind":"rotation.start","rotationId":"r-x"}\n' "$(date +%s)" "$(( $(date +%s) - 1050 ))" >> "$TMP/events.jsonl"
same "96d …under enforce in a round its executor opened, rplan start is refused, so the hint keeps the version" \
  "$(measured_why ROTATION_PLAN_REVIEW=enforce)" \
  "NO r1 of m1 was accepted again since the start; with ROTATION_PLAN_REVIEW=enforce a round its executor opened keeps the plan version it was bound to: copy r1.plan.${MSHA:0:8}.md back over r1.plan.md, run hardev rplan accept m1 1, finish this round on version ${MSHA:0:8} and bind the new version to the next round"
same "96e …observe keeps the old hint" "$(measured_why ROTATION_PLAN_REVIEW=observe)" "NO r1 of m1 was accepted again since the start: run rplan start"
printf '{"id":"%s-aaaa0007","ts":%d,"kind":"rplan.accept","rotationId":"r-x","rplan":{"bundle":"m1","n":1,"stage":"final","sha256":"%s","file":".claude/bundles/main/m1/r1.plan.%s.md"}}\n' "$(date +%s)" "$(( $(date +%s) - 600 ))" "$MSHA" "${MSHA:0:8}" >> "$TMP/events.jsonl"
same "96f …the bound version accepted again, as the hint says: complete on it" "$(measured_why ROTATION_PLAN_REVIEW=enforce)" "COMPLETE m1 1 ${MSHA:0:8} 1 $MDONE"
: > "$TMP/events.jsonl"
run_case "93 no bound round plan, 0 commits: TRIG-1 fails as before" 1 'TRIG-1 FAIL commits=0'
run_case "93b …and TRIG-3 cannot verify closed:" 1 'TRIG-3 FAIL .*rev-list .* returned nothing'
rm -rf "${REPO:?}/.claude/bundles"
