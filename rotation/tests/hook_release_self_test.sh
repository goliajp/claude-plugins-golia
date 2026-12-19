#!/usr/bin/env bash
#
# rotation kernel — the hooks run the release's copy (hook_release.sh) when kernel.path names a release.
#
# A throwaway project whose kernel.path names a release pointer, and releases whose bin/ holds stub hooks that
# write what they received (arguments, the marker, stdin) to a file. The four real hook scripts are run from this
# kernel's bin/:
#   a release holding the script      → the release's stub runs, with the arguments, ROTATION_HOOK_REEXEC=1 and
#                                       stdin byte for byte; from a subdirectory, a worktree kept inside the
#                                       repository, and with ROTATION_PROJECT_DIR
#   kernel.path not a release         → in place (the stub never runs)
#   a release without the script      → in place
#   ROTATION_HOOK_REEXEC already set  → in place
#   the release is the running dir    → no exec (realpath equal), also reached through the pointer symlink
#   a release whose hook sources hook_release.sh again → runs once, no second exec
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
trap 'chmod -R u+w "${TMP:?}"; rm -rf "${TMP:?}"' EXIT
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }

HOOKS="stop_hook session_start_hook dispatch_hook subagent_stop_hook"
REPO="$TMP/repo"; STATE="$TMP/state"; OUT="$TMP/out"
mkdir -p "$REPO/.claude/rotation" "$REPO/sub" "$REPO/.tmp/worktrees/w1/deep" "$STATE" "$OUT"
git -C "$REPO" init -q -b develop
KP="$REPO/.claude/rotation/kernel.path"

# a release directory: .rotation-release and a stub per named hook that records what it received
make_release() {
  local d=$1 h; shift
  mkdir -p "$d/bin"
  printf 'version=9.9.9\ncommit=0123456789abcdef\n' > "$d/.rotation-release"
  for h in "$@"; do
    cat > "$d/bin/$h.sh" <<EOF
#!/usr/bin/env bash
cat > "$OUT/$h.stdin"
printf '%s\n' "\$@" > "$OUT/$h.args"
printf '%s\n' "\${ROTATION_HOOK_REEXEC:-}" > "$OUT/$h.marker"
printf '%s\n' "\$0" > "$OUT/$h.self"
EOF
  done
}
# run a kernel hook as Claude Code does: in a cwd, with a payload on stdin
run_hook() {
  local cwd=$1 h=$2; shift 2
  ( cd "$cwd" && env -u ROTATION_HOOK_REEXEC ROTATION_STATE_DIR="$STATE" ROTATION_CONF=/dev/null ROTATION_PROJECT_SH=/dev/null \
      CLAUDE_PLUGIN_ROOT="$(dirname "$KBIN")" "$@" bash "$KBIN/$h.sh" a1 'b 2' < "$TMP/payload" )
}
reset_out() { rm -f "${OUT:?}"/*; }

# a payload with what a careless pass-through would damage: newlines, quotes, backslashes, utf-8, no final newline
printf '{"session_id":"s1","source":"startup",\n "tool_input":{"prompt":"say \\"hi\\"\\n\\t$HOME `x` 日本語"}}' > "$TMP/payload"

# ── a release holding every hook: the release runs ──
make_release "$TMP/khome/releases/9.9.9" $HOOKS
ln -s releases/9.9.9 "$TMP/khome/current"
echo "$TMP/khome/current" > "$KP"
for h in $HOOKS; do
  reset_out
  run_hook "$REPO/sub" "$h"; rc=$?
  expect_eq "$h: exit 0 from the release" "$rc" 0
  expect_eq "$h: the release's script ran" "$(cat "$OUT/$h.self" 2>/dev/null)" "$TMP/khome/current/bin/$h.sh"
  expect_eq "$h: arguments passed" "$(tr '\n' '|' 2>/dev/null < "$OUT/$h.args")" "a1|b 2|"
  expect_eq "$h: ROTATION_HOOK_REEXEC=1 in the release's run" "$(cat "$OUT/$h.marker" 2>/dev/null)" 1
  cmp -s "$TMP/payload" "$OUT/$h.stdin" && ok "$h: stdin passed byte for byte" || bad "$h: stdin passed byte for byte" "$(cat "$OUT/$h.stdin" 2>/dev/null)"
done
cp "$TMP/payload" "$TMP/payload.original"
printf '\n\n' >> "$TMP/payload"
reset_out
run_hook "$REPO/sub" dispatch_hook
cmp -s "$TMP/payload" "$OUT/dispatch_hook.stdin" &&
  ok "dispatch_hook: trailing newlines passed byte for byte" ||
  bad "dispatch_hook: trailing newlines passed byte for byte"
mv "$TMP/payload.original" "$TMP/payload"
reset_out
run_hook "$REPO/.tmp/worktrees/w1/deep" dispatch_hook
expect_eq "from a worktree kept inside the repository: the main tree's kernel.path" "$(cat "$OUT/dispatch_hook.self" 2>/dev/null)" "$TMP/khome/current/bin/dispatch_hook.sh"
reset_out
run_hook "$TMP" stop_hook ROTATION_PROJECT_DIR="$REPO"
expect_eq "ROTATION_PROJECT_DIR names the project: its kernel.path" "$(cat "$OUT/stop_hook.self" 2>/dev/null)" "$TMP/khome/current/bin/stop_hook.sh"
reset_out
run_hook "$TMP" stop_hook
expect_eq "a cwd outside any project: in place" "$(ls "$OUT")" ""

# ── ROTATION_HOOK_REEXEC already set: in place ──
reset_out
( cd "$REPO/sub" && ROTATION_HOOK_REEXEC=1 ROTATION_STATE_DIR="$STATE" ROTATION_CONF=/dev/null ROTATION_PROJECT_SH=/dev/null bash "$KBIN/stop_hook.sh" < "$TMP/payload" ); rc=$?
expect_eq "marker set: exit 0" "$rc" 0
expect_eq "marker set: in place, the release never runs" "$(ls "$OUT")" ""

# ── kernel.path not a release: in place ──
make_release "$TMP/plain" $HOOKS
rm "$TMP/plain/.rotation-release"
for h in $HOOKS; do
  # an in-place session_start_hook rewrites kernel.path to the plugin root
  echo "$TMP/plain" > "$KP"
  reset_out
  run_hook "$REPO/sub" "$h"; rc=$?
  expect_eq "$h, kernel.path not a release: exit 0 in place" "$rc" 0
  expect_eq "$h, kernel.path not a release: the stub never runs" "$(ls "$OUT")" ""
done
rm -f "$KP"
reset_out
run_hook "$REPO/sub" stop_hook
expect_eq "no kernel.path: in place" "$(ls "$OUT")" ""

# ── a release without the script: in place ──
make_release "$TMP/partial" stop_hook
echo "$TMP/partial" > "$KP"
reset_out
run_hook "$REPO/sub" dispatch_hook; rc=$?
expect_eq "release without dispatch_hook.sh: exit 0 in place" "$rc" 0
expect_eq "release without dispatch_hook.sh: nothing from the release" "$(ls "$OUT")" ""

# ── the release is the running directory: no exec ──
# a copy of this kernel as the release, whose stop_hook sources the real hook_release.sh and then reports the marker
SELF="$TMP/self"
mkdir -p "$SELF/bin"
printf 'version=9.9.9\n' > "$SELF/.rotation-release"
cp "$KBIN/hook_release.sh" "$SELF/bin/"
cat > "$SELF/bin/stop_hook.sh" <<EOF
#!/usr/bin/env bash
SCRIPT_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
. "\$SCRIPT_DIR/hook_release.sh"
printf 'ran marker=[%s]\n' "\${ROTATION_HOOK_REEXEC:-}" >> "$OUT/self.log"
EOF
ln -s "$SELF" "$TMP/selfptr"
echo "$TMP/selfptr" > "$KP"
reset_out
( cd "$REPO/sub" && env -u ROTATION_HOOK_REEXEC bash "$SELF/bin/stop_hook.sh" < /dev/null )
expect_eq "release = running dir (through the pointer symlink): runs once, no exec" "$(cat "$OUT/self.log" 2>/dev/null)" "ran marker=[]"
reset_out
( cd "$REPO/sub" && env -u ROTATION_HOOK_REEXEC bash "$TMP/selfptr/bin/stop_hook.sh" < /dev/null )
expect_eq "started through the pointer path: runs once, no exec" "$(cat "$OUT/self.log" 2>/dev/null)" "ran marker=[]"
# from another directory into it: one exec, and the release's own hook_release.sh does not exec again
reset_out
OTHER="$TMP/other/bin"
mkdir -p "$OTHER"
cp "$KBIN/hook_release.sh" "$SELF/bin/stop_hook.sh" "$OTHER/"
( cd "$REPO/sub" && env -u ROTATION_HOOK_REEXEC bash "$OTHER/stop_hook.sh" < /dev/null )
expect_eq "from another directory: exactly one run, in the release, marked" "$(cat "$OUT/self.log" 2>/dev/null)" "ran marker=[1]"

echo
echo "hook_release_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
