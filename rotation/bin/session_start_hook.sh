#!/usr/bin/env bash
# SessionStart initializes or repairs the kernel path. A session resumed
# while a rotation is being managed also gets the recovery page.
# The marker is written when a rotation executor is started and removed
# when the manager goes idle on purpose.
set -u
. "$(dirname "$0")/help.sh" || exit 1
(refuse_options "$@") || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# a project on a release runs the release's copy of this hook (exec, nothing below runs here)
. "$SCRIPT_DIR/hook_release.sh"
. "$SCRIPT_DIR/lib.sh"
input=$(cat)

refresh_cache_pin() {
  python3 - "$1" "$2" "$3" <<'PY'
import os
import re
import sys

pattern = r"/plugins/cache/([^/]+)/rotation/([0-9]+)\.([0-9]+)\.([0-9]+)$"
old, new = (re.search(pattern, path.rstrip("/")) for path in sys.argv[1:3])
if not old:
    try:
        os.stat(sys.argv[1])
    except FileNotFoundError:
        sys.exit(0)
    except OSError:
        pass
    sys.exit(1)
if not new or old[1] != new[1]:
    sys.exit(1)
old_version, new_version = (tuple(map(int, pin.groups()[1:])) for pin in (old, new))
sys.exit(0 if old_version < new_version or (sys.argv[3] == "missing" and old_version == new_version) else 1)
PY
}

# preserve valid pins, including source checkouts; the file is replaced in one rename
if [ -d "$PROJECT_ROTATION_DIR" ]; then
  _kp="$PROJECT_ROTATION_DIR/kernel.path"
  _kdir=$(head -1 "$_kp" 2>/dev/null)
  case "$_kdir" in *[[:space:]]) _kdir="" ;; /*) ;; *) _kdir="" ;; esac
  _plugin_root=${CLAUDE_PLUGIN_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}
  _refresh=0
  if [[ "$_kdir" =~ /plugins/cache/[^/]+/rotation/[^/]+/*$ ]]; then
    _pin_state=usable
    [ -x "$_kdir/bin/hardev" ] || _pin_state=missing
    if refresh_cache_pin "$_kdir" "$_plugin_root" "$_pin_state"; then _refresh=1; fi
  elif [ ! -x "$_kdir/bin/hardev" ]; then
    _refresh=1
  fi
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
