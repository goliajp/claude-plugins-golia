#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
scratch=$(cd "$scratch" && pwd)
project="$scratch/project"
pinned="$scratch/pinned kernel"
mkdir -p "$project/.claude/rotation" "$project/sub" "$pinned/bin" "$scratch/outside"
: > "$project/.claude/rotation/rotation.conf"
printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"
cp "$BIN/hardev" "$BIN/commands.tsv" "$pinned/bin/"
printf 'pinned-only\trun\tprobe.sh\t-\tyes\tenv\tconf\t-\t\treturn argument boundaries\n' >> "$pinned/bin/commands.tsv"
cat > "$pinned/bin/probe.sh" <<'PROBE'
#!/usr/bin/env bash
printf 'project=%s\nlane=%s\n' "$ROTATION_PROJECT_DIR" "$ROTATION_LANE"
printf 'arg=%s\n' "$@"
PROBE
chmod +x "$pinned/bin/probe.sh"

verify() {
  local name=$1 want=$2 actual=$3
  if [ "$actual" != "$want" ]; then
    printf 'FAIL %s: expected [%s], got [%s]\n' "$name" "$want" "$actual"
    exit 1
  fi
}

cd "$scratch/outside"
unset ROTATION_PROJECT_DIR ROTATION_LANE HARDEV_DRY_RUN
out=$("$BIN/hardev" pinned-only run --project "$project" --lane biz --json -- 'two words' '' '--lane=literal')
want=$(printf 'project=%s\nlane=biz\narg=two words\narg=\narg=--lane=literal\narg=--json\n' "$project")
verify "a command unknown to the launcher runs with the original arguments" "$want" "$out"
verify "project pin found above the current directory" "$pinned" "$(cd "$project/sub" && "$BIN/hardev" self path)"
verify "explicit project overrides the environment" "$pinned" "$(
  ROTATION_PROJECT_DIR="$scratch/outside" "$BIN/hardev" --project "$project" self path
)"
verify "the environment supplies a project outside its tree" "$pinned" "$(
  ROTATION_PROJECT_DIR="$project" "$BIN/hardev" self path
)"
verify "outside any project the launcher reports its own path" "$(dirname "$BIN")" "$("$BIN/hardev" self path)"
out=$(HARDEV_DRY_RUN=1 "$BIN/hardev" --project "$project" self -- install)
case "$out" in *'exec (built-in) self install') ;; *) printf 'FAIL install remains a launcher command: %s\n' "$out"; exit 1 ;; esac
install_home="$scratch/isolated-home"
(cd "$project" && HOME="$install_home" "$BIN/hardev" self install >/dev/null)
verify "install uses the invoked launcher even under a pin" "$BIN/hardev" "$(readlink "$install_home/.local/bin/hardev")"
(cd "$project" && HOME="$install_home" "$BIN/hardev" self uninstall >/dev/null)
verify "uninstall acts on the same launcher" "" "$(readlink "$install_home/.local/bin/hardev" || true)"

ln -s "$pinned" "$scratch/alias"
printf '%s\n' "$scratch/alias" > "$project/.claude/rotation/kernel.path"
verify "a pin alias does not recurse" "$scratch/alias" "$(cd "$project" && "$BIN/hardev" self path)"
printf '%s\n' "$scratch/missing" > "$project/.claude/rotation/kernel.path"
rc=0
out=$("$BIN/hardev" --project "$project" self path 2>&1) || rc=$?
verify "an invalid project pin is refused" 2 "$rc"
case "$out" in *'has no executable bin/hardev') ;; *) printf 'FAIL invalid project pin diagnostic: %s\n' "$out"; exit 1 ;; esac
printf '%s\n' 'hardev_pin_self_test: project delegation passed'
