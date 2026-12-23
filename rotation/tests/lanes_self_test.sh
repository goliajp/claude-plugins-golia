#!/usr/bin/env bash
#
# rotation kernel — lanes: a second instance of the protocol in one project.
#
# A throwaway repository wired as the main lane and as lane `b`:
#   init.sh --lane     the lane's shims export the lane and resolve the root three levels up; the lane's
#                      conf / project.sh / rules are copies of the main lane's; the handoff is created
#   isolation          an event through the lane's shim lands in the lane's state with "lane":"b" and
#                      the main lane's events.jsonl is not touched; a main-lane event carries no lane
#   stop_hook          the main lane's hook (no ROTATION_LANE) consumes a lane's intent through the
#                      lane child, and the main lane's intent is judged on its own
#   subagent_stop_hook an agent registered in the lane's events gets its agent.end in the lane's
#                      events, written by the main lane's hook
#   lane_enter.sh      inside a worktree: .claude/ is a directory of links (own worktrees/, handoff
#                      → the lane's), the shared directory is linked, a shim through the links resolves
#                      the project root to the worktree (the event's head is the worktree's HEAD);
#                      the linked directory is in the exclude file, so the worktree is clean; refused on the main tree
#   init.sh --from     copies a lane's three files with that lane's name replaced in every spelling that
#                      names it, prints the count; an unknown source lane is exit 1, --from without --lane exit 2
#   lanes.sh           one line per lane (first lane first, named), branch / rid / executors; --json an array
#   claim.sh           add / list / drop in the shared claims.jsonl; another lane's overlapping claim is exit 3 and
#                      both stay in force; drop without a glob drops the lane's round; lane_close drops the round's
#   --all              doctor / recover / watchdog run every lane under `== lane <name> ==`, exit = the highest
#   lane_close.sh      in the lane's worktree: merge the base, the hook, the trigger (stubbed), the tag, the inbox
#                      row, lane.ready; refused off the lane's branch; a failing ROTATION_LANE_CLOSE_PRECHECK stops it
#                      before the merge (exit 1, its last 20 lines); a blocked trigger tags nothing; a conflict
#                      exits 3 naming the file; on a lane's first round (no commit count from the trigger, no inbox
#                      in the main tree) the row counts the lane's own commits and the inbox is made in the main tree
#   lane_merge.sh      merge.start / merge.end around a --no-ff merge of the tag; a conflict exits 3 and records
#                      status conflict; --returned records lane.returned and writes the inbox row
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
KBIN="$ROOT/bin"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'rm -rf "$TMP"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
expect_not() { if printf '%s\n' "$2" | grep -qE -- "$3"; then bad "$1 (/$3/ present)" "$2"; else ok "$1"; fi; }

# physical paths throughout: lane_enter.sh derives the main tree from git, which gives the
# physical path (/private/var vs /var on macOS), and the links must compare equal to it
TMP=$(cd "$TMP" && pwd -P)
REPO="$TMP/repo"
mkdir -p "$REPO"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.claude/\n.dev/\n' > "$REPO/.gitignore"
echo a > "$REPO/a.txt"; g add -A; g commit -q -m "feat: first"
SHA=$(g rev-parse --short HEAD)
mkdir -p "$REPO/.dev"; echo tool > "$REPO/.dev/tool.txt"

# ── init: main lane, then lane b ─────────────────────────────────────────
(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" >/dev/null 2>&1)
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane b 2>&1); rc=$?
expect_eq "init --lane: exit 0" "$rc" 0
LANE="$REPO/.claude/rotation-lanes/b"
expect_eq "init --lane: shims, conf, project.sh, rules, handoff present" \
  "$(for f in event.sh trigger.sh doctor.sh lib.sh rotation.conf project.sh close_rules.tsv handoff.md; do [ -e "$LANE/$f" ] && printf 1 || printf 0; done)" "11111111"
expect_has "init --lane: the shim exports the lane" "$(cat "$LANE/event.sh")" '^export ROTATION_LANE=b$'
expect_has "init --lane: the shim's root is three levels up" "$(cat "$LANE/event.sh")" 'cd "\$d/\.\./\.\./\.\."'
expect_has "init --lane: the shim reads the main lane's kernel.path" "$(cat "$LANE/event.sh")" 'rotation/kernel\.path'
expect_eq "init --lane: conf copied from the main lane's" "$(cmp -s "$LANE/rotation.conf" "$REPO/.claude/rotation/rotation.conf" && echo same)" same
expect_eq "init --lane: the lane's state directory exists" "$([ -d "$REPO/.claude/rotation-state/lanes/b" ] && echo yes)" yes
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane 'B ad' 2>&1); rc=$?
expect_eq "init --lane: a bad lane name is refused (exit 2)" "$rc" 2
out=$(cd "$REPO" && ROTATION_LANE=b bash -c '. .claude/rotation/lib.sh 2>&1; echo "$PROJECT_ROTATION_DIR|$STATE_DIR|$HANDOFF_FILE|$INTENT_FILE"')
expect_eq "lib.sh with ROTATION_LANE: every path follows the lane" "$out" \
  "$LANE|$REPO/.claude/rotation-state/lanes/b|$LANE/handoff.md|$LANE/autorun-intent"
out=$(cd "$REPO" && bash -c '. .claude/rotation/lib.sh 2>&1; echo "$PROJECT_ROTATION_DIR|$STATE_DIR|$HANDOFF_FILE|$INTENT_FILE"')
expect_eq "lib.sh without ROTATION_LANE: the single-lane layout" "$out" \
  "$REPO/.claude/rotation|$REPO/.claude/rotation-state|$REPO/.claude/handoff.md|$REPO/.claude/autorun-intent"
out=$(cd "$REPO" && ROTATION_LANE='x y' bash -c '. .claude/rotation/lib.sh' 2>&1); rc=$?
expect_eq "lib.sh: a bad lane name exits 2" "$rc" 2

# ── isolation of the event logs ──────────────────────────────────────────
(cd "$REPO" && bash .claude/rotation-lanes/b/event.sh harness.note note.kind=in-lane >/dev/null 2>&1)
(cd "$REPO" && bash .claude/rotation/event.sh harness.note note.kind=in-main >/dev/null 2>&1)
LEV="$REPO/.claude/rotation-state/lanes/b/events.jsonl"
MEV="$REPO/.claude/rotation-state/events.jsonl"
expect_eq "lane event: in the lane's log, tagged with the lane" "$(grep -c '"kind":"harness.note".*"lane":"b".*in-lane' "$LEV")" 1
expect_eq "lane event: not in the main lane's log" "$(grep -c 'in-lane' "$MEV")" 0
expect_eq "main event: in the main lane's log, no lane field" "$(grep -c 'in-main' "$MEV"):$(grep -c '"lane"' "$MEV")" "1:0"

# ── hooks: the main lane's hook serves the lanes ─────────────────────────
henv() { ( cd "$REPO" && env CLAUDE_PLUGIN_ROOT="$ROOT" CLAUDE_PROJECT_DIR="$REPO" CLAUDE_CODE_SESSION_ID=sess-L "$@" ); }
stop_payload() { printf '{"session_id":"s1","hook_event_name":"Stop","stop_hook_active":false}'; }
# the lane's intent with a handoff that passes INV-1..6, the main lane with none
printf 'r-lane-1\n' > "$LANE/autorun-intent"
printf '# lane handoff\n\nHEAD %s\n\n## rotate-trigger\n\naxis: A\nclosed: %s first\ngate: 1/0/0\n' "$SHA" "$SHA" > "$LANE/handoff.md"
printf '{"rotationId":"r-lane-1","ts":1,"trigger":"self","project":"repo","prevHead":"%s"}\n' "$SHA" > "$REPO/.claude/rotation-state/lanes/b/rotations.jsonl"
out=$(stop_payload | henv bash "$KBIN/stop_hook.sh" 2>&1); rc=$?
expect_eq "stop hook (main lane): exit 0" "$rc" 0
expect_has "stop hook: the lane's intent is judged by the lane child" "$out" 'rotation r-lane-1 (green|blocked)'
[ -e "$LANE/autorun-intent" ] && lane_intent=kept || lane_intent=consumed
expect_has "stop hook: the lane's verdict matches what happened to its intent" "$out $lane_intent" '(green.*consumed|blocked.*kept)'
[ -e "$REPO/.claude/autorun-intent" ] && bad "stop hook: a main-lane intent appeared" || ok "stop hook: the main lane has no intent and none was made"
# a registered lane agent: the main lane's hook writes its agent.end into the lane's events
(cd "$REPO" && ROTATION_AGENT_ID=ag-lane-w1 bash .claude/rotation-lanes/b/agent_log.sh start w-lane worker opus "lane work" >/dev/null 2>&1)
payload() { printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","agent_type":"general-purpose","agent_transcript_path":"/t/%s.jsonl"}' "$1" "$1"; }
out=$(payload ag-lane-w1 | henv bash "$KBIN/subagent_stop_hook.sh" 2>&1); rc=$?
expect_eq "subagent stop hook (main lane): exit 0" "$rc" 0
expect_eq "subagent stop hook: the lane agent's end is in the lane's events" "$(grep -c '"kind":"agent.end".*ag-lane-w1' "$LEV")" 1
expect_eq "subagent stop hook: nothing about it in the main lane's events" "$(grep -c 'ag-lane-w1' "$MEV")" 0
out=$(payload ag-lane-w1 | henv bash "$KBIN/subagent_stop_hook.sh" 2>&1)
expect_eq "subagent stop hook: a second stop writes no second end" "$(grep -c '"kind":"agent.end".*ag-lane-w1' "$LEV")" 1

. "$SCRIPT_DIR/fixtures/lanes_dispatch_cases.sh"
# ── lane_enter.sh in a worktree ─────────────────────────────────────────
printf 'ROTATION_LANE_SHARED_DIRS=.dev\n' >> "$LANE/rotation.conf"
WT="$TMP/wt"
g worktree add -q -b lane/b "$WT" develop
echo b > "$WT/b.txt"; git -C "$WT" -c user.name=t -c user.email=t@t -c commit.gpgsign=false add -A
git -C "$WT" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m "feat: lane work"
WSHA=$(git -C "$WT" rev-parse --short HEAD)
out=$(cd "$REPO" && bash "$KBIN/lane_enter.sh" b 2>&1); rc=$?
expect_eq "lane_enter on the main tree: refused (exit 1)" "$rc" 1
out=$(cd "$WT" && bash "$KBIN/lane_enter.sh" b 2>&1); rc=$?
expect_eq "lane_enter in the worktree: exit 0" "$rc" 0
expect_eq "lane_enter: .claude is a directory of its own with its own worktrees/" \
  "$([ -d "$WT/.claude" ] && [ ! -L "$WT/.claude" ] && [ -d "$WT/.claude/worktrees" ] && [ ! -L "$WT/.claude/worktrees" ] && echo yes)" yes
expect_eq "lane_enter: rotation/, rotation-lanes/, rotation-state/ are links to the main tree's" \
  "$(for d in rotation rotation-lanes rotation-state; do [ "$(readlink "$WT/.claude/$d")" = "$REPO/.claude/$d" ] && printf 1 || printf 0; done)" 111
expect_eq "lane_enter: handoff.md links to the lane's handoff" "$(readlink "$WT/.claude/handoff.md")" "$LANE/handoff.md"
[ -e "$WT/.claude/autorun-intent" ] && bad "lane_enter: the main lane's intent was linked" || ok "lane_enter: no autorun-intent link"
expect_eq "lane_enter: the shared directory from the conf is linked" "$(readlink "$WT/.dev")" "$REPO/.dev"
out=$(cd "$WT" && bash "$KBIN/lane_enter.sh" b 2>&1); rc=$?
expect_has "lane_enter: idempotent (0 links the second time)" "$out" ' 0 link\(s\) made'
# an ignore rule `.dev/` matches directories only, and the shared directory is a link: the exclude file covers it
expect_eq "lane_enter: the linked shared directory is not untracked in the worktree" "$(git -C "$WT" status --porcelain)" ""
expect_eq "lane_enter: /.dev is in the repository's exclude file once, after two runs" \
  "$(grep -cxF /.dev "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/info/exclude")" 1
echo later > "$REPO/.dev/later.txt"
expect_eq "lane_enter: what the main tree's .dev gains later is seen in the worktree" "$(cat "$WT/.dev/later.txt" 2>/dev/null)" later
expect_eq "lane_enter: the main tree's status is unchanged by the exclude" "$(git -C "$REPO" status --porcelain)" ""
(cd "$WT" && bash .claude/rotation-lanes/b/event.sh harness.note note.kind=from-wt >/dev/null 2>&1)
expect_eq "a shim through the links: the event's head is the worktree's HEAD, in the lane's log" \
  "$(grep 'from-wt' "$LEV" | grep -c "\"head\":\"$WSHA\"")" 1
out=$(cd "$WT" && bash -c '. .claude/rotation-lanes/b/lib.sh 2>&1; echo "$PROJECT_DIR"')
expect_eq "lib.sh through the links: the project root is the worktree" "$out" "$WT"

# ── cold start: the first executor of a lane gets a round id before any row exists ─
LANE2="$REPO/.claude/rotation-lanes/c"
(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane c >/dev/null 2>&1)
out=$(cd "$REPO" && ROTATION_AGENT_ID=ag-c1 CLAUDE_CODE_SESSION_ID=s bash .claude/rotation-lanes/c/agent_log.sh start c-01 rotation opus "first" 2>&1)
CEV="$REPO/.claude/rotation-state/lanes/c/events.jsonl"
crid=$(cat "$REPO/.claude/rotation-state/lanes/c/rotation.current" 2>/dev/null)
expect_has "cold start: agent_log minted a round id" "$crid" '^r-[0-9]+-[0-9a-f]{4}$'
expect_eq "cold start: rotation.start carries that id" "$(grep -c "\"kind\":\"rotation.start\".*\"rotationId\":\"$crid\"" "$CEV")" 1
expect_eq "cold start: autorun_current_rotation_id answers it" "$(cd "$REPO" && ROTATION_LANE=c bash -c '. .claude/rotation/lib.sh; autorun_current_rotation_id')" "$crid"
printf '{"rotationId":"r-9-abcd","ts":2,"trigger":"self","project":"repo","prevHead":"x"}\n' > "$REPO/.claude/rotation-state/lanes/c/rotations.jsonl"
expect_eq "once a row exists the row wins over rotation.current" "$(cd "$REPO" && ROTATION_LANE=c bash -c '. .claude/rotation/lib.sh; autorun_current_rotation_id')" "r-9-abcd"
LANE3="$REPO/.claude/rotation-lanes/d"
(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane d >/dev/null 2>&1)
(cd "$REPO" && ROTATION_ROTATION_ID=r-1793403061-ead6 ROTATION_AGENT_ID=ag-d1 bash .claude/rotation-lanes/d/agent_log.sh start d-01 rotation opus "adopt" >/dev/null 2>&1)
expect_eq "cold start: ROTATION_ROTATION_ID is adopted" "$(cat "$REPO/.claude/rotation-state/lanes/d/rotation.current")" "r-1793403061-ead6"
out=$(cd "$REPO" && ROTATION_ROTATION_ID=bogus ROTATION_AGENT_ID=ag-d2 bash .claude/rotation-lanes/d/agent_log.sh start d-02 rotation opus "bad" 2>&1); rc=$?
expect_eq "cold start: a malformed ROTATION_ROTATION_ID is refused only when still cold (here a marker exists: accepted)" "$rc" 0
expect_eq "main lane: no rotation.current is ever written while rows exist" "$([ -e "$REPO/.claude/rotation-state/rotation.current" ] && echo yes || echo no)" no

# ── a lane driven from the main tree is judged at its branch, not at the main tree's HEAD ─
printf 'export ROTATION_BASE_BRANCH=lane/b\n' >> "$LANE/project.sh"
echo c > "$REPO/c.txt"; g add -A; g commit -q -m "feat: main lane moves on"
MSHA=$(g rev-parse --short HEAD)
expect_eq "autorun_git_head in lane mode from the main tree: the lane branch's head" "$(cd "$REPO" && ROTATION_LANE=b bash -c '. .claude/rotation/lib.sh; autorun_git_head')" "$WSHA"

# ── event.sh refuses to write the first lane's log from inside a lane's tree ─
out=$(cd "$WT" && bash .claude/rotation/event.sh harness.note note.kind=guard-wt 2>&1); rc=$?
expect_eq "event.sh in lane b's worktree without ROTATION_LANE: refused (exit 2)" "$rc" 2
expect_has "the refusal names the lane's shim" "$out" "run it through the lane's shim .claude/rotation-lanes/b/event.sh"
expect_eq "nothing written to either log" "$(grep -c 'guard-wt' "$MEV" "$LEV" | awk -F: '{s += $2} END {print s}')" 0
out=$(cd "$WT" && bash "$KBIN/event.sh" harness.note note.kind=guard-wt 2>&1); rc=$?
expect_eq "the kernel's event.sh called by path from the worktree: refused too" "$rc" 2
mkdir -p "$REPO/.claude/lanes/b/sub"
out=$(cd "$REPO/.claude/lanes/b/sub" && bash "$KBIN/event.sh" harness.note note.kind=guard-dir 2>&1); rc=$?
expect_eq "a directory under .claude/lanes/b/: refused" "$rc:$(grep -c 'guard-dir' "$MEV")" "2:0"
rm -rf "$REPO/.claude/lanes"
(cd "$WT" && bash .claude/rotation-lanes/b/event.sh harness.note note.kind=guard-shim >/dev/null 2>&1); rc=$?
expect_eq "through the lane's shim from the worktree: written to the lane's log" "$rc:$(grep -c 'guard-shim' "$LEV")" "0:1"
(cd "$REPO" && bash .claude/rotation/event.sh harness.note note.kind=guard-main >/dev/null 2>&1); rc=$?
expect_eq "the first lane's shim from the main tree: written to its log" "$rc:$(grep -c 'guard-main' "$MEV")" "0:1"
expect_eq "autorun_git_head in the main lane: HEAD" "$(cd "$REPO" && bash -c '. .claude/rotation/lib.sh; autorun_git_head')" "$MSHA"
printf '{"rotationId":"r-7-beef","ts":1,"trigger":"self","project":"repo","prevHead":"%s"}\n' "$WSHA" > "$REPO/.claude/rotation-state/lanes/b/rotations.jsonl"
printf 'rotation=r-7-beef executor=x id=ag-x since=t session=s\n' > "$REPO/.claude/rotation-state/lanes/b/manager.active"
fc=$(cd "$REPO" && bash .claude/rotation-lanes/b/recover.sh --json --no-probe 2>/dev/null | python3 -c 'import json,sys; s=json.load(sys.stdin); print((s.get("foreign") or {}).get("count"), (s.get("head") or "").split(" ")[0])')
expect_eq "recover in lane mode: a main-lane commit is not a foreign commit of the lane; head is the lane's" "$fc" "0 $WSHA"

# ── TRIG-5 needs `need` prior rows before a same-axis streak can fire ─────
printf '{"rotationId":"r-7-beef","ts":1,"trigger":"self","project":"repo","prevHead":"%s","axis":"A"}\n{"rotationId":"r-8-beef","ts":2,"trigger":"self","project":"repo","prevHead":"%s","axis":"A"}\n' "$SHA" "$SHA" > "$REPO/.claude/rotation-state/lanes/b/rotations.jsonl"
printf '# lane handoff\n\nHEAD %s\n\n## rotate-trigger\n\naxis: A\nclosed: %s first\ngate: 1/0/0\n' "$SHA" "$SHA" > "$LANE/handoff.md"
t5=$(cd "$REPO" && bash .claude/rotation-lanes/b/trig_gate.sh 2>&1 | grep -E '^TRIG-5 ')
expect_has "TRIG-5 with 2 prior same-axis rows (need 7): PASS, not a streak" "$t5" '^TRIG-5 PASS .*only 2 prior'

# ── the first lane is a peer: named by ROTATION_LANE_NAME, its events carry the name ─
printf 'ROTATION_LANE_NAME=substrate\n' >> "$REPO/.claude/rotation/rotation.conf"
(cd "$REPO" && bash .claude/rotation/event.sh harness.note note.kind=named-first >/dev/null 2>&1)
expect_eq "first lane with ROTATION_LANE_NAME: its event carries the name" "$(grep -c 'named-first.*' "$MEV"):$(grep 'named-first' "$MEV" | grep -c '"lane":"substrate"')" "1:1"
expect_eq "first lane with ROTATION_LANE_NAME: paths unchanged" "$(cd "$REPO" && bash -c '. .claude/rotation/lib.sh; echo "$STATE_DIR"')" "$REPO/.claude/rotation-state"

# ── K2: init.sh --lane <name> --from <lane> ─────────────────────────────
cat >> "$LANE/rotation.conf" <<'EOF'
# lane `b` — rotation-lanes/b, lanes/b, lane-b, lane/b, lane b; not lane/bx nor lanes/b2
ROTATION_CLOSE_RULES=.claude/rotation-lanes/b/close_rules.tsv
EOF
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane q --from b 2>&1); rc=$?
expect_eq "init --from: exit 0" "$rc" 0
QC="$REPO/.claude/rotation-lanes/q/rotation.conf"
expect_has "init --from: the replacement count is printed" "$out" 'rotation\.conf copied from lane b — 7 replacement\(s\) b → q'
expect_has "init --from: every spelling naming the lane is replaced" "$(grep '^# lane' "$QC")" '^# lane `q` — rotation-lanes/q, lanes/q, lane-q, lane/q, lane q; not lane/bx nor lanes/b2$'
expect_eq "init --from: a path to the lane's rules points at the new lane" "$(grep '^ROTATION_CLOSE_RULES' "$QC" | tail -1)" "ROTATION_CLOSE_RULES=.claude/rotation-lanes/q/close_rules.tsv"
expect_has "init --from: project.sh comes from lane b (its base branch, renamed)" "$(cat "$REPO/.claude/rotation-lanes/q/project.sh")" 'ROTATION_BASE_BRANCH=lane/q'
expect_eq "init --from: the source lane is untouched" "$(grep -c 'rotation-lanes/b/close_rules' "$LANE/rotation.conf")" 1
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane r --from nosuch 2>&1); rc=$?
expect_eq "init --from: an unknown source lane exits 1" "$rc:$([ -d "$REPO/.claude/rotation-lanes/r" ] && echo made || echo none)" "1:none"
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --from b 2>&1); rc=$?
expect_eq "init --from without --lane: usage (exit 2)" "$rc" 2
out=$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane s 2>&1); rc=$?
expect_eq "init --lane without --from: still copies the first lane's conf" "$rc:$(cmp -s "$REPO/.claude/rotation-lanes/s/rotation.conf" "$REPO/.claude/rotation/rotation.conf" && echo same)" "0:same"
expect_eq "init: the new commands have shims" \
  "$(for f in lanes.sh lane_close.sh lane_merge.sh onboard_check.sh; do [ -x "$REPO/.claude/rotation-lanes/s/$f" ] && printf 1 || printf 0; done)" 1111

# ── K3: lanes.sh and the --all modes ────────────────────────────────────
out=$(cd "$REPO" && bash .claude/rotation/lanes.sh 2>&1); rc=$?
expect_eq "lanes.sh: exit 0, one line per lane, the first lane first under its name, then the windows and claims" "$rc:$(printf '%s\n' "$out" | awk '{print $1}' | tr '\n' ' ')" "0:substrate b c d q s windows: claims: "
expect_eq "lanes.sh: no window open" "$(printf '%s\n' "$out" | grep '^windows:')" "windows: none open"
expect_eq "lanes.sh: no claim" "$(printf '%s\n' "$out" | tail -1)" "claims: 0"
(cd "$REPO" && bash .claude/rotation-lanes/b/window.sh open bench --host mini --until +600 >/dev/null)
out=$(cd "$REPO" && bash .claude/rotation/lanes.sh 2>&1)
expect_has "lanes.sh: a window lane b opened shows on the windows line" "$(printf '%s\n' "$out" | grep '^windows:')" "windows: bench\\(host=mini until="
(cd "$REPO" && bash .claude/rotation-lanes/b/window.sh close bench >/dev/null)
expect_has "lanes.sh: lane b's branch and rid" "$(printf '%s\n' "$out" | grep '^b ')" 'branch=lane/b rid=r-[0-9a-z-]+ head=[0-9a-f]+ '
expect_has "lanes.sh: lane c's running executor and its manager marker" "$(printf '%s\n' "$out" | grep '^c ')" 'last=rotation\.start@[0-9T:Z-]+ executors=1:c-01\(ag-c1\) manager=yes$'
expect_has "lanes.sh: the first lane has no executor" "$(printf '%s\n' "$out" | grep '^substrate ')" 'executors=0 manager=no$'
js=$(cd "$REPO" && bash .claude/rotation/lanes.sh --json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(len(a), a[0]["value"] == "", a[2]["executors"][0]["id"], a[1]["branch"])')
expect_eq "lanes.sh --json: an array, the first lane's value empty, executors and branch carried" "$js" "6 True ag-c1 lane/b"
out=$(cd "$REPO" && bash .claude/rotation/lanes.sh --bogus 2>&1); rc=$?
expect_eq "lanes.sh: an unknown option is usage (exit 2)" "$rc" 2

# ── H7: path claims shared by every lane ────────────────────────────────
CLF="$REPO/.claude/rotation-state/claims.jsonl"
out=$(cd "$REPO" && bash .claude/rotation-lanes/b/claim.sh add 'crates/core/*' --reason "fix tdz" 2>&1); rc=$?
expect_eq "claim add: exit 0, no other lane's claim" "$rc" 0
expect_eq "claim add: one claim.add line in the shared file, lane and glob" \
  "$(python3 -c 'import json,sys; r=[json.loads(l) for l in open(sys.argv[1])]; print(len(r), r[0]["kind"], r[0]["lane"], r[0]["glob"], r[0]["reason"], bool(r[0]["rid"]), type(r[0]["ts"]).__name__)' "$CLF")" \
  "1 claim.add b crates/core/* fix tdz True int"
out=$(cd "$REPO" && bash .claude/rotation-lanes/b/claim.sh add 'crates/core/*' --reason again 2>&1); rc=$?
expect_eq "claim add: the same lane claiming an overlapping glob again is no conflict" "$rc" 0
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh add web/app.ts --reason ui 2>&1); rc=$?
expect_eq "claim add: a disjoint glob of another lane, exit 0" "$rc" 0
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh add crates/core/src/tdz.rs --reason "same bug" 2>&1); rc=$?
expect_eq "claim add: a path the other lane's glob matches is a conflict (exit 3)" "$rc" 3
expect_has "claim add: the conflict names the other lane's claim" "$out" '^CONFLICT lane=b glob=crates/core/\* reason=again since=[0-9T:Z-]+$'
out=$(cd "$REPO" && bash .claude/rotation/claim.sh add 'crates/*' 2>&1); rc=$?
expect_eq "claim add: a glob matching the others' literals conflicts with both (the first lane, named)" "$rc:$(printf '%s\n' "$out" | grep -c '^CONFLICT')" "3:2"
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh add 'crates/*/x.rs' 2>&1); rc=$?
expect_eq "claim add: crates/*/x.rs against crates/core/* — neither matches the other's literal, no conflict with b" \
  "$rc:$(printf '%s\n' "$out" | grep -c 'lane=b')" "3:0"
out=$(cd "$REPO" && bash .claude/rotation/claim.sh list 2>&1); rc=$?
expect_eq "claim list: every claim in force, both sides of a conflict recorded" "$rc:$(printf '%s\n' "$out" | awk '{print $1 ":" $2}' | tr '\n' ' ')" \
  "0:b:crates/core/* c:web/app.ts c:crates/core/src/tdz.rs substrate:crates/* c:crates/*/x.rs claims::5 "
expect_eq "claim list: last line the count" "$(printf '%s\n' "$out" | tail -1)" "claims: 5"
expect_eq "claim list GLOB: only the overlapping ones" "$(cd "$REPO" && bash .claude/rotation/claim.sh list crates/core/src/tdz.rs | tail -1)" "claims: 3"
expect_eq "lanes.sh: the claims line counts by lane" "$(cd "$REPO" && bash .claude/rotation/lanes.sh | tail -1)" "claims: 5 (b:1, c:3, substrate:1)"
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh drop web/app.ts 2>&1); rc=$?
expect_eq "claim drop GLOB: exit 0, gone from the list" "$rc:$(cd "$REPO" && bash .claude/rotation/claim.sh list | grep -c web/app.ts)" "0:0"
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh drop web/app.ts 2>&1); rc=$?
expect_eq "claim drop GLOB: no such claim in force is exit 1" "$rc" 1
out=$(cd "$REPO" && bash .claude/rotation-lanes/b/claim.sh drop 'crates/*' 2>&1); rc=$?
expect_eq "claim drop GLOB: another lane's claim is not this lane's to drop (exit 1)" "$rc" 1
out=$(cd "$REPO" && bash .claude/rotation-lanes/c/claim.sh drop 2>&1); rc=$?
expect_eq "claim drop without a glob: every claim of the lane's round" "$rc:$(cd "$REPO" && bash .claude/rotation/claim.sh list | awk '{print $1}' | tr '\n' ' ')" "0:b substrate claims: "
expect_eq "claim file: append-only (adds and drops are lines)" "$(grep -c '"kind":"claim.add"' "$CLF"):$(grep -c '"kind":"claim.drop"' "$CLF")" "6:3"
out=$(cd "$REPO" && bash .claude/rotation/claim.sh add 2>&1); rc=$?
expect_eq "claim add without a glob: usage (exit 2)" "$rc" 2
out=$(cd "$REPO" && bash .claude/rotation/claim.sh drop x --rid r-1 2>&1); rc=$?
expect_eq "claim drop GLOB --rid: usage (exit 2)" "$rc" 2
rm -f "$CLF"

out=$(cd "$REPO" && bash .claude/rotation/doctor.sh --all 2>&1); rc=$?
expect_eq "doctor --all: one header per lane" "$(printf '%s\n' "$out" | grep -c '^== lane ')" 6
expect_eq "doctor --all: each lane's verdict line follows its header" "$(printf '%s\n' "$out" | grep -cE '^DOCTOR (PASS|FAIL)')" 6
expect_eq "doctor --all: exit is the worst (these fixtures have no adapter commands: 1)" "$rc" 1
expect_has "doctor --all: a lane's run is that lane's" "$(printf '%s\n' "$out" | sed -n '/^== lane c ==/,/^== lane d ==/p')" '^PASS lane c '
out=$(cd "$REPO" && bash .claude/rotation-lanes/b/doctor.sh --all 2>&1)
expect_eq "doctor --all through a lane's shim: still every lane" "$(printf '%s\n' "$out" | grep -c '^== lane ')" 6
out=$(cd "$REPO" && bash .claude/rotation/recover.sh --all --no-probe 2>&1); rc=$?
expect_eq "recover --all: exit 0, one header and one action line per lane" \
  "$rc:$(printf '%s\n' "$out" | grep -c '^== lane '):$(printf '%s\n' "$out" | grep -cE '^(RESUME|CLEAN|RESPAWN|IDLE)')" "0:6:6"
out=$(cd "$REPO" && bash .claude/rotation/recover.sh --all --json --no-probe 2>&1)
expect_eq "recover --all --json: one JSON page per lane" "$(printf '%s\n' "$out" | grep -c '^{')" 6
worst=0
for l in "" b c d q s; do
  (cd "$REPO" && ROTATION_LANE=$l bash .claude/rotation/watchdog.sh --once >/dev/null 2>&1); r=$?
  [ "$r" -le "$worst" ] || worst=$r
done
out=$(cd "$REPO" && bash .claude/rotation/watchdog.sh --all --once 2>&1); rc=$?
expect_eq "watchdog --all --once: exit is the highest of the lanes' own (here $worst)" "$rc" "$worst"
expect_eq "watchdog --all --once: every lane's line under its header" "$(printf '%s\n' "$out" | grep -c '^== lane ')" 6
expect_has "watchdog --all --once: lane d runs two executors" "$(printf '%s\n' "$out" | sed -n '/^== lane d ==/,/^== lane q ==/p')" '^MULTI-EXECUTOR n=2'
out=$(cd "$REPO" && bash .claude/rotation/watchdog.sh --all --interval 1 2>&1); rc=$?
expect_eq "watchdog --all: the first pass with a hit exits with it" "$rc" "$worst"
expect_has "watchdog --all: the hit lane is printed under its header" "$out" '== lane d =='
expect_not "watchdog --all: lanes without a hit are not printed" "$out" '^OK '
out=$(cd "$REPO" && bash .claude/rotation/watchdog.sh --once 2>&1); rc=$?
expect_not "watchdog without --all: no lane headers" "$out" '^== lane '

# ── K4: lane_close.sh and lane_merge.sh ─────────────────────────────────
# a second project whose kernel is a copy with the trigger stubbed (its gate is TRIG-1..9 against stamps
# and rows; lane_close only has to call it and act on its exit)
KP="$TMP/kplug"; mkdir -p "$KP/bin"; cp "$KBIN"/*.sh "$KBIN"/*.py "$KP/bin/"; cp "$KBIN"/../*.tsv "$KP/"
cat > "$KP/bin/trigger.sh" <<'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
[ "${STUB_TRIGGER_RC:-0}" = 0 ] || { echo "TRIG-1 FAIL stub"; exit 1; }
next=${STUB_NEXT:-r-2000000000-abcd}
autorun_record_event rotation.end trigger=self "next=$next"
printf '%s\n' "$next" > "$INTENT_FILE"
printf '{"rotationId":"%s","trigger":"self","project":"p","commitsInSession":%s}\n' "$next" "${STUB_COMMITS:-3}" >> "$ROTATIONS_LOG"
echo "rotation $next triggered (self, stub)"
EOF
# lane_close runs claim.sh after the tag and before its last event: with STUB_BREAK_LOG set, the log at that path
# becomes a directory there (kept aside as .kept), so the close's last event cannot be written, also as root
{ head -1 "$KBIN/claim.sh"
  printf '[ -z "${STUB_BREAK_LOG:-}" ] || { mv "$STUB_BREAK_LOG" "$STUB_BREAK_LOG.kept" && mkdir "$STUB_BREAK_LOG"; }\n'
  tail -n +2 "$KBIN/claim.sh"; } > "$KP/bin/claim.sh"
P="$TMP/proj"; mkdir -p "$P"
gp() { git -C "$P" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
gp init -q -b develop
printf '.claude/\n' > "$P/.gitignore"; echo x > "$P/x.txt"; gp add -A; gp commit -q -m "feat: first"
(cd "$P" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" >/dev/null 2>&1)
(cd "$P" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" --lane p >/dev/null 2>&1)
PL="$P/.claude/rotation-lanes/p"
printf 'export ROTATION_BASE_BRANCH=lane/p\n' >> "$PL/project.sh"
printf 'ROTATION_INBOX_INSERT_LINE=3\nROTATION_LANE_CLOSE_HOOK=touch .claude/hook-ran\n' >> "$PL/rotation.conf"
printf 'ROTATION_INBOX_INSERT_LINE=3\n' >> "$P/.claude/rotation/rotation.conf"
printf '# inbox\n\n| date | rule | where |\n|---|---|---|\n| old | row | x |\n' > "$P/.claude/autorun-inbox.md"
printf 'r-1999999999-0001\n' > "$P/.claude/rotation-state/lanes/p/rotation.current"
(cd "$P" && bash .claude/rotation-lanes/p/event.sh gate.end 'gate=raw:{"sha":"x","pass":7,"fail":0,"skip":1}' >/dev/null)
PW="$TMP/pwt"
gp worktree add -q -b lane/p "$PW" develop
gw() { git -C "$PW" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
echo p > "$PW/p.txt"; gw add -A; gw commit -q -m "feat: lane work"
(cd "$PW" && bash "$KP/bin/lane_enter.sh" p >/dev/null 2>&1)
echo d > "$P/d.txt"; gp add -A; gp commit -q -m "feat: develop moves on"

out=$(cd "$P" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "lane_close off the lane's branch (main tree on develop): exit 1" "$rc" 1
out=$(cd "$PW" && bash .claude/rotation/lane_close.sh 2>&1); rc=$?
expect_eq "lane_close through the first lane's shim: usage (exit 2)" "$rc" 2
# step 0: the trace check refuses before anything is merged
PHEAD=$(gw rev-parse HEAD)
echo t1 > "$PW/t1.txt"; gw add -A; gw commit -q -m "fix: picked from a worker" -m "Agent-Origin: w-pick"
TSHA=$(gw rev-parse --short=9 HEAD)
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "trace check: an Agent-Origin trailer is refused (exit 1, no tag)" "$rc:$(gp tag -l 'lane/p/*' | wc -l | tr -d ' ')" "1:0"
expect_has "trace check: the commit is named" "$out" "^lane_close: commit $TSHA carries a trace:$"
expect_has "trace check: the trailer line is shown" "$out" '^  3:Agent-Origin: w-pick$'
expect_not "trace check: nothing merged" "$out" '^lane_close: 1 merge'
expect_eq "trace check: the lane's HEAD is unchanged" "$(gw rev-parse --short=9 HEAD)" "$TSHA"
gw reset -q --hard "$PHEAD"
echo t2 > "$PW/t2.txt"; gw add -A; gw commit -q -m "feat: lane thing" -m "Generated with some tool"
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "trace check: 'Generated with' in a message is refused (exit 1)" "$rc" 1
expect_has "trace check: that line is shown" "$out" '^  3:Generated with some tool$'
gw reset -q --hard "$PHEAD"
printf 'ROTATION_HANDOFF_SECTIONS=架构影响|rotate-trigger|下一步\n' >> "$PL/rotation.conf"
printf '# lane handoff\n\n## rotate-trigger\n\naxis: A\n' > "$PL/handoff.md"
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "handoff check: missing sections are refused (exit 1, no tag)" "$rc:$(gp tag -l 'lane/p/*' | wc -l | tr -d ' ')" "1:0"
expect_has "handoff check: the missing titles are listed" "$(printf '%s\n' "$out" | grep -A2 'lacks section')" '^  架构影响$'
expect_has "handoff check: every missing title, not just the first" "$out" '^  下一步$'
expect_not "handoff check: a present title is not listed" "$out" '^  rotate-trigger$'
expect_not "handoff check: nothing merged" "$out" '^lane_close: 1 merge'
printf '# lane handoff\n\n### 本轮的架构影响\n\nnone\n\n## rotate-trigger\n\naxis: A\n\n**下一步**: x\n' > "$PL/handoff.md"
# the project's precheck: after the trace check, before the merge, with the merge base and HEAD
printf '%s\n' 'ROTATION_LANE_CLOSE_PRECHECK=for i in $(seq 1 25); do echo l$i; done; echo "mb=$ROTATION_MERGE_BASE head=$ROTATION_HEAD"; exit 4' >> "$PL/rotation.conf"
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "precheck failing: exit 1, no tag" "$rc:$(gp tag -l 'lane/p/*' | wc -l | tr -d ' ')" "1:0"
expect_has "precheck failing: its exit code" "$out" '^lane_close: the precheck failed \(exit 4\)'
expect_has "precheck: the merge base and HEAD are in its environment" "$out" "^  mb=$(gw merge-base develop HEAD) head=$(gw rev-parse HEAD)\$"
expect_eq "precheck failing: only its last 20 lines" "$(printf '%s\n' "$out" | grep -cE '^  l[0-9]+$'):$(printf '%s\n' "$out" | grep -c '^  l6$'):$(printf '%s\n' "$out" | grep -c '^  l7$')" "19:0:1"
expect_not "precheck failing: nothing merged" "$out" '^lane_close: 1 merge'
expect_eq "precheck failing: the lane's HEAD is unchanged" "$(gw rev-parse HEAD)" "$(gw rev-parse "$PHEAD")"
printf '%s\n' 'ROTATION_LANE_CLOSE_PRECHECK=test "$ROTATION_MERGE_BASE" = "$(git merge-base develop HEAD)" && touch .claude/precheck-ran' >> "$PL/rotation.conf"
(cd "$PW" && bash .claude/rotation-lanes/p/claim.sh add 'crates/a/*' --reason w1 >/dev/null && bash .claude/rotation-lanes/p/claim.sh add crates/b.rs >/dev/null)
out=$(cd "$PW" && STUB_TRIGGER_RC=1 bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "lane_close with the trigger blocked: exit 1, no tag" "$rc:$(gp tag -l 'lane/p/*' | wc -l | tr -d ' ')" "1:0"
expect_has "clean commits and handoff: past step 0 to the merge" "$out" '^lane_close: 1 merge develop into lane/p$'
expect_eq "precheck passing: it ran in the worktree, and the close went on" "$([ -e "$PW/.claude/precheck-ran" ] && echo yes):$(printf '%s\n' "$out" | grep -c '^lane_close: 0 precheck: ')" "yes:1"
expect_has "lane_close blocked: the gate's lines are shown" "$out" 'TRIG-1 FAIL stub'
expect_eq "lane_close blocked: the lane's claims stay" "$(cd "$PW" && bash .claude/rotation/claim.sh list | tail -1)" "claims: 2"
rm -f "$PW/.claude/hook-ran"
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
TAGP=lane/p/r-1999999999-0001
expect_eq "lane_close: exit 0" "$rc" 0
expect_has "lane_close: last line" "$(printf '%s\n' "$out" | tail -1)" "^LANE READY $TAGP head=[0-9a-f]+$"
expect_eq "lane_close: the tag is the closed round's, at the worktree's HEAD" "$(gp rev-parse "$TAGP^{commit}")" "$(gw rev-parse HEAD)"
expect_eq "lane_close: develop was merged into the lane (two parents, the message)" \
  "$(gw log -1 --format='%p|%s' "$TAGP" | awk -F'|' '{print split($1, a, " ") "|" $2}')" "2|merge: develop into lane/p"
expect_eq "lane_close: the hook ran in the worktree" "$([ -e "$PW/.claude/hook-ran" ] && echo yes)" yes
expect_eq "lane_close: the round's claims are dropped, reason lane-close" \
  "$(cd "$P" && bash .claude/rotation/claim.sh list | tail -1):$(grep -c '"kind":"claim.drop".*"reason":"lane-close"' "$P/.claude/rotation-state/claims.jsonl")" "claims: 0:2"
expect_has "lane_close: says so" "$out" '^lane_close: 4 claim.sh: p dropped 2 claim\(s\) of round r-1999999999-0001$'
expect_eq "lane_close: the inbox row at line 3 (the main tree's inbox, through the link)" "$(sed -n 3p "$P/.claude/autorun-inbox.md")" \
  "| $(date +%F) | $TAGP ready · 3 commit · gate 7/0/1 | .claude/rotation-lanes/p/handoff.md |"
expect_eq "lane_close: the rest of the inbox is kept" "$(sed -n '1p;4p;6p' "$P/.claude/autorun-inbox.md" | tr '\n' '~')" "# inbox~| date | rule | where |~| old | row | x |~"
PEV="$P/.claude/rotation-state/lanes/p/events.jsonl"
ready=$(grep '"kind":"lane.ready"' "$PEV" | python3 -c 'import json,sys; e=json.loads(sys.stdin.readline()); r=e["ready"]; print(e["tag"], e["lane"], r["rid"], r["commits"], r["gate"]["pass"], r["gate"]["fail"], r["gate"]["skip"], r["mergedFrom"], r["inboxLine"], r["handoff"], r["head"] == e["head"])')
expect_eq "lane_close: lane.ready carries tag, rid, commits, gate, base, inbox line, handoff" "$ready" \
  "$TAGP p r-1999999999-0001 3 7 0 1 develop 3 .claude/rotation-lanes/p/handoff.md True"

out=$(cd "$P" && bash .claude/rotation/lane_merge.sh "$TAGP" 2>&1); rc=$?
expect_eq "lane_merge: exit 0" "$rc" 0
MEVP="$P/.claude/rotation-state/events.jsonl"
expect_eq "lane_merge: a --no-ff merge commit on develop with the message" \
  "$(gp log -1 --format='%p|%s' | awk -F'|' '{print split($1, a, " ") "|" $2}')" "2|merge: $TAGP into develop"
chain=$(python3 -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
s = [e for e in ev if e["kind"] == "lane.merge.start"][-1]; e = [e for e in ev if e["kind"] == "lane.merge.end"][-1]
print(s["tag"] == e["tag"] == sys.argv[2], s["merge"]["baseHead"] == e["merge"]["baseHead"], e["merge"]["status"], e["merge"]["commit"] == sys.argv[3], s["merge"]["tagHead"] == sys.argv[4])' \
  "$MEVP" "$TAGP" "$(gp rev-parse --short HEAD)" "$(gp rev-parse --short "$TAGP^{commit}")")
expect_eq "lane_merge: merge.start / merge.end share the tag and base head, end has the merge commit" "$chain" "True True ok True True"
out=$(cd "$P" && bash .claude/rotation/lane_merge.sh lane/p/r-nosuch 2>&1); rc=$?
expect_eq "lane_merge: no such tag is exit 1" "$rc" 1
out=$(cd "$P" && bash .claude/rotation/lane_merge.sh notatag 2>&1); rc=$?
expect_eq "lane_merge: not a lane tag is usage (exit 2)" "$rc" 2

# conflicts: the lane and develop change the same line
gw merge -q --ff-only develop 2>/dev/null || gw merge -q --no-edit develop
echo lane > "$PW/x.txt"; gw commit -q -am "fix: lane side"
echo dev > "$P/x.txt"; gp commit -q -am "fix: develop side"
out=$(cd "$PW" && bash .claude/rotation-lanes/p/lane_close.sh 2>&1); rc=$?
expect_eq "lane_close with a conflicting base: exit 3" "$rc" 3
expect_has "lane_close conflict: the file is named" "$out" '^  x\.txt$'
gw merge --abort
gp tag lane/p/r-conflict-0001 lane/p
out=$(cd "$P" && bash .claude/rotation/lane_merge.sh lane/p/r-conflict-0001 2>&1); rc=$?
expect_eq "lane_merge with a conflict: exit 3" "$rc" 3
expect_eq "lane_merge conflict: merge.end records the conflict, no commit" \
  "$(grep '"kind":"lane.merge.end"' "$MEVP" | tail -1 | python3 -c 'import json,sys; e=json.loads(sys.stdin.readline()); print(e["tag"], e["merge"]["status"], e["merge"]["commit"])')" "lane/p/r-conflict-0001 conflict None"
gp merge --abort

REV=$(gp rev-parse --short HEAD)
out=$(cd "$P" && bash .claude/rotation/lane_merge.sh --returned "$TAGP" "build regressed" "$REV" 2>&1); rc=$?
expect_eq "lane_merge --returned: exit 0" "$rc" 0
expect_eq "lane_merge --returned: lane.returned carries tag, reason, revert" \
  "$(grep '"kind":"lane.returned"' "$MEVP" | python3 -c 'import json,sys; e=json.loads(sys.stdin.readline()); print(e["tag"], "|", e["returned"]["reason"], "|", e["returned"]["revert"])')" "$TAGP | build regressed | $REV"
expect_eq "lane_merge --returned: the inbox row at line 3" "$(sed -n 3p "$P/.claude/autorun-inbox.md")" \
  "| $(date +%F) | $TAGP returned · build regressed · revert $REV | .claude/rotation-lanes/p/handoff.md |"
out=$(cd "$P" && bash .claude/rotation/lane_merge.sh --returned "$TAGP" "x" deadbeef0 2>&1); rc=$?
expect_eq "lane_merge --returned: an unknown revert commit is exit 1" "$rc" 1

# ── lane_close on a lane's first round, the main tree without an inbox ──
# the trigger records no commit count (no earlier self row), and lane_enter had no inbox to link
Q="$TMP/projq"; mkdir -p "$Q"
gq() { git -C "$Q" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
gq init -q -b develop
printf '.claude/\n' > "$Q/.gitignore"; echo x > "$Q/x.txt"; gq add -A; gq commit -q -m "feat: first"
(cd "$Q" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" >/dev/null 2>&1)
(cd "$Q" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" --lane q >/dev/null 2>&1)
printf 'export ROTATION_BASE_BRANCH=lane/q\n' >> "$Q/.claude/rotation-lanes/q/project.sh"
printf 'r-1999999999-0002\n' > "$Q/.claude/rotation-state/lanes/q/rotation.current"
QW="$TMP/qwt"
gq worktree add -q -b lane/q "$QW" develop
gqw() { git -C "$QW" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
echo 1 > "$QW/q1.txt"; gqw add -A; gqw commit -q -m "feat: lane q one"
echo 2 > "$QW/q2.txt"; gqw add -A; gqw commit -q -m "feat: lane q two"
(cd "$QW" && bash "$KP/bin/lane_enter.sh" q >/dev/null 2>&1)
echo d > "$Q/d.txt"; gq add -A; gq commit -q -m "feat: develop moves on"
out=$(cd "$QW" && STUB_COMMITS=null bash .claude/rotation-lanes/q/lane_close.sh 2>&1); rc=$?
TAGQ=lane/q/r-1999999999-0002
expect_eq "first round: lane_close exit 0" "$rc" 0
expect_eq "first round: the inbox is created in the main tree, not in the worktree" \
  "$([ -f "$Q/.claude/autorun-inbox.md" ] && echo main):$([ -e "$QW/.claude/autorun-inbox.md" ] && echo wt)" "main:"
expect_eq "first round: the row counts the lane's own commits, not the merge of develop" \
  "$(sed -n 1p "$Q/.claude/autorun-inbox.md" 2>/dev/null)" "| $(date +%F) | $TAGQ ready · 2 commit · gate ?/?/? | .claude/rotation-lanes/q/handoff.md |"
expect_eq "first round: lane.ready carries the same count" \
  "$(grep '"kind":"lane.ready"' "$Q/.claude/rotation-state/lanes/q/events.jsonl" | python3 -c 'import json,sys; print(json.loads(sys.stdin.readline())["ready"]["commits"])')" 2

# ── a bundle that delivers when met: the rounds before the goal are closed without delivery ──
R="$TMP/projr"; mkdir -p "$R"
gr() { git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
gr init -q -b develop
printf '.claude/\n' > "$R/.gitignore"; echo x > "$R/x.txt"; gr add -A; gr commit -q -m "feat: first"
(cd "$R" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" >/dev/null 2>&1)
(cd "$R" && CLAUDE_PLUGIN_ROOT="$KP" bash "$KP/bin/init.sh" --lane r >/dev/null 2>&1)
printf 'export ROTATION_BASE_BRANCH=lane/r\n' >> "$R/.claude/rotation-lanes/r/project.sh"
printf 'ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> "$R/.claude/rotation-lanes/r/rotation.conf"
printf '# inbox\n' > "$R/.claude/autorun-inbox.md"
REV="$R/.claude/rotation-state/lanes/r/events.jsonl"
RMAIN="$R/.claude/rotation-state/events.jsonl"
mkdir -p "$(dirname "$REV")"
# ronce RID LINE: append one fixture event to lane r's log
ronce() { python3 -c 'import json,sys,time; e=json.loads(sys.argv[2]); t=int(time.time()); e.setdefault("ts", t); e.setdefault("id", "%d-%08x" % (t, abs(hash(sys.argv[2])) % 2**32)); open(sys.argv[1], "a").write(json.dumps(e) + "\n")' "$REV" "$1"; }
VR=v-on-met
ronce '{"kind":"manager.start","managerSession":"codex:rmgr","manager":{}}'
ronce '{"kind":"bundle.open","bundleProtocol":2,"bundle":{"id":"goal","sha256":"'$VR'","expect":"done","delivery":"on-met"}}'
ronce '{"kind":"bundle.accept","bundle":{"id":"goal","sha256":"'$VR'","rounds":4}}'
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0011","rplan":{"bundle":"goal","n":1}}'
printf 'r-1999999999-0011\n' > "$R/.claude/rotation-state/lanes/r/rotation.current"
RW="$TMP/rwt"
gr worktree add -q -b lane/r "$RW" develop
grw() { git -C "$RW" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
echo 1 > "$RW/r1.txt"; grw add -A; grw commit -q -m "feat: lane r one"
(cd "$RW" && bash "$KP/bin/lane_enter.sh" r >/dev/null 2>&1)
rclose() { (cd "$RW" && STUB_NEXT="$1" bash .claude/rotation-lanes/r/lane_close.sh 2>&1); }
inbox_rows() { grep -c '^| ' "$R/.claude/autorun-inbox.md"; }
TAGR1=lane/r/r-1999999999-0011
out=$(rclose r-1999999999-0012); rc=$?
expect_eq "on-met r1: lane_close exit 0" "$rc" 0
expect_has "on-met r1: the reason line" "$out" "^lane_close: goal delivers when met and has no met reading in this round \(run hardev bundle check goal if this round reached the goal\); closed without delivery$"
expect_has "on-met r1: last line LANE HELD" "$(printf '%s\n' "$out" | tail -1)" "^LANE HELD $TAGR1 head=[0-9a-f]+ bundle=goal r1$"
expect_eq "on-met r1: tagged, no inbox row, lane.held and no lane.ready" \
  "$(gr tag -l "$TAGR1"):$(inbox_rows):$(grep -c '"kind":"lane.held"' "$REV"):$(grep -c '"kind":"lane.ready"' "$REV")" "$TAGR1:0:1:0"
expect_eq "on-met r1: lane.held carries rid, head, bundle, n" \
  "$(grep '"kind":"lane.held"' "$REV" | python3 -c 'import json,sys; h=json.loads(sys.stdin.readline())["held"]; print(h["rid"], h["bundle"], h["n"], h["mergedFrom"], h["handoff"])')" \
  "r-1999999999-0011 goal 1 develop .claude/rotation-lanes/r/handoff.md"
before=$(wc -l < "$RMAIN" 2>/dev/null || echo 0)
out=$(cd "$R" && bash .claude/rotation/lane_merge.sh "$TAGR1" 2>&1); rc=$?
expect_eq "on-met r1: lane_merge refuses the held tag" "$rc" 1
expect_has "on-met r1: lane_merge says why" "$out" "^lane_merge: $TAGR1 was closed without delivery \(goal r1 of a bundle that delivers when met\); merge the delivering tag,$"
expect_has "on-met r1: lane_merge names lane deliver" "$out" "hardev --lane r lane deliver $TAGR1 --basis"
out=$(cd "$R" && bash .claude/rotation/lane_merge.sh --returned "$TAGR1" "no" 2>&1); rc=$?
expect_eq "on-met r1: lane_merge --returned refuses the held tag" "$rc:$out" "1:lane_merge: $TAGR1 was never delivered, so there is nothing to return"
expect_eq "on-met r1: the refusals wrote no event" "$(wc -l < "$RMAIN" 2>/dev/null || echo 0)" "$before"
# a hand-written lane.ready does not deliver it
ronce '{"kind":"lane.ready","tag":"'$TAGR1'","ready":{"rid":"r-1999999999-0011","head":"0"}}'
out=$(cd "$R" && bash .claude/rotation/lane_merge.sh "$TAGR1" 2>&1); rc=$?
expect_eq "on-met r1: a hand-written lane.ready does not deliver the tag" "$rc" 1
printf '{"kind":"lane.returned","ts":%s,"id":"%s-0000aaaa","tag":"%s"}\n' "$(date +%s)" "$(date +%s)" "$TAGR1" >> "$RMAIN"
expect_eq "on-met r1: a return of the undelivered tag is charged to no bundle" \
  "$(cd "$R" && bash .claude/rotation-lanes/r/round.sh next 2>/dev/null)" "BIND goal r2"

# r2 reaches the goal: delivered
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0012","rplan":{"bundle":"goal","n":2}}'
ronce '{"kind":"bundle.close","rotationId":"r-1999999999-0012","bundleProtocol":2,"bundle":{"id":"goal","result":"met","sha256":"'$VR'"}}'
echo 2 > "$RW/r2.txt"; grw add -A; grw commit -q -m "feat: lane r two"
out=$(rclose r-1999999999-0013); rc=$?
expect_eq "on-met r2 (met): LANE READY and an inbox row" "$rc:$(printf '%s\n' "$out" | tail -1 | cut -d' ' -f1-3):$(inbox_rows)" "0:LANE READY lane/r/r-1999999999-0012:1"

# the manager delivers the held tag later
out=$(cd "$R" && env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_AGENT_ID -u ROTATION_AGENT_FAMILY ROTATION_LANE=r CODEX_THREAD_ID=rmgr bash "$KP/bin/lane_return.sh" deliver "$TAGR1" --basis 'the first round is wanted alone' 2>&1); rc=$?
expect_eq "lane deliver: exit 0" "$rc" 0
expect_has "lane deliver: last line" "$(printf '%s\n' "$out" | tail -1)" "^LANE DELIVERED $TAGR1$"
expect_eq "lane deliver: an inbox row" "$(grep -c "$TAGR1 ready · delivered by the manager: the first round is wanted alone" "$R/.claude/autorun-inbox.md")" 1
expect_eq "lane deliver: lane.delivered names the lane.held, and a lane.ready with the tag follows" \
  "$(python3 -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
held = [r for r in rows if r["kind"] == "lane.held"][-1]
done = [r for r in rows if r["kind"] == "lane.delivered"][-1]
ready = rows[rows.index(done) + 1]
print(done["delivery"]["held"] == held["id"], ready["kind"], ready["tag"] == sys.argv[2], ready["ready"]["deliveredBy"] == done["id"], ready["ready"]["delivery"], ready["ready"]["rid"])' "$REV" "$TAGR1")" \
  "True lane.ready True True manual r-1999999999-0011"
out=$(cd "$R" && env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_AGENT_ID -u ROTATION_AGENT_FAMILY ROTATION_LANE=r CODEX_THREAD_ID=rmgr bash "$KP/bin/lane_return.sh" deliver "$TAGR1" --basis again 2>&1); rc=$?
expect_eq "lane deliver again: exit 0, nothing written" "$rc:$(grep -c '"kind":"lane.delivered"' "$REV")" "0:1"
out=$(cd "$R" && bash .claude/rotation/lane_merge.sh "$TAGR1" 2>&1); rc=$?
expect_eq "lane deliver: the tag can be merged now" "$rc" 0

# a revise that drops the delivery line delivers every round again
ronce '{"kind":"bundle.revise","bundleProtocol":2,"bundle":{"id":"goal","sha256":"v-each","expect":"done","rounds":4,"basis":"b","text":"t"}}'
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0013","rplan":{"bundle":"goal","n":3}}'
out=$(rclose r-1999999999-0014); rc=$?
expect_has "revised without delivery: LANE READY" "$rc:$(printf '%s\n' "$out" | tail -1)" "^0:LANE READY lane/r/r-1999999999-0013 "
# with the mode unset an on-met bundle delivers every round
ronce '{"kind":"bundle.revise","bundleProtocol":2,"bundle":{"id":"goal","sha256":"v-on-met-2","expect":"done","rounds":4,"basis":"b","text":"t","delivery":"on-met"}}'
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0014","rplan":{"bundle":"goal","n":4}}'
printf 'ROTATION_BUNDLE_MODE=\n' >> "$R/.claude/rotation-lanes/r/rotation.conf"
out=$(rclose r-1999999999-0015); rc=$?
expect_has "mode unset: an on-met bundle still closes with LANE READY" "$rc:$(printf '%s\n' "$out" | tail -1)" "^0:LANE READY lane/r/r-1999999999-0014 "
# lane.held that cannot be written: the close fails and takes its tag back, so no tag is left with neither a
# lane.held nor a lane.ready (lane_merge would read such a tag as delivered)
printf 'ROTATION_BUNDLE_MODE=observe\n' >> "$R/.claude/rotation-lanes/r/rotation.conf"
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0015","rplan":{"bundle":"goal","n":5}}'
echo 5 > "$RW/r5.txt"; grw add -A; grw commit -q -m "feat: lane r five"
held_before=$(grep -c '"kind":"lane.held"' "$REV")
out=$(cd "$RW" && STUB_NEXT=r-1999999999-0016 STUB_BREAK_LOG="$REV" bash .claude/rotation-lanes/r/lane_close.sh 2>&1); rc=$?
rmdir "$REV" && mv "$REV.kept" "$REV"
expect_eq "held not written: exit 1" "$rc" 1
expect_not "held not written: no LANE HELD" "$out" "LANE HELD"
expect_has "held not written: says so" "$out" "^lane_close: could not record lane.held for lane/r/r-1999999999-0015"
expect_eq "held not written: the tag is taken back, no lane.held, no lane.ready" \
  "$(gr tag -l lane/r/r-1999999999-0015):$(grep -c '"kind":"lane.held"' "$REV"):$(grep -c '"tag":"lane/r/r-1999999999-0015"' "$REV")" ":$held_before:0"
# the page's delivery line reaches the close through hardev bundle revise, not only through a written event:
# from an each-round version, a revise of the page with the line holds the next close
ronce '{"kind":"bundle.revise","bundleProtocol":2,"bundle":{"id":"goal","sha256":"v-each-2","expect":"done","rounds":9,"basis":"b","text":"t"}}'
mkdir -p "$R/.claude/bundles/r/goal"
printf 'goal: Reach the goal\npredicate: echo pending\nexpect: done\nbaseline: open\nrounds: 9\ndelivery: on-met\n' \
  > "$R/.claude/bundles/r/goal/bundle.md"
# (the stubbed kernel has no hardev; bundle.sh is what `hardev --lane r bundle revise` runs)
out=$(cd "$R" && env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_AGENT_ID -u ROTATION_AGENT_FAMILY ROTATION_LANE=r CODEX_THREAD_ID=rmgr \
  bash "$KP/bin/bundle.sh" revise goal --basis 'deliver when met' 2>&1); rc=$?
expect_eq "page revise: exit 0" "$rc" 0
expect_eq "page revise: bundle.revise carries delivery on-met" \
  "$(grep '"kind":"bundle.revise"' "$REV" | tail -1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["bundle"].get("delivery"))')" on-met
ronce '{"kind":"rplan.start","rotationId":"r-1999999999-0016","rplan":{"bundle":"goal","n":6}}'
echo 6 > "$RW/r6.txt"; grw add -A; grw commit -q -m "feat: lane r six"
out=$(rclose r-1999999999-0017); rc=$?
expect_has "page revise: the next close is LANE HELD" "$rc:$(printf '%s\n' "$out" | tail -1)" "^0:LANE HELD lane/r/r-1999999999-0016 "

# ── --all: each lane from the caller's environment, not the previous lane's ──
# project.sh in the template's style (`${ROTATION_STAMP_DIR:-…}`) keeps an inherited value, so a lane run after
# another must not see what that lane exported
E="$TMP/envrepo"; mkdir -p "$E"
git -C "$E" init -q -b develop && git -C "$E" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
(cd "$E" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" >/dev/null 2>&1)
(cd "$E" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --lane b >/dev/null 2>&1)
mkdir -p "$E/stamps-main" "$E/stamps-b"
printf 'export ROTATION_STAMP_DIR="${ROTATION_STAMP_DIR:-$PROJECT_DIR/stamps-main}"\n' > "$E/.claude/rotation/project.sh"
printf 'export ROTATION_STAMP_DIR="${ROTATION_STAMP_DIR:-$PROJECT_DIR/stamps-b}"\n' > "$E/.claude/rotation-lanes/b/project.sh"
stamp_dirs() { printf '%s\n' "$1" | awk '/^== lane /{l=$3} /^(PASS|FAIL) stamp\.dir /{print l "=" $NF}' | sed "s|$E/||" | tr '\n' ' '; }
out=$(cd "$E" && bash .claude/rotation/doctor.sh --all 2>&1)
expect_eq "doctor --all: each lane reads its own STAMP_DIR, not the lane before it" "$(stamp_dirs "$out")" "main=stamps-main b=stamps-b "
out=$(cd "$E" && bash .claude/rotation-lanes/b/doctor.sh --all 2>&1)
expect_eq "doctor --all through lane b's shim: the first lane does not get lane b's STAMP_DIR" "$(stamp_dirs "$out")" "main=stamps-main b=stamps-b "
out=$(cd "$E" && ROTATION_STAMP_DIR="$E/stamps-b" bash .claude/rotation/doctor.sh --all 2>&1)
expect_eq "doctor --all: a STAMP_DIR the caller exported still reaches every lane" "$(stamp_dirs "$out")" "main=stamps-b b=stamps-b "

# ── lanes.sh: a scene larger than the arguments of a command may be ──
python3 -c 'import json; print(json.dumps({"kind": "agent.start", "ts": 1, "at": "x", "rotationId": None, "agent": {"name": "big", "role": "rotation", "id": "a-big", "task": "x" * 3000000}}))' \
  >> "$E/.claude/rotation-state/events.jsonl"
out=$(cd "$E" && bash .claude/rotation/lanes.sh --json 2>&1); rc=$?
expect_eq "lanes.sh: a lane with a 3 MB event is read, its executor counted" \
  "$rc $(printf '%s' "$out" | python3 -c 'import json,sys; print([a["name"] for r in json.load(sys.stdin) if r["lane"] == "main" for a in r["executors"] or []])' 2>&1 | tail -1)" "0 ['big']"

echo "lanes_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
