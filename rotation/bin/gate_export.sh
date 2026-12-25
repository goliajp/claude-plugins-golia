#!/usr/bin/env bash
#
# rotation kernel — the tree a gate syncs: commit <sha> exported clean, never the main working tree, so an edit or a
# cherry-pick in the main tree while the gate runs cannot change what it tests.
#
# usage: gate_export.sh <sha> <parent dir>
#
# Writes <parent dir>/<the project directory's name>/ (the name a runner copy is kept under stays the same):
#   - the files of <sha>: git archive; on alt, checked out by commit id from a temporary `alt export` of the store,
#     removed again. The project may be the main directory or an attached workspace; neither is written to
#   - a git repository whose index holds every exported file, so a sync that copies what git does not ignore sends
#     exactly the commit, a tracked file matching an ignore pattern included; on git the main tree's info/exclude
#     is copied (alt has none)
#   - each ROTATION_GATE_ALSO path (rotation.conf: git-ignored directories the gate needs, relative, space-separated)
#     copied from the main tree to the same place, as a sync's --also would take it
# Prints `<full sha>\t<tree>\t<files exported>` on stdout.
#
# exit: 0 · 1 the export failed · 2 usage, or <sha> names no commit

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

[ "$#" -eq 2 ] || { echo "usage: gate_export.sh <sha> <parent dir>" >&2; exit 2; }
SHA=$1 PARENT=$2
full=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse --verify -q "$SHA^{commit}" 2>/dev/null)
[ -n "$full" ] || { echo "gate_export: '$SHA' names no commit of $PROJECT_DIR" >&2; exit 2; }
[ -d "$PARENT" ] || { echo "gate_export: no directory $PARENT" >&2; exit 2; }
TREE="$PARENT/$(basename "$PROJECT_DIR")"
[ ! -e "$TREE" ] || { echo "gate_export: $TREE exists already" >&2; exit 1; }

if [ "$ROTATION_VCS_KIND" = alt ]; then
  # not `alt clone`: it refuses an attached workspace (its .alt is a file naming the main directory). `alt export` takes
  # one, with every commit of the store, but its HEAD is the main directory's: the files are read by commit id
  STORE=$(mktemp -d "$PARENT/.alt-export.XXXXXX") || { echo "gate_export: no temporary directory in $PARENT" >&2; exit 1; }
  trap 'rm -rf "${STORE:?}"' EXIT
  err=$(ALT_NO_DAEMON=1 "$ROTATION_VCS_BIN" -C "$PROJECT_DIR" export "$STORE/repo" 2>&1) \
    || { echo "gate_export: alt export of $PROJECT_DIR failed: $err" >&2; exit 1; }
  mkdir -p "$TREE"
  # not `git archive`: export-ignore would leave files of the commit out, export-subst would change some
  store_git() { git --git-dir="$STORE/repo/.git" --work-tree="$TREE" "$@"; }
  store_git read-tree "$full" && store_git checkout-index -a -f \
    || { echo "gate_export: checking out $full from the alt export failed" >&2; exit 1; }
  rm -rf "${STORE:?}"
else
  mkdir -p "$TREE"
  "$ROTATION_VCS_BIN" -C "$PROJECT_DIR" archive --format=tar "$full" | tar -x -C "$TREE" \
    || { echo "gate_export: git archive $full failed" >&2; exit 1; }
fi
git -C "$TREE" init -q \
  && git -C "$TREE" add -A -f \
  || { echo "gate_export: indexing the export failed" >&2; exit 1; }
files=$(git -C "$TREE" ls-files | wc -l | tr -d ' ')
if [ "$ROTATION_VCS_KIND" = git ]; then
  ex=$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/info/exclude
  [ ! -f "$ex" ] || cp "$ex" "$TREE/.git/info/exclude"
fi
for p in ${ROTATION_GATE_ALSO:-}; do
  case "$p" in /*|..|../*|*/..|*/../*) echo "gate_export: ROTATION_GATE_ALSO path '$p' is not inside the project" >&2; exit 1 ;; esac
  [ -d "$PROJECT_DIR/$p" ] || { echo "gate_export: ROTATION_GATE_ALSO path '$p' is not a directory of $PROJECT_DIR" >&2; exit 1; }
  mkdir -p "$TREE/$(dirname "$p")"
  cp -R "$PROJECT_DIR/$p" "$TREE/$p" || { echo "gate_export: copying $p failed" >&2; exit 1; }
done
printf '%s\t%s\t%s\n' "$full" "$TREE" "$files"
