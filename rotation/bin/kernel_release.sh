#!/usr/bin/env bash
#
# rotation kernel — release checkouts that projects run, apart from the repository's working tree.
#
# A project's .claude/rotation/kernel.path is read at every shim call. Pointed at a working tree it runs whatever
# that tree holds at the moment: a branch switched or a file edited there reaches every project at once. Pointed at
# the release pointer it changes only when a release is switched in.
#
# Layout under $ROTATION_KERNEL_HOME (default ~/.local/share/rotation-kernel):
#   releases/<version>/   `git archive <tag>:rotation` extracted, read-only; .rotation-release names version, tag,
#                         commit, tree and install time. Never rewritten: a second install of the same version
#                         must come from the same commit
#   current               symlink → releases/<version>, replaced in one rename; kernel.path holds $HOME/current
#   history.tsv           one line per switch: at, action (install | switch | rollback), version, from
#
# usage:
#   kernel_release.sh install <version> [--repo DIR] [--no-switch]
#       extract tag rotation--v<version> of DIR (default: the repository this script is in) and switch to it
#   kernel_release.sh switch <version>      point current at a kept release
#   kernel_release.sh rollback [<version>]  back to the release the last switch replaced, or to <version>
#   kernel_release.sh status                current, the kept releases, the last switches
#   kernel_release.sh migrate [--dry-run] [--force] <project-dir>...
#       rewrite each project's .claude/rotation/kernel.path to the pointer, one line per project:
#       `<project>: <old> → <new> · <verdict>`. A project with a rotation executor running (lanes.sh) is refused
#       when the code at its old path differs from the release (mid-round the next shim call would run other
#       code); with the same code, or with no executor running, it is rewritten. --force rewrites a refused one.
#
# After each switch keep current, the two most recent other versions in history, any
# staged release outside that history, and the release serving ~/.local/bin/hardev.
#
# Switching is safe between kernel calls, not inside one: a running script found its own directory through the
# pointer, so a file it opens after the switch (a sourced helper, a python module) comes from the new release.
# Switch, like migrate, when no rotation executor is running.
#
# The plugin's hooks start from the installed plugin root (CLAUDE_PLUGIN_ROOT) and exec the release's copy of
# themselves (hook_release.sh). To update the PATH launcher, run the chosen release's
# `bin/hardev self install --force`.
#
# exit: 0 done · 1 refused or failed (a missing tag, a version mismatch, no release, a project refused) · 2 usage

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KHOME="${ROTATION_KERNEL_HOME:-$HOME/.local/share/rotation-kernel}"
REL="$KHOME/releases"
CUR="$KHOME/current"
HIST="$KHOME/history.tsv"
KEEP=3
MARK=.rotation-release

usage() {
  echo "usage: kernel_release.sh install <version> [--repo DIR] [--no-switch] | switch <version> | rollback [<version>] | status | migrate [--dry-run] [--force] <project-dir>..." >&2
  exit 2
}
die() { echo "kernel_release: $*" >&2; exit 1; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
valid_version() { printf '%s' "$1" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; }
current_version() { [ -L "$CUR" ] && basename "$(readlink "$CUR")"; }
mark_field() { sed -n "s/^$2=//p" "$1/$MARK" 2>/dev/null; }

# replace current in one rename: a reader sees the old link or the new one, never none
point_current() {
  local v=$1 action=$2 from
  [ -f "$REL/$v/$MARK" ] || die "no kept release $v under $REL"
  from=$(current_version) || from=-
  python3 -c 'import os, sys; t = sys.argv[2] + ".tmp." + str(os.getpid()); os.symlink(sys.argv[1], t); os.replace(t, sys.argv[2])' \
    "releases/$v" "$CUR"
  printf '%s\t%s\t%s\t%s\n' "$(now)" "$action" "$v" "${from:--}" >> "$HIST"
  echo "current → $v (was ${from:--})"
  prune
}

# keep current and the last KEEP-1 other versions switched to, by history order
prune() {
  local keep v d launcher="$HOME/.local/bin/hardev"
  keep=$(awk -F'\t' '{print $3; print $4}' "$HIST" 2>/dev/null | grep -v '^-$' | awk '{a[NR]=$0} END {for (i = NR; i >= 1; i--) print a[i]}' \
    | awk -v cur="$(current_version)" -v n="$KEEP" 'BEGIN {print cur; k = 1} $0 != cur && !seen[$0]++ && k < n {print; k++}')
  for d in "$REL"/*/; do
    [ -d "$d" ] || continue
    v=$(basename "$d")
    valid_version "$v" && [ -f "$d/$MARK" ] || continue
    printf '%s\n' "$keep" | grep -qxF "$v" && continue
    [ "$launcher" -ef "$d/bin/hardev" ] && continue
    awk -F '\t' -v v="$v" '$3 == v || $4 == v {found=1; exit} END {exit !found}' "$HIST" || continue
    chmod -R u+w "${d:?}"
    rm -rf "${d:?}"
    echo "removed release $v (more than $KEEP kept)"
  done
}

cmd_install() {
  local v="" repo="" switch=1 tag commit tree pv lv tmp
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --repo) [ "$#" -ge 2 ] || usage; repo=$2; shift 2 ;;
      --no-switch) switch=0; shift ;;
      -*) usage ;;
      *) [ -z "$v" ] || usage; v=$1; shift ;;
    esac
  done
  valid_version "$v" || usage
  [ -n "$repo" ] || repo=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null) || die "not in a repository; pass --repo"
  tag="rotation--v$v"
  commit=$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}") || die "no tag $tag in $repo"
  tree=$(git -C "$repo" rev-parse "$commit:rotation") || die "tag $tag has no rotation/"
  pv=$(git -C "$repo" show "$commit:rotation/.claude-plugin/plugin.json" | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')
  lv=$(git -C "$repo" show "$commit:rotation/bin/lib.sh" | sed -nE 's/^ROTATION_KERNEL_VERSION="([^"]+)"$/\1/p')
  [ "$pv" = "$v" ] && [ "$lv" = "$v" ] || die "tag $tag carries plugin.json $pv and lib.sh $lv, not $v"
  mkdir -p "$REL"
  if [ -d "$REL/$v" ]; then
    [ "$(mark_field "$REL/$v" commit)" = "$commit" ] \
      || die "release $v exists from commit $(mark_field "$REL/$v" commit), the tag is $commit; a release is never rewritten"
    echo "release $v already extracted ($commit)"
  else
    tmp="$REL/.extract-$v-$$"
    mkdir "$tmp"
    git -C "$repo" archive --format=tar "$tree" | tar -x -C "$tmp" || { rm -rf "${tmp:?}"; die "extract of $tag failed"; }
    printf 'version=%s\ntag=%s\ncommit=%s\ntree=%s\ninstalled=%s\n' "$v" "$tag" "$commit" "$tree" "$(now)" > "$tmp/$MARK"
    mv "$tmp" "$REL/$v"
    chmod -R a-w "$REL/$v"
    echo "release $v extracted from $tag ($commit) to $REL/$v"
  fi
  [ "$switch" -eq 0 ] || point_current "$v" install
}

cmd_rollback() {
  local v=${1:-}
  if [ -z "$v" ]; then
    v=$(tail -1 "$HIST" 2>/dev/null | cut -f4)
    [ -n "$v" ] && [ "$v" != - ] || die "no earlier release on record in $HIST"
  fi
  [ "$v" != "$(current_version)" ] || die "current is already $v"
  point_current "$v" rollback
}

cmd_status() {
  local d
  echo "home: $KHOME"
  echo "current: $(current_version || echo none)"
  for d in "$REL"/*/; do
    [ -f "$d/$MARK" ] || continue
    printf 'release %s commit=%s installed=%s\n' "$(mark_field "$d" version)" "$(mark_field "$d" commit | cut -c1-12)" "$(mark_field "$d" installed)"
  done
  [ -f "$HIST" ] && tail -5 "$HIST" | sed 's/^/history /'
  return 0
}

# the code two kernel directories hold differs: the number of differing files (0 = same)
code_diff() {
  [ -d "$1" ] || { echo missing; return; }
  diff -rq -x __pycache__ -x .DS_Store -x "$MARK" "$1" "$2" 2>/dev/null | grep -c .
}

# lanes with a rotation executor running, as `lane:name,…`; `unknown` when the lane page could not be read
running_executors() {
  ROTATION_PROJECT_DIR="$1" bash "$SCRIPT_DIR/lanes.sh" --json 2>/dev/null | python3 -c '
import json, sys
try:
    lanes = json.load(sys.stdin)
except ValueError:
    print("unknown"); sys.exit()
out = []
for l in lanes:
    ex = l.get("executors")
    if ex is None:
        print("unknown"); sys.exit()
    out += ["%s:%s" % (l.get("lane"), e.get("name")) for e in ex]
print(",".join(out))'
}

cmd_migrate() {
  local dry=0 force=0 p kp old new run nd verdict refused=0 tmp
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --force) force=1; shift ;;
      -*) usage ;;
      *) break ;;
    esac
  done
  [ "$#" -gt 0 ] || usage
  [ -f "$CUR/$MARK" ] || die "no release is current under $KHOME (kernel_release.sh install <version> first)"
  new=$CUR
  for p in "$@"; do
    p=${p%/}
    kp="$p/.claude/rotation/kernel.path"
    if [ ! -f "$kp" ]; then
      echo "$p: no $kp · skipped (not wired)"
      continue
    fi
    old=$(head -1 "$kp")
    if [ "$old" = "$new" ]; then
      echo "$p: $old → $new · unchanged (already the pointer)"
      continue
    fi
    run=$(running_executors "$p")
    nd=$(code_diff "$old" "$CUR/")
    if [ -z "$run" ]; then
      verdict="ok: no rotation executor running"
    elif [ "$nd" = 0 ]; then
      verdict="ok: executor running ($run), the same code at both paths"
    elif [ "$force" -eq 1 ]; then
      verdict="forced: executor running ($run), code differs ($nd files)"
    else
      verdict="refused: executor running ($run) and the code differs ($nd files); wait for the round to close or pass --force"
      refused=$((refused + 1))
      echo "$p: $old → $new · $verdict"
      continue
    fi
    if [ "$dry" -eq 1 ]; then
      echo "$p: $old → $new · $verdict · dry run, not written"
      continue
    fi
    tmp="$kp.tmp.$$"
    printf '%s\n' "$new" > "$tmp"
    mv -f "$tmp" "$kp"
    echo "$p: $old → $new · $verdict · written"
  done
  [ "$refused" -eq 0 ]
}

[ "$#" -ge 1 ] || usage
sub=$1; shift
case "$sub" in
  install) cmd_install "$@" ;;
  switch) [ "$#" -eq 1 ] && valid_version "$1" || usage; mkdir -p "$REL"; point_current "$1" switch ;;
  rollback) [ "$#" -le 1 ] || usage; [ "$#" -eq 0 ] || valid_version "$1" || usage; cmd_rollback "$@" ;;
  status) [ "$#" -eq 0 ] || usage; cmd_status ;;
  migrate) cmd_migrate "$@" ;;
  *) usage ;;
esac
