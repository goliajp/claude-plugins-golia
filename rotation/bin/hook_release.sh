# rotation kernel — run a hook from the project's release, not from the plugin root.
#
# Source before loading lib.sh. If the caller already read stdin, feed the original bytes back verbatim:
#   . "$(cd "$(dirname "$0")" && pwd)/hook_release.sh"
#
# Claude Code runs the hooks from CLAUDE_PLUGIN_ROOT, a working tree: a branch switched or a file edited there would
# reach every session at once. When the project's .claude/rotation/kernel.path names a release (a directory with
# .rotation-release, the pointer included, see kernel_release.sh) that holds the same-named script, and that release
# is not the directory this script runs from, the hook execs the release's script with the same arguments,
# environment and the bytes on stdin. ROTATION_HOOK_REEXEC=1 marks the second run, which never re-execs again.
# Otherwise the hook runs in place.
#
# The project is ROTATION_PROJECT_DIR, else the nearest directory upward from the cwd with
# .claude/rotation/kernel.path: a subdirectory of the repository and a worktree kept inside it (.claude/worktrees,
# .tmp/worktrees) both reach the main tree's file, without starting git or alt.

# shellcheck shell=bash

if [ -z "${ROTATION_HOOK_REEXEC:-}" ]; then
  _hr_dir=${ROTATION_PROJECT_DIR:-$PWD}
  _hr_kp=""
  while :; do
    if [ -f "$_hr_dir/.claude/rotation/kernel.path" ]; then _hr_kp="$_hr_dir/.claude/rotation/kernel.path"; break; fi
    [ -z "${ROTATION_PROJECT_DIR:-}" ] && [ "$_hr_dir" != / ] || break
    _hr_dir=$(dirname "$_hr_dir")
  done
  _hr_rel=""
  [ -z "$_hr_kp" ] || _hr_rel=$(head -1 "$_hr_kp" 2>/dev/null)
  case "$_hr_rel" in *[[:space:]]) _hr_rel="" ;; /*) ;; *) _hr_rel="" ;; esac
  _hr_name=$(basename "$0")
  if [ -n "$_hr_rel" ] && [ -f "$_hr_rel/.rotation-release" ] && [ -f "$_hr_rel/bin/$_hr_name" ] \
    && [ "$(cd -P "$_hr_rel/bin" && pwd -P)" != "$(cd -P "$(dirname "$0")" && pwd -P)" ]; then
    if [ "$_hr_name" = dispatch_hook.sh ] && [ "${sonnet:-false}" = true ] &&
      ! grep -q $'^worker-sonnet\t' "$_hr_rel/roles.tsv"; then
      deny_unchecked_sonnet
      exit 0
    fi
    ROTATION_HOOK_REEXEC=1 exec bash "$_hr_rel/bin/$_hr_name" "$@"
  fi
  unset _hr_dir _hr_kp _hr_rel _hr_name
fi
