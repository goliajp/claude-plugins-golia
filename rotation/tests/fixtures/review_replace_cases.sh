# a step that does again one returned to design, in a round bound to no bundle
STATE="$TMP/state-replace"
EV="$STATE/events.jsonl"
mkdir -p "$STATE"
printf 'r-replace\n' > "$STATE/rotation.current"
run bash "$BIN/manager_log.sh" start >/dev/null || exit 1
step_cmd add again --class general return a value >/dev/null || exit 1
for i in 1 2; do rework_verdict again "again-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'a step returned to design is not done again under another id' 'add this one with --from again' step_cmd add other --class general 'return a  value'
denied 'an id that extends it is the same step' 'add this one with --from again' step_cmd add againb --class general in other words
denied 'it ends before another takes its place' 'drop it (step drop)' step_cmd add again2 --class general --from again return a value
step_cmd add unrelated --class general something else >/dev/null
eq 'an unrelated step is added as before' "$?" 0
step_cmd add again-docs --class mech write the docs >/dev/null
eq 'nor is one whose id only begins with that of a step still under way' "$?" 0
denied 'a -redo of it is the same step' 'add this one with --from again' step_cmd add again-redo --class general in other words
step_cmd drop again 'replaced by again2' >/dev/null || exit 1
denied 'dropping it does not clear it' 'add this one with --from again' step_cmd add again2 --class general return a value
step_cmd add again2 --class general --from again return a value >/dev/null
eq 'a dropped step is replaced with --from' "$?" 0
denied 'and the new one starts under design review' 'held for design-required' step_cmd done again2 HEAD
denied 'once it ended an id that begins with its own is held too' 'add this one with --from again' step_cmd add again-more --class general in other words
rework_verdict again2 again2-clear design.review pass >/dev/null || exit 1
for i in 1 2; do rework_verdict again2 "again2-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'the count of the step it replaced goes with it: the second redesign is the manager'"'"'s' 'requires a manager ruling' step_cmd drop again2 'once more'
step_cmd rule again2 split --into part1,part2 --reason 'two of them' >/dev/null || exit 1
step_cmd add part1 --class general --from again2 one part >/dev/null || exit 1
rework_verdict part1 part1-clear design.review pass >/dev/null || exit 1
for i in 1 2; do rework_verdict part1 "part1-fail-$i" review.result fail >/dev/null || exit 1; done
step_cmd drop part1 'its first redesign' >/dev/null
eq 'a split child starts its own count' "$?" 0
step_cmd add ruled --class general rule me out >/dev/null || exit 1
for i in 1 2; do rework_verdict ruled "ruled-fail-$i" review.result fail >/dev/null || exit 1; done
rework_verdict ruled ruled-clear design.review pass >/dev/null || exit 1
for i in 3 4; do rework_verdict ruled "ruled-fail-$i" review.result fail >/dev/null || exit 1; done
denied 'a step the manager holds is not replaced before the ruling' 'the manager rules it' step_cmd add ruled2 --class general --from ruled rule me out
step_cmd rule ruled abandon --reason 'another way' >/dev/null || exit 1
step_cmd add ruled2 --class general --from ruled rule me out >/dev/null
eq 'a step ruled abandon is replaced with --from' "$?" 0
denied 'and that one starts under design review too' 'held for design-required' step_cmd done ruled2 HEAD

# with a plan on both, the plan tells the steps apart, not a text they share
printf '## one\nfirst\n\n## two\nsecond\n' > "$TMP/steps.md"
step_cmd add p1 --class general --plan "$TMP/steps.md#one" see plan >/dev/null || exit 1
for i in 1 2; do rework_verdict p1 "p1-fail-$i" review.result fail >/dev/null || exit 1; done
step_cmd add p2 --class general --plan "$TMP/steps.md#two" see plan >/dev/null
eq 'another section of the plan under the same text is another step' "$?" 0
denied 'the same section is the same step, whatever its text' 'add this one with --from p1' step_cmd add q1 --class general --plan "$TMP/steps.md#one" in other words
step_cmd add w1 --class general --plan "$TMP/steps.md" see plan >/dev/null || exit 1
for i in 1 2; do rework_verdict w1 "w1-fail-$i" review.result fail >/dev/null || exit 1; done
step_cmd add w2 --class general --plan "$TMP/steps.md" see plan >/dev/null
eq 'a plan named without a section does not say which step it is' "$?" 0
