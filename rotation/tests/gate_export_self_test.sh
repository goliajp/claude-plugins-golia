#!/usr/bin/env bash
#
# rotation kernel — the tree a gate syncs: `adapter_run.sh gate <sha>` exports <sha> clean (gate_export.sh) and hands
# the gate command that tree as ROTATION_GATE_TREE, never the main working tree. The gate command here stands in for
# a project's: it changes the main tree while it runs (an edit, a cherry-pick), then "syncs" ROTATION_GATE_TREE the
# way remote-sync does (what git does not ignore, plus each --also directory) into a fake runner copy.
#
#   git       the runner copy holds the gated commit's files: not the main tree's uncommitted edit, its untracked
#             file, its info/exclude'd file, its ignored directory, nor what the main tree changed during the gate; a
#             tracked file matching an ignore pattern is there; a ROTATION_GATE_ALSO directory is there; gate.export
#             records the full sha; an older sha exports that commit; the export is removed after the run
#   off       ROTATION_GATE_EXPORT=0, and the default with no key: no tree handed over, no gate.export
#   bad sha   exit 2, the gate command never runs
#   alt       the same export from a native alt repository (skipped without alt on PATH)
#   attached  the project is an attached workspace of that repository, at another commit than the main directory: the
#             export has exactly the tree of the workspace's commit, attributes that change a `git archive` included;
#             the main directory's own export has the tree of its commit; neither writes into the main directory
#
# exit: 0 every case passed (skips included) · 1 otherwise

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KBIN="$(cd "$SCRIPT_DIR/../bin" && pwd)"
TMP=$(mktemp -d)
cleanup() { chmod -R u+w "$TMP" 2>/dev/null; rm -rf "${TMP:?}"; }
trap cleanup EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
export ALT_NO_DAEMON=1  # an altd started for a fixture would outlive its deleted repository
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
pass=0
fail=0
skip=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     | /'; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$3] got [$2]"; fi; }
has() { [ -e "$1" ] && echo yes || echo no; }

# the stand-in gate command: records the tree it was given, changes the main tree, syncs the tree to $REMOTE
cat > "$TMP/gate.sh" <<'EOF'
#!/usr/bin/env bash
set -u
sha=$1
printf '%s\n' "${ROTATION_GATE_TREE:-unset}" > "$TMP_DIR/tree-seen"
printf '%s\n' "${ROTATION_GATE_SHA:-unset}" > "$TMP_DIR/sha-seen"
# the main tree changes while the gate runs
echo during > "$MAIN/a.txt"; echo during > "$MAIN/during.txt"
rm -rf "${REMOTE:?}"; mkdir -p "$REMOTE"
if [ -n "${ROTATION_GATE_TREE:-}" ]; then
  src=$ROTATION_GATE_TREE
  (cd "$src" && git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do
     mkdir -p "$REMOTE/$(dirname "$f")"; cp -p "$f" "$REMOTE/$f"; done)
  for d in ${ROTATION_GATE_ALSO:-}; do mkdir -p "$REMOTE/$(dirname "$d")"; cp -R "$src/$d" "$REMOTE/$d"; done
fi
ev() { bash "$KBIN/event.sh" "$@" >/dev/null; }
ev remote.start remote.kind=gate "remote.sha=$sha" remote.log=/dev/null
ev gate.end "gate=raw:{\"sha\":\"$sha\",\"pass\":1,\"fail\":0,\"skip\":0}"
ev remote.end remote.kind=gate "remote.sha=$sha" remote.log=/dev/null remote.status=ok
echo "1 pass / 0 fail / 0 skip"
EOF
printf 'export ROTATION_GATE_CMD=%s/gate.sh\n' "$TMP" > "$TMP/project.sh"

# run_gate <main tree> <sha> [conf line…]
run_gate() {
  local main=$1 sha=$2; shift 2
  if [ -n "${NO_EXPORT_KEY:-}" ]; then printf '%s\n' "ROTATION_CONF_KERNEL=1" "$@" > "$TMP/rotation.conf"
  else printf '%s\n' "ROTATION_CONF_KERNEL=1" "ROTATION_GATE_EXPORT=1" "$@" > "$TMP/rotation.conf"; fi
  (cd "$main" && env TMP_DIR="$TMP" MAIN="$main" REMOTE="$TMP/remote" KBIN="$KBIN" ROTATION_PROJECT_DIR="$main" \
    ROTATION_CONF="$TMP/rotation.conf" ROTATION_PROJECT_SH="$TMP/project.sh" ROTATION_STATE_DIR="$TMP/state-$(basename "$main")" \
    bash "$KBIN/adapter_run.sh" gate "$sha" 2>&1)
}
export_field() { python3 -c '
import json, sys
e = [json.loads(l) for l in open(sys.argv[1]) if "\"gate.export\"" in l]
print(eval(sys.argv[2], {"e": e[-1]}) if e else "(none)")' "$TMP/state-$1/events.jsonl" "$2"; }

# ── git ─────────────────────────────────────────────────────────────────
M="$TMP/proj"; mkdir -p "$M"
g() { git -C "$M" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g init -q -b develop
printf 'ignored/\n*.log\n.dev/\n.claude/\n' > "$M/.gitignore"
echo v1 > "$M/a.txt"; g add .gitignore a.txt; g commit -q -m "feat: one"
C1=$(g rev-parse HEAD)
echo v2 > "$M/a.txt"; echo kept > "$M/keep.log"; g add a.txt; g add -f keep.log; g commit -q -m "feat: two"
C2=$(g rev-parse HEAD)
# the main tree, dirty in every way a sync of it would carry or skip
echo dirty > "$M/a.txt"; echo stray > "$M/stray.txt"
mkdir -p "$M/ignored" "$M/.dev/fixtures"; echo x > "$M/ignored/x"; echo f > "$M/.dev/fixtures/f.txt"
echo localonly.txt >> "$M/.git/info/exclude"; echo l > "$M/localonly.txt"

out=$(run_gate "$M" "$(g rev-parse --short HEAD)" "ROTATION_GATE_ALSO=.dev/fixtures"); rc=$?
expect_eq "git: the gate exits 0" "$rc" 0
[ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5
R="$TMP/remote"
expect_eq "git: the runner copy has the committed a.txt, not the dirty edit nor the edit during the gate" "$(cat "$R/a.txt" 2>/dev/null)" v2
expect_eq "git: no untracked file of the main tree, none created during the gate" "$(has "$R/stray.txt") $(has "$R/during.txt")" "no no"
expect_eq "git: no ignored directory, no info/exclude'd file" "$(has "$R/ignored") $(has "$R/localonly.txt")" "no no"
expect_eq "git: a tracked file matching an ignore pattern is copied" "$(cat "$R/keep.log" 2>/dev/null)" kept
expect_eq "git: the ROTATION_GATE_ALSO directory is copied" "$(cat "$R/.dev/fixtures/f.txt" 2>/dev/null)" f
expect_eq "git: the export is named like the repository (the runner copy keeps its name)" "$(basename "$(cat "$TMP/tree-seen")")" proj
expect_eq "git: the gate command gets the full sha" "$(cat "$TMP/sha-seen")" "$C2"
expect_eq "git: gate.export records the full sha" "$(export_field proj 'e["export"]["sha"]')" "$C2"
expect_eq "git: gate.export counts the files and names the also paths" "$(export_field proj 'e["export"]["files"], e["export"]["also"]')" "(3, ['.dev/fixtures'])"
expect_eq "git: the export is removed after the run" "$(has "$(cat "$TMP/tree-seen")")" no

echo dirty > "$M/a.txt"
run_gate "$M" "$C1" >/dev/null 2>&1
expect_eq "git: an older sha exports that commit" "$(cat "$R/a.txt" 2>/dev/null):$(has "$R/keep.log")" "v1:no"

run_gate "$M" "$C2" "ROTATION_GATE_EXPORT=0" >/dev/null 2>&1
expect_eq "off: no tree handed over" "$(cat "$TMP/tree-seen")" unset
expect_eq "off: no gate.export recorded for this run" "$(export_field proj 'e["export"]["sha"]')" "$C1"

rm -f "$TMP/tree-seen"
NO_EXPORT_KEY=1 run_gate "$M" "$C2" >/dev/null 2>&1
expect_eq "default: no key means no tree handed over" "$(cat "$TMP/tree-seen")" unset

rm -f "$TMP/tree-seen"
out=$(run_gate "$M" deadbeef); rc=$?
expect_eq "bad sha: exit 2" "$rc" 2
expect_eq "bad sha: the gate command never ran" "$(has "$TMP/tree-seen")" no

# ── alt ─────────────────────────────────────────────────────────────────
ALT=$(command -v alt || true)
if [ -z "$ALT" ]; then
  skip=$((skip + 1)); echo "SKIP alt: no alt on PATH"
else
  A="$TMP/altproj"; mkdir -p "$A"
  (cd "$A" && "$ALT" init >/dev/null 2>&1 && "$ALT" config user.name t >/dev/null 2>&1 \
    && "$ALT" config user.email t@t >/dev/null 2>&1 && printf '.claude/\n' > .gitignore && echo v1 > a.txt \
    && "$ALT" add .gitignore a.txt >/dev/null 2>&1 && "$ALT" commit -m 'feat: one' >/dev/null 2>&1 \
    && echo v2 > a.txt && "$ALT" add a.txt >/dev/null 2>&1 && "$ALT" commit -m 'feat: two' >/dev/null 2>&1)
  AC2=$("$ALT" -C "$A" rev-parse HEAD 2>/dev/null)
  echo dirty > "$A/a.txt"; echo stray > "$A/stray.txt"
  out=$(run_gate "$A" "$AC2"); rc=$?
  expect_eq "alt: the gate exits 0" "$rc" 0
  [ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5
  expect_eq "alt: the runner copy has the committed a.txt and no stray file" "$(cat "$R/a.txt" 2>/dev/null):$(has "$R/stray.txt"):$(has "$R/during.txt")" "v2:no:no"
  expect_eq "alt: the export carries no .alt store" "$(has "$R/.alt")" no
  expect_eq "alt: gate.export records the full sha" "$(export_field altproj 'e["export"]["sha"]')" "$AC2"
  expect_eq "alt: the main tree is left as the gate command left it" "$(cat "$A/a.txt")" during

  # ── an attached workspace ─────────────────────────────────────────────
  W="$TMP/attached"
  (cd "$A" && "$ALT" workspace add attached "$W") >/dev/null 2>&1
  expect_eq "attached: its .alt is a file" "$([ -f "$W/.alt" ] && echo yes || echo no)" yes
  (cd "$W" && mkdir -p sub && printf '#!/bin/sh\n' > sub/run.sh && chmod +x sub/run.sh && ln -s a.txt link \
    && echo ignored-by-archive > left-out.txt && printf '$Format:%%H$\n' > subst.txt \
    && printf 'left-out.txt export-ignore\nsubst.txt export-subst\n' > .gitattributes && echo side > a.txt \
    && "$ALT" add . && "$ALT" commit -m 'feat: side') >/dev/null 2>&1
  WC=$("$ALT" -C "$W" rev-parse HEAD 2>/dev/null)
  expect_eq "attached: its commit is not the main directory's" "$([ -n "$WC" ] && [ "$WC" != "$("$ALT" -C "$A" rev-parse HEAD)" ] && echo yes || echo no)" yes
  echo dirty > "$W/a.txt"; echo stray > "$W/stray.txt"
  # every file under the main directory, its store included: content, and when it was last written
  main_state() { python3 - "$A" <<'PY'
import hashlib, os, sys
for top, dirs, files in sorted(os.walk(sys.argv[1])):
    for n in sorted(dirs + files):
        p = os.path.join(top, n); st = os.lstat(p)
        print(p, st.st_mode, st.st_mtime_ns, hashlib.sha256(open(p, "rb").read()).hexdigest() if os.path.isfile(p) else "")
PY
  }
  # export_of <project> <sha>: exit code, the tree id of what was exported, what else is in the parent directory
  export_of() {
    local parent t rc
    parent=$(mktemp -d "$TMP/parent.XXXXXX")
    printf 'ROTATION_CONF_KERNEL=1\n' > "$TMP/rotation.conf"
    ROTATION_PROJECT_DIR="$1" ROTATION_CONF="$TMP/rotation.conf" ROTATION_PROJECT_SH="$TMP/project.sh" \
      ROTATION_STATE_DIR="$TMP/state-export" bash "$KBIN/gate_export.sh" "$2" "$parent" >/dev/null 2>"$TMP/export-err"; rc=$?
    t=$(git -C "$parent/$(basename "$1")" write-tree 2>/dev/null)
    printf '%s %s %s\n' "$rc" "${t:-none}" "$(ls -A "$parent" | tr '\n' ' ')"
  }
  before=$(main_state)
  expect_eq "attached: the export has exactly the tree of the workspace's commit, and nothing is left beside it" \
    "$(export_of "$W" "$WC")" "0 $("$ALT" -C "$W" rev-parse "$WC^{tree}") attached "
  [ ! -s "$TMP/export-err" ] || sed 's/^/     | /' "$TMP/export-err"
  expect_eq "attached: the main directory's export has the tree of its own commit" \
    "$(export_of "$A" "$AC2")" "0 $("$ALT" -C "$A" rev-parse "$AC2^{tree}") altproj "
  expect_eq "attached: no file of the main directory or its .alt was written" "$([ "$(main_state)" = "$before" ] && echo same || echo changed)" same
  out=$(run_gate "$W" "$WC"); rc=$?
  expect_eq "attached: the gate exits 0" "$rc" 0
  [ "$rc" -eq 0 ] || printf '%s\n' "$out" | tail -5
  expect_eq "attached: the runner copy has the workspace's commit and no stray file" "$(cat "$R/a.txt" 2>/dev/null):$(has "$R/left-out.txt"):$(has "$R/stray.txt")" "side:yes:no"
  expect_eq "attached: gate.export records the workspace's sha" "$(export_field attached 'e["export"]["sha"]')" "$WC"
fi

echo
echo "gate_export_self_test: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
