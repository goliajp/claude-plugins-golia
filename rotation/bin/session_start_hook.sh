#!/usr/bin/env bash
# SessionStart initializes or repairs the kernel path. A session resumed
# while a rotation is being managed also gets the recovery page.
# The marker is written when a rotation executor is started and removed
# when the manager goes idle on purpose.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# a project on a release runs the release's copy of this hook (exec, nothing below runs here)
. "$SCRIPT_DIR/hook_release.sh"
. "$SCRIPT_DIR/lib.sh"
input=$(cat)

newer_cache_pin() {
  case "$1:$2" in */plugins/cache/*/rotation/*:*/plugins/cache/*/rotation/*) ;; *) return 1 ;; esac
  python3 - "$1" "$2" <<'PY'
import re
import sys

pattern = r"/plugins/cache/([^/]+)/rotation/([0-9]+)\.([0-9]+)\.([0-9]+)$"
old, new = (re.search(pattern, path.rstrip("/")) for path in sys.argv[1:])
same = old and new and old[1] == new[1]
sys.exit(0 if same and tuple(map(int, old.groups()[1:])) < tuple(map(int, new.groups()[1:])) else 1)
PY
}

# preserve valid pins, including source checkouts; the file is replaced in one rename
if [ -d "$PROJECT_ROTATION_DIR" ]; then
  _kp="$PROJECT_ROTATION_DIR/kernel.path"
  _kdir=$(head -1 "$_kp" 2>/dev/null)
  case "$_kdir" in *[[:space:]]) _kdir="" ;; /*) ;; *) _kdir="" ;; esac
  _plugin_root=${CLAUDE_PLUGIN_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}
  _refresh=0
  [ -x "$_kdir/bin/hardev" ] || _refresh=1
  if newer_cache_pin "$_kdir" "$_plugin_root"; then _refresh=1; fi
  if [ -z "$_kdir" ] || { [ "$_refresh" -eq 1 ] && [ ! -f "$_kdir/.rotation-release" ]; }; then
    printf '%s\n' "$_plugin_root" > "$_kp.tmp.$$" && mv -f "$_kp.tmp.$$" "$_kp"
  fi
fi
source=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1] or "{}").get("source") or "")' "$input" 2>/dev/null)
[ "$source" = resume ] || exit 0
[ -f "$MANAGER_ACTIVE_FILE" ] || exit 0
echo "== rotation manager was active when this session was last running ($(cat "$MANAGER_ACTIVE_FILE")) =="
bash "$SCRIPT_DIR/recover.sh" 2>&1
echo "== act on the last line above; re-arm watchdog.sh (run_in_background) once the executor is running =="
exit 0
