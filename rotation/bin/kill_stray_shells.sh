#!/bin/bash
# kill_stray_shells.sh — rotation-close hard invariant (set by the operator,
# 2026-08-02): when a rotation ends, every child process the round
# started must be dead. No watcher, poller, sleeper, or remote-wait shell
# may survive into the next rotation.
#
# Mechanism: the round registers the shells it starts —
#   event.sh process.start process.pid=int:$$ process.what=<label>
# at the top of a background command ($$ there is the Bash-tool shell, the
# direct child of the Claude Code process), and process.end for one that
# finished on its own. The reaper reads this round's registrations from the
# events log and ends every registered pid still alive, with its subtree.
# Nothing else is touched: a shell nobody registered is not the reaper's to
# end. The earlier reaper walked the whole Claude Code process tree and ended
# every Bash-tool shell under it; in manager mode the manager, the executor,
# its workers and any harness agent share that one process, and on 2026-10-02
# the walk took down the manager's watchdog (exit 144), another agent's
# pre-flight chain and three workers' remote links.
#
# Guards: a registered pid is ended only when it is alive, still the process
# that registered it, and a descendant of the CLI process this script runs
# under; the chain this script runs under is never a victim. A registration
# whose pid is empty, not a number, 0 or 1 is REFUSED. A pid whose process
# started after its registration (ts + 1 s, the rule the watchdog uses) was
# handed to another process since: REUSED, left alone. One outside the session
# is STALE, left alone. Every registration is checked first, and each pid
# that passed is listed with its descendants then; only that list is ended,
# nothing is looked up again. A registration whose label starts with
# "watchdog" is the manager's watchdog: it spans rounds and is never ended here.
#
# Runner jobs: in session mode, every remote.start of this round with no end
# that registered remote.pid (remote_run.sh does) is ended on its runner by
# that pid and its descendants, after the pid's start time is checked
# (remote_kill.py builds the command). Nothing on a runner is ever selected
# by a command-line pattern: the runner is shared, and on 2026-10-03 a
# pattern meant for one project's orphans matched another session's batch
# launcher and took 22 of its 30 jobs down. ROTATION_REAP_REMOTE_CMD, the
# project's pattern reap of earlier kernels, is no longer run; a job without
# a registered pid is left for a person to confirm.
# A lost job (remote.lost) is spared: its result is still collectable, and a
# SPARE line says so; once it is collected (its gate.end ends it) or given up
# (remote.abandon, recorded by the manager) the next close ends it as above.
# The local shell that held its dropped ssh is a registered pid like any other.
# Manager mode (manager.active in the state directory): the runner reap is
# skipped and said so; registered local pids are still reaped, they are this
# round's own.
#
# Inputs (set by trigger.sh): ROTATION_STATE_DIR, ROTATION_EVENTS_LOG (default
# <state>/events.jsonl; HARDEV_EVENTS_LOG wins), ROTATION_REAP_ROTATION_ID
# (the round whose registrations count; empty = every registration in the log).
#
# Exit 0 + "CLEAN" when no registered process is alive; exit 0 + KILL lines
# and a REAPED count otherwise; STALE lines for registrations that no longer
# name a process of this session. Exit 1 only when no supported CLI ancestor is
# found (not run from within a session — refuse rather than guess), unless
# ROTATION_REAP_OPERATOR=1 (the operator's manual close): then LEFT lines for the
# registrations still alive, nothing killed, exit 0.

set -u

. "$(dirname "$0")/vcs.sh"
rotation_vcs_select "$(dirname "$0")"
state_dir="${ROTATION_STATE_DIR:-$("$ROTATION_VCS_BIN" -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null)/.claude/rotation-state}"
events="${HARDEV_EVENTS_LOG:-${ROTATION_EVENTS_LOG:-$state_dir/events.jsonl}}"
rid="${ROTATION_REAP_ROTATION_ID:-}"
manager=0
[ -e "$state_dir/manager.active" ] && manager=1

me=$$
ancestors=" $me "
session_pid=""
p=$me
while [ -n "$p" ] && [ "$p" != "0" ] && [ "$p" != "1" ]; do
  cmd=$(ps -p "$p" -o comm= 2>/dev/null)
  case "${cmd##*/}" in
    codex) session_pid=$p; break ;;
  esac
  case "$cmd" in
    *claude*) session_pid=$p; break ;;
  esac
  p=$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')
  ancestors="$ancestors$p "
done

# The operator's terminal (trigger.sh manual sets ROTATION_REAP_OPERATOR=1) is not inside a session and has
# no session shells of its own to reap: the registrations still alive are named and left alone, and the
# close goes on. `manual` needs a terminal and this script needed a session, so no manual close could
# pass (2026-11-11). Without the variable the refusal stands.
operator=0
if [ -z "$session_pid" ]; then
  if [ "${ROTATION_REAP_OPERATOR:-0}" != 1 ]; then
    echo "NO_SESSION_ANCESTOR — not inside a Claude Code or Codex session, refusing"
    exit 1
  fi
  operator=1
fi

# this round's registrations: process.start pids without a process.end, as `<state><TAB><pid><TAB><what>…`:
# ok (alive and still the registered process), refused (not a usable pid), reused (<registered at>, <started>)
registered=$(python3 - "$events" "$rid" "$(dirname "$0")" <<'PY'
import json, os, sys
path, rid = sys.argv[1], sys.argv[2]
sys.path.insert(0, sys.argv[3])
from proc_lib import same_process, started_text
if not os.path.isfile(path):
    sys.exit(0)
live, refused = {}, []
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if rid and e.get("rotationId") != rid:
        continue
    proc = e.get("process") if isinstance(e.get("process"), dict) else {}
    pid = proc.get("pid")
    what = " ".join(str(proc.get("what") or "").split())
    usable = isinstance(pid, int) and not isinstance(pid, bool) and pid > 1
    if e.get("kind") == "process.start":
        # the manager's watchdog registers itself in the lane it watches and outlives the round by design
        if what.startswith("watchdog"):
            continue
        if not usable:
            refused.append((json.dumps(pid), what))
            continue
        live[pid] = (what, e.get("ts") or 0, e.get("at") or e.get("ts"))
    elif e.get("kind") == "process.end" and usable:
        live.pop(pid, None)
for pid, what in refused:
    print("refused\t%s\t%s" % (pid, what))
for pid, (what, ts, at) in live.items():
    same = same_process(pid, ts)
    if same:
        print("ok\t%d\t%s" % (pid, what))
    elif same is False:
        print("reused\t%d\t%s\t%s\t%s" % (pid, what, at, started_text(pid)))
PY
)

if [ "$operator" -eq 1 ]; then
  left=0
  while IFS=$'\t' read -r state pid what _; do
    [ "$state" = ok ] || continue
    kill -0 "$pid" 2>/dev/null || continue
    echo "LEFT $pid: registered as '$what', alive; not reaped from the operator's terminal"
    left=$((left + 1))
  done <<EOF_REG
$registered
EOF_REG
  echo "OPERATOR — outside a CLI session: nothing reaped, $left registered process(es) left alone"
  exit 0
fi

descendants() {
  local pid=$1 c
  case "$pid" in ''|0|1|*[!0-9]*) return ;; esac
  for c in $(pgrep -P "$pid" 2>/dev/null); do
    echo "$c"
    descendants "$c"
  done
}

under_session() {
  local p=$1
  while [ -n "$p" ] && [ "$p" != "0" ] && [ "$p" != "1" ]; do
    [ "$p" = "$session_pid" ] && return 0
    p=$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')
  done
  return 1
}

# check: every registration, and the processes to end listed once; nothing is ended yet
victims=""
while IFS=$'\t' read -r state pid what at started; do
  case "$state" in
    refused) echo "REFUSED $pid: registered as '$what'; not a process id (empty, not a number, 0 or 1), nothing ended"; continue ;;
    reused) echo "REUSED $pid (registered $at, now started $started): registered as '$what', another process has the pid now, left alone"; continue ;;
    ok) ;;
    *) continue ;;
  esac
  case "$ancestors" in *" $pid "*) continue ;; esac
  kill -0 "$pid" 2>/dev/null || continue
  if ! under_session "$pid"; then
    echo "STALE $pid: registered as '$what' but not under session pid $session_pid, left alone"
    continue
  fi
  victims="$victims $pid $(descendants "$pid" | tr '\n' ' ')"
done <<EOF
$registered
EOF

# end: only the listed processes
killed=0
for victim in $victims; do
  case "$ancestors" in *" $victim "*) continue ;; esac
  line=$(ps -p "$victim" -ww -o command= 2>/dev/null | cut -c1-140)
  [ -z "$line" ] && continue
  echo "KILL $victim: $line"
  kill "$victim" 2>/dev/null
  killed=$((killed + 1))
done

[ -z "${ROTATION_REAP_REMOTE_CMD:-}" ] || echo "IGNORED ROTATION_REAP_REMOTE_CMD: runner jobs are ended only by their registered remote.pid"
if [ "$manager" -eq 1 ]; then
  echo "SKIP remote reap: manager mode ($state_dir/manager.active): the session process is shared, only registered pids were reaped"
else
  # best-effort: an unreachable runner or a pid that is no longer the job's never blocks the close
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    case "$cmd" in "SPARE "*) echo "$cmd"; continue ;; esac
    echo "REMOTE $(sh -c "$cmd" 2>&1 | tail -1)"
  done <<EOF
$(python3 "$(dirname "$0")/remote_kill.py" "$events" "$rid")
EOF
fi

if [ "$killed" -eq 0 ]; then
  echo "CLEAN: no registered process of this round alive under session pid $session_pid"
else
  echo "REAPED $killed registered process(es) under session pid $session_pid"
fi
exit 0
