#!/usr/bin/env bash
#
# rotation kernel — the version-control adapter (vcs.sh) and the alt backend.
#
# The kernel runs `"$ROTATION_VCS_BIN" -C <dir> <git arguments>` for both
# backends, alt taking git's arguments and printing git's output. Three parts:
#   1  detection: the nearest .git or .alt from a directory up, git when both
#      are at one level and when neither is found; ROTATION_VCS overrides it
#   2  the core flows (HEAD, the TRIG-1 commit count, the round measures,
#      trig_gate incl. TRIG-12's upstream range, check INV-2, the doctor's tree check, init) run once on git
#      and once with ROTATION_VCS=alt and an `alt` that is git underneath:
#      every answer must be the same, and in the alt run no call may reach
#      `git` directly (a `git` first on PATH records any that do)
#   3  the same flows against a real alt repository with the installed alt (TRIG-12 on a repository imported
#      with its origin's tracking branch), and a lane in an alt workspace
#      (lane_enter's shared-directory link leaves the workspace clean, lane_close writes the main tree's
#      inbox with the lane's commit count on a first round);
#      skipped, naming what is missing, while alt lacks a form the kernel uses;
#      and `branch -d` / `-D` (how a landed worker's branch is removed) on real git and the installed alt with the
#      same answers: -d refuses an unmerged branch (exit 1, branch kept), -D deletes it, -d deletes a merged one
#
# exit: 0 every case passed (skips included) · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP=$(mktemp -d)
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
printf '[user]\n\tname = t\n\temail = t@t\n' > "$HOME/.gitconfig"  # the installed alt commits under it
cleanup() { chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
export ALT_NO_DAEMON=1  # an altd started for a fixture would outlive its deleted repository
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
skip=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
expect_has() { if printf '%s\n' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
REALGIT=$(command -v git)

# ── 1 detection ─────────────────────────────────────────────────────────
detect() { (. "$KBIN/vcs.sh"; rotation_vcs_detect "$1"); }
D="$TMP/detect"
mkdir -p "$D/g/.git" "$D/a/.alt" "$D/af" "$D/both/.git" "$D/both/.alt" "$D/outer/.git" "$D/outer/inner/.alt" "$D/outer/plain/deep" "$D/none"
: > "$D/af/.alt"
expect_eq "a .git directory is git" "$(detect "$D/g")" git
expect_eq "an .alt directory is alt" "$(detect "$D/a")" alt
expect_eq "an .alt file (a workspace) is alt" "$(detect "$D/af")" alt
expect_eq ".git and .alt at one level: git" "$(detect "$D/both")" git
expect_eq "the nearest wins: .alt under a .git tree" "$(detect "$D/outer/inner")" alt
expect_eq "a subdirectory finds the level above" "$(detect "$D/outer/plain/deep")" git
# $TMP sits under a system temporary directory with no repository above it
expect_eq "no repository at all: git, which fails as before" "$(detect "$D/none")" git
sel() { (. "$KBIN/vcs.sh"; rotation_vcs_select "$@" && printf '%s %s\n' "$ROTATION_VCS_KIND" "$ROTATION_VCS_BIN"); }
expect_eq "select on a git tree" "$(sel "$D/g")" "git git"
expect_eq "select on an alt tree" "$(sel "$D/a")" "alt alt"
expect_eq "the override names alt on a git tree" "$(sel "$D/g" alt)" "alt alt"
expect_eq "the override names git on an alt tree" "$(sel "$D/a" git)" "git git"
expect_eq "ROTATION_ALT_BIN is the alt command" "$(ROTATION_ALT_BIN=/opt/x/alt sel "$D/a")" "alt /opt/x/alt"
(. "$KBIN/vcs.sh"; rotation_vcs_select "$D/g" svn) 2>/dev/null
expect_eq "an unknown backend is refused" "$?" 2

# a daemon socket path past sun_path runs alt without the daemon
nod() { (unset ALT_NO_DAEMON; . "$KBIN/vcs.sh"; rotation_vcs_select "$1" alt; printf '%s' "${ALT_NO_DAEMON:-unset}"); }
DEEP="$D/$(printf 'd%.0s' $(seq 1 110))"; mkdir -p "$DEEP/.alt" "$D/shortalt/.alt" "$D/deepws"
printf '%s\nws\n' "$DEEP" > "$D/deepws/.alt"
expect_eq "alt: deep socket path sets ALT_NO_DAEMON" "$(nod "$DEEP")" 1
expect_eq "alt: short socket path leaves the daemon on" "$(nod "$D/shortalt")" unset
expect_eq "alt: workspace of a deep repo sets ALT_NO_DAEMON" "$(nod "$D/deepws")" 1
# the guard called with `.` (lib.sh does so without ROTATION_PROJECT_DIR) from below the .alt: 10 s at most
guard() {
  python3 - "$KBIN/vcs.sh" "$1" <<'PY'
import subprocess
import sys

script = '. "$1"; unset ALT_NO_DAEMON; rotation_alt_socket_guard .; printf "%s" "${ALT_NO_DAEMON:-unset}"'
try:
    done = subprocess.run(["bash", "-c", script, "_", sys.argv[1]], cwd=sys.argv[2], capture_output=True, text=True,
                          timeout=10)
    print(done.stdout)
except subprocess.TimeoutExpired:
    print("TIMEOUT after 10 s")
PY
}
mkdir -p "$D/a/sub" "$D/deepws/sub" "$DEEP/sub"
expect_eq "G: '.' in a subdirectory of an alt repository returns" "$(guard "$D/a/sub")" unset
expect_eq "G: '.' in a deep alt repository's subdirectory sets ALT_NO_DAEMON" "$(guard "$DEEP/sub")" 1
expect_eq "G: '.' in a workspace (.alt file) sets ALT_NO_DAEMON" "$(guard "$D/deepws")" 1
expect_eq "G: '.' in a workspace's subdirectory sets ALT_NO_DAEMON" "$(guard "$D/deepws/sub")" 1

# ── 2 git, and alt speaking git ─────────────────────────────────────────
# an `alt` that is git underneath, logging its calls; a `git` first on PATH that logs every direct call
mkdir -p "$TMP/pathbin"
printf '#!/bin/sh\necho "$*" >> "%s/shim.log"\nexec "%s" "$@"\n' "$TMP" "$REALGIT" > "$TMP/alt-shim"
printf '#!/bin/sh\necho "$*" >> "%s/direct.log"\nexec "%s" "$@"\n' "$TMP" "$REALGIT" > "$TMP/pathbin/git"
chmod +x "$TMP/alt-shim" "$TMP/pathbin/git"

REPO="$TMP/repo"
mkdir -p "$REPO/.claude" "$TMP/state" "$TMP/stamps"
g() { "$REALGIT" -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf '.claude/\nscratch\n' > "$REPO/.gitignore"
g add .gitignore && g commit -q -m 'chore: seed'
C1=$(g rev-parse --short HEAD)
for i in 2 3 4 5; do echo "$i" > "$REPO/f$i"; g add "f$i"; g commit -q -m "feat: change $i"; done
echo x > "$REPO/fx"; g add fx; g commit -q -m $'feat: by a worker\n\nAgent-Origin: w1'
g switch -q -c side
for i in 1 2; do echo "$i" > "$REPO/s$i"; g add "s$i"; g commit -q -m "feat: side $i"; done
g switch -q develop
g merge -q --no-ff -m 'merge: side into develop' side
echo 6 > "$REPO/f6"; g add f6; g commit -q -m 'feat: change 6'
C6=$(g rev-parse --short HEAD)
# the first-parent line after C1: c2..c5, the worker's commit, the merge, c6; the worker's is not counted
WANT_COMMITS=6
printf '{"rotationId":"r-vcs-1","at":"x","ts":%s,"project":"repo","trigger":"self","prevHead":"%s"}\n' \
  "$(( $(date +%s) - 3600 ))" "$C1" > "$TMP/rot.jsonl"
printf '%s\n' '## rotate-trigger' '' 'axis: A' "closed: $C6 change 6" 'gate: 10/0/0' 'reason: a' > "$TMP/handoff.md"
printf '{"tool":"sweep","headSha":"%s","verdict":"ok"}\n' "$(g rev-parse HEAD)" > "$TMP/stamps/sweep-latest.json"
mk_conf() {  # mk_conf <name> [extra lines…]
  local n=$1; shift
  printf '%s\n' ROTATION_CONF_KERNEL=1 ROTATION_TRIG1_MIN_COMMITS=3 ROTATION_TRIG1_MIN_CLOSED=1 \
    ROTATION_TRIG2_MIN_WALL_SEC=60 ROTATION_TRIG2_MAX_WALL_SEC=99999 ROTATION_TRIG5_SAME_AXIS_MAX=8 \
    ROTATION_TRIG5_BENCH_MAX_AGE_DAYS=14 ROTATION_AXES=A,B ROTATION_STAMPS=sweep "$@" > "$TMP/conf.$n"
}
mk_conf git
mk_conf alt ROTATION_VCS=alt
mk_conf bad ROTATION_VCS=svn

kenv() {  # kenv <git|alt|bad> <command…>
  local mode=$1; shift
  env PATH="$TMP/pathbin:$PATH" ROTATION_ALT_BIN="$TMP/alt-shim" \
    ROTATION_PROJECT_DIR="$REPO" ROTATION_CONF="$TMP/conf.$mode" ROTATION_PROJECT_SH=/dev/null \
    ROTATION_STATE_DIR="$TMP/state" HARDEV_ROTATIONS_LOG="$TMP/rot.jsonl" HARDEV_EVENTS_LOG="$TMP/events.jsonl" \
    HARDEV_HANDOFF_FILE="$TMP/handoff.md" ROTATION_STAMP_DIR="$TMP/stamps" "$@"
}
probe_lib() {
  # shellcheck disable=SC2016
  kenv "$1" bash -c '. "$1/lib.sh"; echo "kind=$ROTATION_VCS_KIND"; echo "head=$(autorun_git_head)"
    echo "commits=$(autorun_commits_since_last_self)"; echo "measures=$(autorun_round_measures | cut -f2)"
    echo "error=$ROTATION_CONF_ERROR"' _ "$KBIN" 2>&1
}
gate_lines() { kenv "$1" bash "$KBIN/trig_gate.sh" 2>&1 | grep -E '^TRIG-(1|3|6) '; }
inv2() { kenv "$1" bash "$KBIN/check.sh" 2>&1 | grep -E '^INV-2 '; }
doctor_tree() { kenv "$1" bash "$KBIN/doctor.sh" 2>&1 | grep -E '^(PASS|FAIL) git(\.base)? '; }

: > "$TMP/direct.log"
lib_git=$(probe_lib git)
# the recorder itself works: the git run is seen there
expect_has "git: the direct-call recorder sees the git run" "$(cat "$TMP/direct.log")" 'rev-list --first-parent'
expect_has "git: the backend is git" "$lib_git" '^kind=git$'
expect_has "git: HEAD" "$lib_git" "^head=$C6\$"
expect_has "git: the TRIG-1 count leaves out the worker and the merged branch" "$lib_git" "^commits=$WANT_COMMITS\$"
gate_git=$(gate_lines git)
expect_has "git: TRIG-1 counts the session" "$gate_git" "^TRIG-1 PASS commits=$WANT_COMMITS "
expect_has "git: TRIG-3 finds the closed sha in the range" "$gate_git" '^TRIG-3 PASS '
inv2_git=$(inv2 git)
expect_has "git: INV-2 clean" "$inv2_git" '^INV-2 PASS tree clean'
doc_git=$(doctor_tree git)
expect_has "git: the doctor's tree check" "$doc_git" '^PASS git\.base develop'

: > "$TMP/direct.log"; : > "$TMP/shim.log"
lib_alt=$(probe_lib alt)
expect_has "alt: rotation.conf ROTATION_VCS=alt selects alt" "$lib_alt" '^kind=alt$'
expect_eq "alt: HEAD, the count and the round measures match git's" \
  "$(printf '%s\n' "$lib_alt" | grep -v '^kind=')" "$(printf '%s\n' "$lib_git" | grep -v '^kind=')"
expect_eq "alt: trig_gate TRIG-1/3/6 lines match git's" "$(gate_lines alt)" "$gate_git"
expect_eq "alt: INV-2 matches git's" "$(inv2 alt)" "$inv2_git"
expect_eq "alt: the doctor's tree check matches git's" "$(doctor_tree alt)" "$doc_git"
echo dirt > "$REPO/f2"
expect_eq "alt: a dirty tree fails INV-2 as on git" "$(inv2 alt)" "$(inv2 git)"
expect_has "alt: the dirty line" "$(inv2 alt)" '^INV-2 FAIL tree dirty: 1 entry'
g checkout -q -- f2
: > "$TMP/direct.log"; : > "$TMP/shim.log"
probe_lib alt >/dev/null; gate_lines alt >/dev/null; inv2 alt >/dev/null; doctor_tree alt >/dev/null
expect_eq "alt: no call reached git directly" "$(sort -u "$TMP/direct.log")" ""
expect_has "alt: the calls went through ROTATION_ALT_BIN with git's arguments" "$(cat "$TMP/shim.log")" \
  '^-C .*/repo rev-list --first-parent --invert-grep -E --grep=\^Agent-Origin: '
expect_has "a bad ROTATION_VCS is a conf error" "$(probe_lib bad)" "^error=ROTATION_VCS must be git or alt, got 'svn'"

# TRIG-12: develop's upstream at C1, so the worker's commit is unpushed
g update-ref refs/remotes/origin/develop "$C1"
g config remote.origin.url "$TMP/no-remote.git"
g config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
g config branch.develop.remote origin
g config branch.develop.merge refs/heads/develop
t12() { kenv "$1" bash "$KBIN/trig_gate.sh" 2>&1 | grep -E '^TRIG-12 '; }
t12_git=$(t12 git)
expect_has "git: TRIG-12 names the worker's commit in origin/develop..develop" "$t12_git" \
  '^TRIG-12 FAIL 1 commit\(s\) in origin/develop\.\.develop carry .* feat: by a worker'
: > "$TMP/direct.log"
expect_eq "alt: TRIG-12 matches git's" "$(t12 alt)" "$t12_git"
expect_eq "alt: TRIG-12 called no git directly" "$(sort -u "$TMP/direct.log")" ""
g config --unset branch.develop.remote
g config --unset branch.develop.merge
g config --remove-section remote.origin
g update-ref -d refs/remotes/origin/develop

# init.sh in an alt tree: `.alt` marks it, the shim keeps the history elsewhere
AT="$TMP/alt-tree"
mkdir -p "$AT/.alt"
"$REALGIT" init -q --separate-git-dir="$TMP/alt-tree.data" "$TMP/alt-tree.wt" && rm -f "$TMP/alt-tree.wt/.git" && rmdir "$TMP/alt-tree.wt"
printf '#!/bin/sh\nexec "%s" --git-dir="%s" --work-tree="%s" "$@"\n' "$REALGIT" "$TMP/alt-tree.data" "$AT" > "$TMP/alt-tree-shim"
chmod +x "$TMP/alt-tree-shim"
"$TMP/alt-tree-shim" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
: > "$TMP/direct.log"
out=$(cd "$AT" && env PATH="$TMP/pathbin:$PATH" ROTATION_ALT_BIN="$TMP/alt-tree-shim" CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" --shims none 2>&1)
expect_eq "init.sh accepts an alt tree" "$?" 0
expect_eq "init.sh writes kernel.path in the alt tree" "$(cat "$AT/.claude/rotation/kernel.path" 2>/dev/null)" "$ROOT"
expect_eq "init.sh on alt calls no git" "$(cat "$TMP/direct.log")" ""
out=$(cd "$D/none" && env PATH="$TMP/pathbin:$PATH" CLAUDE_PLUGIN_ROOT="$ROOT" bash "$KBIN/init.sh" 2>&1)
expect_eq "init.sh outside any repository still refuses" "$?" 1

# ── 3 the installed alt ─────────────────────────────────────────────────
ALT=$(command -v alt || true)
if [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP real alt: no alt on PATH"
else
  AR="$TMP/alt-real"
  mkdir -p "$AR"
  (cd "$AR" && "$ALT" init >/dev/null 2>&1 && echo a > a && "$ALT" add a >/dev/null 2>&1 && "$ALT" commit -m 'chore: seed' >/dev/null 2>&1)
  # every form the kernel sends, as `-C <dir> <git arguments>`
  missing=()
  try() { "$ALT" -C "$AR" "$@" >/dev/null 2>&1 || missing+=("$*"); }
  try rev-parse --show-toplevel
  try rev-parse --short HEAD
  try rev-parse --is-inside-work-tree
  try rev-parse --abbrev-ref HEAD
  try rev-parse --path-format=absolute --git-common-dir
  try symbolic-ref --short -q HEAD
  try status --porcelain
  try cat-file -e 'HEAD^{commit}'
  try log -1 --format=%ct HEAD
  try rev-list HEAD
  try rev-list --first-parent --invert-grep -E --grep=^Agent-Origin: HEAD
  try rev-list --first-parent --reverse --parents HEAD
  try rev-list --first-parent --invert-grep -E --grep=^Agent-Origin: --format=%ct HEAD
  try merge-base --is-ancestor HEAD HEAD
  try workspace list --porcelain
  if [ "${#missing[@]}" -gt 0 ]; then
    skip=$((skip + 1))
    echo "SKIP real alt ($("$ALT" --version 2>/dev/null)): waiting for alt to provide:"
    printf '       alt -C <dir> %s\n' ${missing[@]+"${missing[@]}"}
  else
    (cd "$AR" && for i in 2 3; do echo "$i" > "f$i"; "$ALT" add "f$i" >/dev/null 2>&1; "$ALT" commit -m "feat: change $i" >/dev/null 2>&1; done
     echo x > fx; "$ALT" add fx >/dev/null 2>&1; "$ALT" commit -m $'feat: by a worker\n\nAgent-Origin: w1' >/dev/null 2>&1
     echo 4 > f4; "$ALT" add f4 >/dev/null 2>&1; "$ALT" commit -m 'feat: change 4' >/dev/null 2>&1)
    first=$("$ALT" -C "$AR" rev-list HEAD | tail -1 | cut -c1-9)
    printf '{"rotationId":"r-vcs-2","at":"x","ts":%s,"project":"alt-real","trigger":"self","prevHead":"%s"}\n' \
      "$(( $(date +%s) - 3600 ))" "$first" > "$TMP/rot-real.jsonl"
    # shellcheck disable=SC2016
    real=$(env -u ROTATION_ALT_BIN ROTATION_PROJECT_DIR="$AR" ROTATION_CONF="$TMP/conf.git" ROTATION_PROJECT_SH=/dev/null \
      ROTATION_STATE_DIR="$TMP/state-real" HARDEV_ROTATIONS_LOG="$TMP/rot-real.jsonl" HARDEV_EVENTS_LOG="$TMP/events-real.jsonl" \
      bash -c '. "$1/lib.sh"; echo "kind=$ROTATION_VCS_KIND"; echo "commits=$(autorun_commits_since_last_self)"' _ "$KBIN" 2>&1)
    expect_has "real alt: detected from .alt" "$real" '^kind=alt$'
    expect_has "real alt: the TRIG-1 count leaves out the worker" "$real" '^commits=3$'
    st=$(env ROTATION_PROJECT_DIR="$AR" ROTATION_CONF="$TMP/conf.git" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state-real" \
      HARDEV_ROTATIONS_LOG="$TMP/rot-real.jsonl" HARDEV_EVENTS_LOG="$TMP/events-real.jsonl" bash "$KBIN/check.sh" 2>&1 | grep '^INV-2 ')
    expect_has "real alt: INV-2" "$st" '^INV-2 PASS tree clean'
    dt=$(env ROTATION_PROJECT_DIR="$AR" ROTATION_CONF="$TMP/conf.git" ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/state-real" \
      HARDEV_ROTATIONS_LOG="$TMP/rot-real.jsonl" HARDEV_EVENTS_LOG="$TMP/events-real.jsonl" bash "$KBIN/doctor.sh" 2>&1 | grep -E '^(PASS|FAIL) git ')
    expect_has "real alt: the doctor's tree check" "$dt" '^PASS git '

    # TRIG-12 on alt: a git repository with a pushed tracking branch, imported with its remote
    GR="$TMP/t12-git"; "$REALGIT" init -q --bare "$TMP/t12-remote.git"; "$REALGIT" init -q -b develop "$GR"
    gr() { "$REALGIT" -C "$GR" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
    echo a > "$GR/a"; gr add a; gr commit -q -m 'chore: seed'
    echo w > "$GR/w"; gr add w; gr commit -q -m $'feat: pushed worker\n\nAgent-Origin: w1'
    gr remote add origin "$TMP/t12-remote.git"; gr push -q -u origin develop 2>/dev/null
    (cd "$GR" && "$ALT" import "$TMP/t12-alt-pushed" >/dev/null 2>&1)
    echo u > "$GR/u"; gr add u; gr commit -q -m $'feat: unpushed worker\n\nAgent-Origin: w2'
    UW=$(gr rev-parse HEAD | cut -c1-9)
    (cd "$GR" && "$ALT" import "$TMP/t12-alt-unpushed" >/dev/null 2>&1)
    t12real() {
      env -u ROTATION_ALT_BIN ROTATION_PROJECT_DIR="$1" ROTATION_CONF="$TMP/conf.git" ROTATION_PROJECT_SH=/dev/null \
        ROTATION_STATE_DIR="$TMP/state-t12" HARDEV_ROTATIONS_LOG="$TMP/rot-real.jsonl" HARDEV_EVENTS_LOG="$TMP/events-t12.jsonl" \
        HARDEV_HANDOFF_FILE="$TMP/handoff.md" ROTATION_STAMP_DIR="$TMP/stamps" bash "$KBIN/trig_gate.sh" 2>&1 | grep -E '^TRIG-12 '
    }
    if [ -d "$TMP/t12-alt-pushed/.alt" ] && [ -d "$TMP/t12-alt-unpushed/.alt" ]; then
      expect_has "real alt: TRIG-12 passes a trailer that is only in pushed history" "$(t12real "$TMP/t12-alt-pushed")" \
        '^TRIG-12 PASS origin/develop\.\.develop'
      expect_has "real alt: TRIG-12 names the unpushed trailer" "$(t12real "$TMP/t12-alt-unpushed")" \
        "^TRIG-12 FAIL 1 commit\\(s\\) in origin/develop\\.\\.develop carry .*$UW feat: unpushed worker"
    else
      skip=$((skip + 1)); echo "SKIP real alt TRIG-12: alt import did not create the stores"
    fi

    # a lane in an alt workspace: lane_enter's shared .dev link, lane_close's inbox and commit count on a
    # first round (the trigger stubbed: it records no count, as on a lane's first round)
    AKP="$TMP/akp"; mkdir -p "$AKP/bin"; cp "$KBIN"/*.sh "$KBIN"/*.py "$AKP/bin/"
    cat > "$AKP/bin/trigger.sh" <<'STUB'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
autorun_record_event rotation.end trigger=self next=r-2000000000-abcd
printf '{"rotationId":"r-2000000000-abcd","trigger":"self","project":"alt-lane","commitsInSession":null}\n' >> "$ROTATIONS_LOG"
echo "rotation triggered (self, stub)"
STUB
    # physical paths: lane_enter derives the main tree from alt, which gives the physical path (/private/var on macOS)
    AL="$(cd "$TMP" && pwd -P)/alt-lane"; AW="$(cd "$TMP" && pwd -P)/alt-lane-ws"
    mkdir -p "$AL"
    (cd "$AL" && "$ALT" init >/dev/null 2>&1 && printf '.claude/\n.dev/\n' > .gitignore && echo a > a \
      && "$ALT" add .gitignore a >/dev/null 2>&1 && "$ALT" commit -m 'chore: seed' >/dev/null 2>&1)
    abase=$("$ALT" -C "$AL" rev-parse --abbrev-ref HEAD 2>/dev/null)
    mkdir -p "$AL/.dev"; echo tool > "$AL/.dev/tool.txt"
    (cd "$AL" && CLAUDE_PLUGIN_ROOT="$AKP" bash "$AKP/bin/init.sh" >/dev/null 2>&1 \
      && CLAUDE_PLUGIN_ROOT="$AKP" bash "$AKP/bin/init.sh" --lane q >/dev/null 2>&1)
    printf 'ROTATION_LANE_SHARED_DIRS=.dev\nROTATION_MERGE_FROM=%s\n' "$abase" >> "$AL/.claude/rotation-lanes/q/rotation.conf"
    printf 'export ROTATION_BASE_BRANCH=lane-q\n' >> "$AL/.claude/rotation-lanes/q/project.sh"
    printf 'r-1999999999-0003\n' > "$AL/.claude/rotation-state/lanes/q/rotation.current"
    (cd "$AL" && "$ALT" workspace add lane-q "$AW" >/dev/null 2>&1)
    (cd "$AW" && for i in 1 2; do echo "$i" > "q$i"; "$ALT" add "q$i" >/dev/null 2>&1; "$ALT" commit -m "feat: lane q $i" >/dev/null 2>&1; done)
    out=$(cd "$AW" && bash "$AKP/bin/lane_enter.sh" q 2>&1); rc=$?
    expect_eq "real alt lane: lane_enter in the workspace exit 0" "$rc" 0
    expect_eq "real alt lane: .dev is linked to the main tree's" "$(readlink "$AW/.dev")" "$AL/.dev"
    expect_eq "real alt lane: the workspace is clean with the .dev link" "$("$ALT" -C "$AW" status --porcelain 2>&1)" ""
    (cd "$AW" && bash "$AKP/bin/lane_enter.sh" q >/dev/null 2>&1)
    expect_eq "real alt lane: /.dev is in .alt/git-import/info/exclude once, after two runs" \
      "$(grep -cxF /.dev "$AL/.alt/git-import/info/exclude" 2>/dev/null)" 1
    expect_eq "real alt lane: the main tree stays clean" "$("$ALT" -C "$AL" status --porcelain 2>&1)" ""
    echo later > "$AL/.dev/later.txt"
    expect_eq "real alt lane: what the main tree's .dev gains later is seen in the workspace" "$(cat "$AW/.dev/later.txt" 2>/dev/null)" later
    out=$(cd "$AW" && bash .claude/rotation-lanes/q/lane_close.sh 2>&1); rc=$?
    expect_eq "real alt lane: lane_close exit 0" "$rc" 0
    [ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -15 | sed 's/^/     | /'
    expect_eq "real alt lane: the inbox is created in the main tree, not in the workspace" \
      "$([ -f "$AL/.claude/autorun-inbox.md" ] && echo main):$([ -e "$AW/.claude/autorun-inbox.md" ] && echo ws)" "main:"
    expect_has "real alt lane: the row counts the lane's two commits" "$(cat "$AL/.claude/autorun-inbox.md" 2>/dev/null)" \
      '^\| [0-9-]+ \| lane/q/r-1999999999-0003 ready · 2 commit · gate \?/\?/\? \| \.claude/rotation-lanes/q/handoff\.md \|$'
  fi
fi

# branch -d / -D: one shape run on real git and on the installed alt; each line is `<case> rc=<exit> <kept|gone>`
branch_cases() {
  local bin=$1 dir=$2 base
  vc() { "$bin" -C "$dir" "$@"; }
  mkdir -p "$dir"
  vc init -q >/dev/null 2>&1 || (cd "$dir" && "$bin" init >/dev/null 2>&1)
  echo a > "$dir/a"; vc add a >/dev/null 2>&1; vc commit -q -m 'chore: seed' >/dev/null 2>&1
  base=$(vc rev-parse --abbrev-ref HEAD 2>/dev/null)
  vc branch u >/dev/null 2>&1; vc checkout u >/dev/null 2>&1
  echo u > "$dir/u"; vc add u >/dev/null 2>&1; vc commit -q -m 'feat: unmerged' >/dev/null 2>&1
  vc checkout "$base" >/dev/null 2>&1
  vc branch m >/dev/null 2>&1; vc checkout m >/dev/null 2>&1
  echo m > "$dir/m"; vc add m >/dev/null 2>&1; vc commit -q -m 'feat: merged' >/dev/null 2>&1
  vc checkout "$base" >/dev/null 2>&1
  vc merge --no-ff -m 'merge m' m >/dev/null 2>&1
  has() { [ -n "$(vc branch --list "$1" 2>/dev/null)" ] && echo kept || echo gone; }
  vc branch -d u >/dev/null 2>&1; echo "d-unmerged rc=$? $(has u)"
  vc branch -D u >/dev/null 2>&1; echo "D-unmerged rc=$? $(has u)"
  vc branch -d m >/dev/null 2>&1; echo "d-merged rc=$? $(has m)"
}
BR_WANT=$'d-unmerged rc=1 kept\nD-unmerged rc=0 gone\nd-merged rc=0 gone'
br_git=$(env GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null \
  bash -c "$(declare -f branch_cases); branch_cases \"\$1\" \"\$2\"" _ "$REALGIT" "$TMP/br-git")
expect_eq "git: branch -d refuses unmerged, -D deletes, -d deletes merged" "$br_git" "$BR_WANT"
if [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP real alt branch -d/-D: no alt on PATH"
else
  br_alt=$(env -u ROTATION_ALT_BIN bash -c "$(declare -f branch_cases); branch_cases \"\$1\" \"\$2\"" _ "$ALT" "$TMP/br-alt")
  expect_eq "real alt: branch -d refuses unmerged, -D deletes, -d deletes merged" "$br_alt" "$BR_WANT"
  expect_eq "real alt: branch -d / -D answer as git does" "$br_alt" "$br_git"
fi

echo "vcs_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
