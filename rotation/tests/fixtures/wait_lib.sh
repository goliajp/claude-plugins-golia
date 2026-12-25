# shellcheck shell=bash
# Waits that run in the background under a caller of their own, for the self-tests of how a wait ends and what it costs.
# best_helper_lib.sh and work_lib.sh are sourced first.

# called <name> <interval> [dispatch]: a session (a shell that goes by the name of the CLI) starts a shell that starts
# the wait. The output goes through a pipe whose reader dies with the session, then to $TMP/<name>.out; <name>.pids has
# the pids of the wait, its parent and the session, <name>.rc the exit code of a wait whose parent outlived it. Returns
# once the wait has asked marspot or said that it does not
called() {
  local name=$1 ident=${3:-$ID} cli i=0
  cli=claude; [ "$MANAGER" = claude ] || cli=codex
  mkdir -p "$TMP/cli"
  [ -e "$TMP/cli/$cli" ] || ln -s /bin/bash "$TMP/cli/$cli"
  rm -f "${TMP:?}/${name:?}.pids" "${TMP:?}/${name:?}.pipe" "${TMP:?}/${name:?}.out" "${TMP:?}/${name:?}.rc"
  mkfifo "$TMP/$name.pipe"
  : > "$TMP/$name.out"
  cat > "$TMP/$name.session.sh" <<SH
cat "$TMP/$name.pipe" > "$TMP/$name.out" &
echo \$! > "$TMP/$name.reader"
bash "$TMP/$name.parent.sh" > "$TMP/$name.pipe" 2>&1
exit \$?
SH
  {
    declare -p MANAGER REPO STATE CONF THREAD BIN
    declare -f run
    echo "run bash -c 'echo \"\$\$ \$PPID\" > \"$TMP/$name.pids\"; exec \"$BIN/hardev\" agent wait $ident --interval $2'"
    echo "echo \$? > \"$TMP/$name.rc\""
  } > "$TMP/$name.parent.sh"
  (unset CLAUDE_PID; exec "$TMP/cli/$cli" "$TMP/$name.session.sh" 2>/dev/null) &
  echo $! > "$TMP/$name.session"
  disown $!
  until grep -q "helper wait $ident" "$EV" && [ -s "$TMP/$name.pids" ] \
    && waiting_pid "$(cut -d' ' -f1 "$TMP/$name.pids")" || [ $i -gt 100 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 0.5  # its first look at marspot's list
}
waiting_pid() {
  python3 - "$EV" "$1" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    sys.exit(not any((e.get("process") or {}).get("pid") == int(sys.argv[2]) for e in map(json.loads, f)))
PY
}
# drop <name> <parent | session>: kill that caller, and the reader of the wait's output
drop() {
  local victim
  if [ "$2" = parent ]; then victim=$(cut -d' ' -f2 "$TMP/$1.pids"); else victim=$(cat "$TMP/$1.session"); fi
  kill -9 "$victim" "$(cat "$TMP/$1.reader")"
}
until_true() { local i=0; until eval "$2"; do [ $i -lt $(($1 * 10)) ] || return 1; sleep 0.1; i=$((i + 1)); done; }
# over <name> [seconds]: whether the wait has ended by then
over() { if until_true "${2:-5}" "! kill -0 $(cut -d' ' -f1 "$TMP/$1.pids") 2>/dev/null"; then echo yes; else echo no; fi; }
# whatever a failed case left running
put_down() {
  local f
  for f in "$TMP"/*.pids; do [ ! -f "$f" ] || kill -9 "$(cut -d' ' -f1 "$f")" 2>/dev/null; done
}
trap 'put_down; rm -rf "${TMP:?}"' EXIT
