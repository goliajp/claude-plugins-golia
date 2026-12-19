#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
# Keep the project-discovery fixtures independent of any project enclosing TMPDIR.
scratch=$(mktemp -d /tmp/hardev-pin.XXXXXXXX)
trap 'rm -rf "${scratch:?}"' EXIT
scratch=$(cd "$scratch" && pwd)
export HOME="$scratch/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$BIN/../tests/fixtures/worker_backend.sh"; worker_backend subagent
project="$scratch/project"
pinned="$scratch/pinned kernel"
mkdir -p "$project/.claude/rotation" "$project/sub" "$pinned/bin" "$scratch/outside"
: > "$project/.claude/rotation/rotation.conf"
printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"
cp "$BIN/commands.tsv" "$BIN/vcs.sh" "$pinned/bin/"
{
  head -n 1 "$BIN/hardev"
  printf '%s\n' '[ -z "${TEST_LAUNCH_TRACE:-}" ] || printf "entry\n" >> "$TEST_LAUNCH_TRACE"'
  tail -n +2 "$BIN/hardev"
} > "$pinned/bin/hardev"
chmod +x "$pinned/bin/hardev"
printf '%s\n' 'ROTATION_KERNEL_VERSION="9.8.7"' 'ROTATION_CONF_FORMAT="1"' > "$pinned/bin/lib.sh"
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
unset ROTATION_PROJECT_DIR ROTATION_LANE HARDEV_DRY_RUN HARDEV_KERNEL HARDEV_HANDOFF_DEPTH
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

verify "relative --project" "$pinned" "$("$BIN/hardev" self path --project ../project)"
verify "--project=value" "$pinned" "$("$BIN/hardev" --project=../project self path)"
git -C "$project" init -q
git -C "$project" -c user.name=Fixture -c user.email=fixture@example.com -c commit.gpgsign=false commit -q --allow-empty -m fixture
git -C "$project" worktree add -q --detach "$scratch/external"
verify "the main project's pin applies from an external worktree" "$pinned" "$(cd "$scratch/external" && "$BIN/hardev" self path)"

verify "self version reports the distinct pinned version" 'hardev 9.8.7 (conf format 1)' \
  "$("$BIN/hardev" --project ../project self version)"

# A fixture without the new handoff bookkeeping exercises nested PATH calls in every run.
legacy_fixture="$scratch/legacy-fixture"
mkdir -p "$legacy_fixture/bin"
cat > "$legacy_fixture/bin/hardev" <<'LEGACY'
#!/usr/bin/env bash
case "$1" in
  nested) exec hardev inner ;;
  inner) exec hardev self path ;;
  self) dirname "$(dirname "$0")" ;;
esac
LEGACY
chmod +x "$legacy_fixture/bin/hardev"
printf '%s\n' "$legacy_fixture" > "$project/.claude/rotation/kernel.path"
verify "nested PATH calls work through a launcher without handoff bookkeeping" "$legacy_fixture" "$(
  cd "$project" && PATH="$BIN:$PATH" "$BIN/hardev" nested
)"
printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"

if [ -n "${HARDEV_TEST_LEGACY_KERNEL:-}" ]; then
  printf '%s\n' "$HARDEV_TEST_LEGACY_KERNEL" > "$project/.claude/rotation/kernel.path"
  expected=$("$HARDEV_TEST_LEGACY_KERNEL/bin/hardev" self version)
  verify "the unpatched release reports its own version" "$expected" "$("$BIN/hardev" --project ../project self version)"
  verify "the real unpatched release is the selected kernel" "$HARDEV_TEST_LEGACY_KERNEL" \
    "$("$BIN/hardev" --project ../project self path)"
  legacy_dry=$(HARDEV_DRY_RUN=1 "$BIN/hardev" --project ../project doctor --lane biz)
  case "$legacy_dry" in *"$HARDEV_TEST_LEGACY_KERNEL/bin/doctor.sh"*) ;;
    *) printf 'FAIL unpatched release dry run: %s\n' "$legacy_dry"; exit 1 ;; esac
  printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"
  old="$scratch/old-kernel"
  cp -R "$HARDEV_TEST_LEGACY_KERNEL" "$old"
  chmod -R u+w "$old"
  printf 'nested\t-\tnested.sh\t-\tno\tenv\tconf\t-\t\tfixture\n' >> "$old/bin/commands.tsv"
  printf 'inner\t-\tinner.sh\t-\tno\tenv\tconf\t-\t\tfixture\n' >> "$old/bin/commands.tsv"
  printf '#!/usr/bin/env bash\nexec hardev inner\n' > "$old/bin/nested.sh"
  printf '#!/usr/bin/env bash\nexec hardev self path\n' > "$old/bin/inner.sh"
  chmod +x "$old/bin/nested.sh" "$old/bin/inner.sh"
  printf '%s\n' "$old" > "$project/.claude/rotation/kernel.path"
  verify "an unpatched kernel child can call hardev by name" "$old" \
    "$(PATH="$BIN:$PATH" "$BIN/hardev" --project ../project nested)"
  printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"
  echo 'hardev_pin_self_test: real unpatched release passed'
fi
dry=$(HARDEV_DRY_RUN=1 "$BIN/hardev" --project ../project pinned-only run --lane biz -- 'two words' '')
case "$dry" in *"$pinned/bin/probe.sh"*) ;; *) printf 'FAIL forwarded dry run: %s\n' "$dry"; exit 1 ;; esac

ln -s "$pinned" "$scratch/alias"
printf '%s\n' "$scratch/alias" > "$project/.claude/rotation/kernel.path"
verify "an alias delegates to the pinned launcher" "$scratch/alias" "$(cd "$project" && "$BIN/hardev" self path)"
trace="$scratch/launches"
(cd "$project" && TEST_LAUNCH_TRACE="$trace" "$pinned/bin/hardev" self path >/dev/null)
verify "the same executable is entered once through an alias" entry "$(cat "$trace")"
verify "the pinned launcher ignores inherited depth when it runs locally" "$pinned" "$(
  HARDEV_HANDOFF_DEPTH=8 "$pinned/bin/hardev" --project "$project" self path
)"
verify "self override ignores an invalid inherited depth" "$(dirname "$BIN")" "$(
  HARDEV_HANDOFF_DEPTH=invalid HARDEV_KERNEL=self "$BIN/hardev" --project "$project" self path
)"
out=$(HARDEV_HANDOFF_DEPTH=invalid HARDEV_DRY_RUN=1 "$BIN/hardev" --project "$project" init --force)
case "$out" in *'exec '*'/init.sh --force') ;; *) printf 'FAIL init recovery: %s\n' "$out"; exit 1 ;; esac


printf '%s\n%s\n' "$pinned" ignored > "$project/.claude/rotation/kernel.path"
verify "an invalid inherited depth starts again on handoff" "$pinned" "$(HARDEV_HANDOFF_DEPTH=invalid "$BIN/hardev" --project ../project self path)"
rc=0
out=$(HARDEV_HANDOFF_DEPTH=99 "$BIN/hardev" --project ../project self path 2>&1) || rc=$?
verify "a numeric inherited depth over the limit exits 2" 2 "$rc"
case "$out" in *'kernel handoff loop'*) ;; *) printf 'FAIL handoff depth diagnostic: %s\n' "$out"; exit 1 ;; esac
verify "only the first pin line is used" "$pinned" "$("$BIN/hardev" --project ../project self path)"
refuse_pin() {
  local rc=0 output
  output=$("$BIN/hardev" --project ../project self path 2>&1) || rc=$?
  verify "invalid pin: $1" 2 "$rc"
  case "$output" in *"$1"*'hardev init --force'*) ;; *) printf 'FAIL pin diagnostic: %s\n' "$output"; exit 1 ;; esac
}
: > "$project/.claude/rotation/kernel.path"
refuse_pin 'empty first line'
printf '%s \n' "$pinned" > "$project/.claude/rotation/kernel.path"
refuse_pin 'surrounding whitespace'
printf '%s\n' relative > "$project/.claude/rotation/kernel.path"
refuse_pin 'absolute path'

wrapper="$scratch/wrapper"
mkdir -p "$wrapper/bin"
printf '#!/usr/bin/env bash\nexec "%s/hardev" "$@"\n' "$BIN" > "$wrapper/bin/hardev"
chmod +x "$wrapper/bin/hardev"
printf '%s\n' "$wrapper" > "$project/.claude/rotation/kernel.path"
python3 - "$BIN/hardev" "$project" <<'PYTHON'
import subprocess
import sys

run = subprocess.run([sys.argv[1], "--project", sys.argv[2], "self", "path"],
                     capture_output=True, text=True, timeout=8)
assert run.returncode == 2 and "kernel handoff loop" in run.stderr, run
PYTHON
printf '%s\n' "$scratch/missing" > "$project/.claude/rotation/kernel.path"
rc=0
out=$("$BIN/hardev" --project "$project" self path 2>&1) || rc=$?
verify "an invalid project pin is refused" 2 "$rc"
case "$out" in *'has no executable bin/hardev'*'hardev init --force'*) ;; *) printf 'FAIL invalid project pin diagnostic: %s\n' "$out"; exit 1 ;; esac
verify "self override uses the invoked launcher" "$(dirname "$BIN")" "$(
  HARDEV_KERNEL=self "$BIN/hardev" --project=../project self path
)"
"$BIN/hardev" --project ../project help >/dev/null 2>&1
"$BIN/hardev" --project ../project init --force >/dev/null
verify "init repairs a broken pin" "$(dirname "$BIN")" "$(cat "$project/.claude/rotation/kernel.path")"
printf '%s\n' "$scratch/missing" > "$project/.claude/rotation/kernel.path"
"$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart repairs a broken pin" "$(dirname "$BIN")" "$(cat "$project/.claude/rotation/kernel.path")"
printf '%s\n' "$pinned" > "$project/.claude/rotation/kernel.path"
"$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart keeps a usable source pin" "$pinned" "$(cat "$project/.claude/rotation/kernel.path")"
old_cache="$scratch/old-profile/plugins/cache/fixture/rotation/2.7.9"
new_cache="$scratch/new-profile/plugins/cache/fixture/rotation/2.7.10"
same_cache="$scratch/old-profile/plugins/cache/fixture/rotation/2.7.10"
other_market="$scratch/new-profile/plugins/cache/other/rotation/3.0.0"
mkdir -p "$old_cache/bin" "$new_cache/bin" "$same_cache/bin" "$other_market/bin"
cp "$pinned/bin/hardev" "$old_cache/bin/hardev"
cp "$pinned/bin/hardev" "$new_cache/bin/hardev"
cp "$pinned/bin/hardev" "$same_cache/bin/hardev"
cp "$pinned/bin/hardev" "$other_market/bin/hardev"
printf '%s\n' "$old_cache" > "$project/.claude/rotation/kernel.path"
CLAUDE_PLUGIN_ROOT="$new_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart refreshes a superseded plugin cache pin" "$new_cache" "$(cat "$project/.claude/rotation/kernel.path")"
CLAUDE_PLUGIN_ROOT="$new_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart keeps the active plugin cache pin" "$new_cache" "$(cat "$project/.claude/rotation/kernel.path")"
for other_root in "$same_cache" "$old_cache" "$other_market" "$(dirname "$BIN")"; do
  CLAUDE_PLUGIN_ROOT="$other_root" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
  verify "SessionStart keeps a usable pin against $other_root" "$new_cache" "$(cat "$project/.claude/rotation/kernel.path")"
done
missing_newer="$scratch/old-profile/plugins/cache/fixture/rotation/2.7.11"
missing_same="$scratch/missing-profile/plugins/cache/fixture/rotation/2.7.10"
for other_root in "$new_cache" "$other_market" "$(dirname "$BIN")"; do
  printf '%s\n' "$missing_newer" > "$project/.claude/rotation/kernel.path"
  CLAUDE_PLUGIN_ROOT="$other_root" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
  verify "SessionStart keeps a missing pin against $other_root" "$missing_newer" "$(cat "$project/.claude/rotation/kernel.path")"
done
printf '%s\n' "$missing_same" > "$project/.claude/rotation/kernel.path"
CLAUDE_PLUGIN_ROOT="$new_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart repairs a missing pin at the same version" "$new_cache" "$(cat "$project/.claude/rotation/kernel.path")"
missing_prerelease="$scratch/old-profile/plugins/cache/fixture/rotation/2.7.10-beta"
printf '%s\n' "$missing_prerelease" > "$project/.claude/rotation/kernel.path"
CLAUDE_PLUGIN_ROOT="$old_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart repairs a missing pin with an incomparable version" "$old_cache" "$(cat "$project/.claude/rotation/kernel.path")"
mkdir -p "$missing_prerelease"
printf '%s\n' "$missing_prerelease" > "$project/.claude/rotation/kernel.path"
CLAUDE_PLUGIN_ROOT="$new_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart preserves an existing pin with an incomparable version" "$missing_prerelease" "$(cat "$project/.claude/rotation/kernel.path")"
if [ "$(id -u)" -ne 0 ]; then
  prerelease_parent=$(dirname "$missing_prerelease")
  (
    trap 'chmod 700 "$prerelease_parent"' EXIT
    chmod 000 "$prerelease_parent"
    CLAUDE_PLUGIN_ROOT="$new_cache" "$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
  )
  verify "SessionStart preserves a pin it cannot inspect" "$missing_prerelease" "$(cat "$project/.claude/rotation/kernel.path")"
fi
mkdir -p "$project/local-release"
: > "$project/local-release/.rotation-release"
printf '%s\n' local-release > "$project/.claude/rotation/kernel.path"
"$BIN/hardev" --project ../project init --force >/dev/null
verify "init repairs a relative pin even if it has a release marker" "$(dirname "$BIN")" "$(cat "$project/.claude/rotation/kernel.path")"
printf '%s\n' local-release > "$project/.claude/rotation/kernel.path"
"$BIN/hardev" --project ../project hook session-start </dev/null >/dev/null
verify "SessionStart repairs a relative pin even if it has a release marker" "$(dirname "$BIN")" "$(cat "$project/.claude/rotation/kernel.path")"
printf '%s\n' 'hardev_pin_self_test: project delegation passed'
