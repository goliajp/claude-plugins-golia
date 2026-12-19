#!/usr/bin/env bash
#
# rotation kernel — bin/kernel_release.sh against a throwaway repository and kernel home.
#
# The repository carries a copy of this kernel (plugin.json and lib.sh set, a file naming the version) under four
# release tags and one tag whose version fields disagree. The kernel home is a temporary directory
# (ROTATION_KERNEL_HOME), so nothing under the real ~/.local/share is touched:
#   install     extracts the tag to releases/<v> (read-only, .rotation-release names version and commit),
#               switches current in one rename; refuses a missing tag and a tag whose versions disagree
#   rollback    back to the release the last switch replaced, or to a named kept one
#   prune       keeps staged releases and the PATH launcher as well as recent switch history
#   migrate     --dry-run prints `<project>: <old> → <new> · <verdict>` and writes nothing; a real run
#               rewrites kernel.path to the pointer; a project with a running executor and other code is
#               refused unless --force; a project without kernel.path is skipped
#
# exit: 0 every case passed · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
ROOT="$(cd "$KBIN/.." && pwd)"
TMP=$(mktemp -d)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
expect_not() { if printf '%s\n' "$2" | grep -qE -- "$3"; then bad "$1 (unwanted /$3/)" "$2"; else ok "$1"; fi; }

export ROTATION_KERNEL_HOME="$TMP/khome"
KR() { bash "$KBIN/kernel_release.sh" "$@"; }
SRC="$TMP/src"
g() { git -C "$SRC" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
mkdir -p "$SRC"
cp -R "$ROOT" "$SRC/rotation"
printf "__pycache__/\n.DS_Store\n" > "$SRC/.gitignore"
g init -q -b develop
# release <version> [<lib.sh version>]: commit this kernel at that version and tag it
release() {
  printf '{"name": "rotation", "version": "%s"}\n' "$1" > "$SRC/rotation/.claude-plugin/plugin.json"
  sed -i.bak -E "s/^ROTATION_KERNEL_VERSION=\"[^\"]*\"$/ROTATION_KERNEL_VERSION=\"${2:-$1}\"/" "$SRC/rotation/bin/lib.sh"
  rm "$SRC/rotation/bin/lib.sh.bak"
  printf '%s\n' "$1" > "$SRC/rotation/bin/which"
  g add -A
  g commit -q -m "chore: release $1"
  g tag "rotation--v$1"
}
release 1.0.0
release 1.0.1
release 1.0.2
release 1.0.3
release 1.0.4
release 1.0.9 1.0.8
cur() { readlink "$ROTATION_KERNEL_HOME/current"; }

# ── install ────────────────────────────────────────────────────────────
out=$(KR install 1.0.0 --repo "$SRC" 2>&1); rc=$?
expect_eq "install 1.0.0: exit 0" "$rc" 0
expect_eq "install: current → releases/1.0.0, a relative symlink" "$(cur)" "releases/1.0.0"
expect_eq "install: the tag's files are in the release" "$(cat "$ROTATION_KERNEL_HOME/current/bin/which")" "1.0.0"
expect_has "install: .rotation-release names the version and the tag's commit" "$(cat "$ROTATION_KERNEL_HOME/releases/1.0.0/.rotation-release")" \
  "^commit=$(g rev-parse 'rotation--v1.0.0^{commit}')$"
writable=$(python3 - "$ROTATION_KERNEL_HOME/releases/1.0.0" <<'PYTHON'
from pathlib import Path
import sys

release = Path(sys.argv[1])
for path in [release, *release.rglob("*")]:
    if path.lstat().st_mode & 0o222:
        print(path)
PYTHON
) || exit 1
expect_eq "install: the release tree has no write bits" "$writable" ""
expect_has "install: history records it" "$(cat "$ROTATION_KERNEL_HOME/history.tsv")" $'\tinstall\t1\\.0\\.0\t-$'
out=$(KR install 1.0.0 --repo "$SRC" 2>&1); rc=$?
expect_eq "install of the same version again: exit 0, not re-extracted" "$rc:$(printf '%s\n' "$out" | head -1)" "0:release 1.0.0 already extracted ($(g rev-parse 'rotation--v1.0.0^{commit}'))"
out=$(KR install 1.0.7 --repo "$SRC" 2>&1); rc=$?
expect_eq "install of a missing tag: exit 1" "$rc" 1
expect_has "…naming the tag" "$out" 'no tag rotation--v1\.0\.7'
out=$(KR install 1.0.9 --repo "$SRC" 2>&1); rc=$?
expect_eq "install of a tag whose lib.sh disagrees: exit 1" "$rc" 1
expect_has "…naming both versions" "$out" 'plugin\.json 1\.0\.9 and lib\.sh 1\.0\.8'
expect_eq "…and nothing extracted, current unchanged" "$([ -e "$ROTATION_KERNEL_HOME/releases/1.0.9" ] && echo made || echo none):$(cur)" "none:releases/1.0.0"
out=$(KR install 1.0 --repo "$SRC" 2>&1); rc=$?
expect_eq "install with a malformed version: usage (exit 2)" "$rc" 2

# ── switch and rollback ────────────────────────────────────────────────
out=$(KR install 1.0.1 --repo "$SRC" 2>&1); rc=$?
expect_eq "install 1.0.1: current → 1.0.1" "$rc:$(cur)" "0:releases/1.0.1"
expect_eq "…the old release is kept" "$(cat "$ROTATION_KERNEL_HOME/releases/1.0.0/bin/which")" "1.0.0"
out=$(KR rollback 2>&1); rc=$?
expect_eq "rollback: exit 0, current back to 1.0.0" "$rc:$(cur)" "0:releases/1.0.0"
expect_eq "rollback: the code read through the pointer is the previous release's" "$(cat "$ROTATION_KERNEL_HOME/current/bin/which")" "1.0.0"
expect_has "rollback: history records it with what it replaced" "$(tail -1 "$ROTATION_KERNEL_HOME/history.tsv")" $'\trollback\t1\\.0\\.0\t1\\.0\\.1$'
out=$(KR rollback 1.0.0 2>&1); rc=$?
expect_eq "rollback to the current release: exit 1" "$rc" 1
out=$(KR switch 1.0.1 2>&1); rc=$?
expect_eq "switch 1.0.1: exit 0" "$rc:$(cur)" "0:releases/1.0.1"
out=$(KR install 1.0.2 --repo "$SRC" --no-switch 2>&1); rc=$?
expect_eq "install --no-switch: extracted, current unchanged" "$rc:$([ -f "$ROTATION_KERNEL_HOME/releases/1.0.2/.rotation-release" ] && echo yes):$(cur)" "0:yes:releases/1.0.1"
out=$(KR switch 1.0.2 2>&1); rc=$?
expect_eq "switch to the --no-switch release" "$rc:$(cur)" "0:releases/1.0.2"
expect_eq "three releases so far, all kept" "$(ls "$ROTATION_KERNEL_HOME/releases" | tr '\n' ' ')" "1.0.0 1.0.1 1.0.2 "
expect_eq "no temporary link or extract directory left" "$( (ls -A "$ROTATION_KERNEL_HOME"; ls -A "$ROTATION_KERNEL_HOME/releases") | grep -c '\.tmp\.\|^\.extract')" 0

# ── prune: current and the last two switched away from ─────────────────
out=$(KR install 1.0.3 --repo "$SRC" 2>&1); rc=$?
expect_eq "install 1.0.3: exit 0" "$rc:$(cur)" "0:releases/1.0.3"
expect_eq "prune: 1.0.3 (current), 1.0.2 and 1.0.1 kept, 1.0.0 removed" "$(ls "$ROTATION_KERNEL_HOME/releases" | tr '\n' ' ')" "1.0.1 1.0.2 1.0.3 "
expect_has "…and says so" "$out" '^removed release 1\.0\.0 '
out=$(KR rollback 1.0.0 2>&1); rc=$?
expect_eq "rollback to a pruned release: exit 1, current unchanged" "$rc:$(cur)" "1:releases/1.0.3"
out=$(KR rollback 2>&1); rc=$?
expect_eq "rollback after the prune: back to 1.0.2" "$rc:$(cur)" "0:releases/1.0.2"
out=$(KR status 2>&1); rc=$?
expect_has "status: current" "$out" '^current: 1\.0\.2$'
expect_eq "status: the kept releases" "$(printf '%s\n' "$out" | grep -c '^release ')" 3

# ── migrate ────────────────────────────────────────────────────────────
PTR="$ROTATION_KERNEL_HOME/current"
# a kernel working tree on a branch, the way projects pointed at the repository's checkout
WT="$TMP/checkout"
git clone -q "$SRC" "$WT"
# three projects wired with init.sh (kernel.path → the checkout), one already on the pointer, one not wired
for p in pa pb pc pd; do
  mkdir -p "$TMP/$p"
  git -C "$TMP/$p" init -q
  git -C "$TMP/$p" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
  (cd "$TMP/$p" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" >/dev/null 2>&1)
  echo "$WT/rotation" > "$TMP/$p/.claude/rotation/kernel.path"
done
echo "$PTR" > "$TMP/pc/.claude/rotation/kernel.path"
mkdir -p "$TMP/pe"
# pd has a rotation executor running
(cd "$TMP/pd" && ROTATION_AGENT_ID=ag-d1 CLAUDE_CODE_SESSION_ID=s bash .claude/rotation/agent_log.sh start pd-01 rotation opus "first" >/dev/null 2>&1)
before=$(cat "$TMP"/p[abcd]/.claude/rotation/kernel.path)
out=$(KR migrate --dry-run "$TMP/pa" "$TMP/pb/" "$TMP/pc" "$TMP/pd" "$TMP/pe" 2>&1); rc=$?
expect_eq "migrate --dry-run: exit 1 (pd refused)" "$rc" 1
expect_eq "…one line per project" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 5
expect_eq "…pa: old → new, no executor, not written" "$(printf '%s\n' "$out" | grep "^$TMP/pa:")" \
  "$TMP/pa: $WT/rotation → $PTR · ok: no rotation executor running · dry run, not written"
expect_has "…pb given with a trailing slash: the same" "$(printf '%s\n' "$out" | grep "^$TMP/pb:")" "· dry run, not written$"
expect_eq "…pc: already the pointer" "$(printf '%s\n' "$out" | grep "^$TMP/pc:")" "$TMP/pc: $PTR → $PTR · unchanged (already the pointer)"
expect_has "…pd: refused, naming the executor and the differing file count" "$(printf '%s\n' "$out" | grep "^$TMP/pd:")" \
  "^$TMP/pd: $WT/rotation → $PTR · refused: executor running \\(main:pd-01\\) and the code differs \\([0-9]+ files\\)"
expect_has "…pe: skipped, not wired" "$(printf '%s\n' "$out" | grep "^$TMP/pe:")" '· skipped \(not wired\)$'
expect_eq "…and no kernel.path changed" "$(cat "$TMP"/p[abcd]/.claude/rotation/kernel.path)" "$before"
out=$(KR migrate "$TMP/pa" "$TMP/pb" 2>&1); rc=$?
expect_eq "migrate: exit 0" "$rc" 0
expect_eq "migrate: pa and pb now hold the pointer" "$(cat "$TMP/pa/.claude/rotation/kernel.path" "$TMP/pb/.claude/rotation/kernel.path" | tr '\n' ' ')" "$PTR $PTR "
expect_has "…and say written" "$out" "^$TMP/pa: $WT/rotation → $PTR · ok: no rotation executor running · written$"
expect_eq "migrate: no temporary file left" "$(ls -A "$TMP/pa/.claude/rotation" | grep -c '\.tmp')" 0
out=$(cd "$TMP/pa" && bash .claude/rotation/doctor.sh 2>&1)
expect_has "a migrated project's shims run the release (doctor PASS names it)" "$out" "^PASS kernel\\.path $PTR → release 1\\.0\\.2 "
out=$(KR migrate "$TMP/pd" 2>&1); rc=$?
expect_eq "migrate pd without --force: refused (exit 1), kernel.path unchanged" "$rc:$(cat "$TMP/pd/.claude/rotation/kernel.path")" "1:$WT/rotation"
out=$(KR migrate --force "$TMP/pd" 2>&1); rc=$?
expect_eq "migrate --force pd: written" "$rc:$(cat "$TMP/pd/.claude/rotation/kernel.path")" "0:$PTR"
expect_has "…and says forced" "$out" '· forced: executor running \(main:pd-01\), code differs'
# an executor running where the old path holds the release's own code is no reason to refuse
mkdir -p "$TMP/same"
cp -R "$ROTATION_KERNEL_HOME/current/" "$TMP/same/rotation"
chmod -R u+w "$TMP/same"
rm "$TMP/same/rotation/.rotation-release"
mkdir -p "$TMP/pf"
git -C "$TMP/pf" init -q
git -C "$TMP/pf" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
(cd "$TMP/pf" && CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" >/dev/null 2>&1)
(cd "$TMP/pf" && ROTATION_AGENT_ID=ag-f1 CLAUDE_CODE_SESSION_ID=s bash .claude/rotation/agent_log.sh start pf-01 rotation opus "first" >/dev/null 2>&1)
echo "$TMP/same/rotation" > "$TMP/pf/.claude/rotation/kernel.path"
out=$(KR migrate --dry-run "$TMP/pf" 2>&1); rc=$?
expect_eq "migrate --dry-run, executor running, the same code at both paths: ok" "$rc:$out" \
  "0:$TMP/pf: $TMP/same/rotation → $PTR · ok: executor running (main:pf-01), the same code at both paths · dry run, not written"
out=$(KR migrate --dry-run 2>&1); rc=$?
expect_eq "migrate with no project: usage (exit 2)" "$rc" 2
out=$(ROTATION_KERNEL_HOME="$TMP/empty" bash "$KBIN/kernel_release.sh" migrate --dry-run "$TMP/pa" 2>&1); rc=$?
expect_eq "migrate with no current release: exit 1" "$rc" 1

# Use a separate kernel home and launcher link for the staged-release case.
saved_home=$HOME
saved_kernel_home=$ROTATION_KERNEL_HOME
export HOME="$TMP/retention-home"
export ROTATION_KERNEL_HOME="$TMP/retention-kernel"
mkdir -p "$HOME/.local/bin"
worker_backend subagent
KR install 1.0.4 --repo "$SRC" --no-switch >/dev/null
KR install 1.0.0 --repo "$SRC" >/dev/null
ln -s ../../../retention-kernel/releases/1.0.0/bin/hardev "$HOME/.local/bin/hardev"
for v in 1.0.1 1.0.2 1.0.3; do KR install "$v" --repo "$SRC" >/dev/null; done
expect_eq "prune keeps a staged release across later switches" "$(cat "$ROTATION_KERNEL_HOME/releases/1.0.4/bin/which")" 1.0.4
expect_eq "prune keeps the release providing a relative PATH link" "$([ -x "$HOME/.local/bin/hardev" ] && echo kept)" kept
unlink "$HOME/.local/bin/hardev"
KR switch 1.0.2 >/dev/null
expect_eq "an old historical launcher is prunable after unlinking it" "$([ -d "$ROTATION_KERNEL_HOME/releases/1.0.0" ] && echo kept || echo pruned)" pruned
export HOME="$saved_home" ROTATION_KERNEL_HOME="$saved_kernel_home"

echo "kernel_release_self_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
