#!/usr/bin/env bash
#
# rotation kernel — run one job on a runner over a held ssh and record its
# remote.start with the pid it runs under there, so the job can later be
# ended by that pid and nothing else (remote_kill.py builds the command;
# recover.sh prints it, the trigger's reaper runs it).
#
# The runner's login shell first prints `ROTATION_REMOTE_PID=<pid> <start>`
# and then runs <command>. <pid> is that shell, the process sshd started for
# this connection: it runs <command> as its children or becomes it when the
# shell execs the last command, so everything the job starts is under <pid>.
# <start> is the shell's `ps -o lstart`, kept so a pid the runner later hands
# to another process is never taken for this job. A wrapper such as
# `bench-lock heavy <cmd>` sits in that tree and runs <cmd> as its own child,
# holding the lock fd there; ending the job means ending the tree, not one
# pid. A process that leaves the tree by itself (reparented after its parent
# died, or a new session) is not covered and stays the job's own to reap.
#
# remote.start is appended when that line arrives, with the fields given plus
# remote.host=<host>, remote.pid, remote.pidStart and remote.launcher (this
# script's pid: it holds the ssh, so once it is gone the job has no local end
# and recover.sh marks it `orphan?`). Every other line passes through as it
# comes. The project supplies host and command (its adapter commands call
# this through the .claude/rotation/remote_run.sh shim).
#
# A gate job is wrapped when rotation.conf sets ROTATION_GATE_WRAP=1 (read from the conf only), the gate run's
# ROTATION_GATE_RUN (32 hex) and ROTATION_GATE_SHA (40 hex) are inherited from adapter_run.sh gate, the fields give
# remote.kind=gate or gate-<platform>, remote.sha= equal to ROTATION_GATE_SHA and remote.log= an absolute or ~/ path
# of [A-Za-z0-9._/+-], and descriptor 198 is the run's liveness lock (the job is started inside the launcher's
# tree). The runner then creates its own file <remote.log>.rotation-<token>-<kind> exclusively (noclobber: an
# existing path is never written, the job is not started and ssh returns 73), writes its first line
# `ROTATION-RUN <token> kind=<kind> sha=<sha>`, runs <command> in a subshell with stdout and stderr appended to it,
# writes its last line `ROTATION-END <token> rc=<the command's exit>`, copies the file to the ssh stream and exits
# with the command's status. remote.start gets remote.wrapped=true and remote.runLog=<that file>. With the switch
# off, no token, or a kind that is not a gate's, the remote text is what it was before; a gate job that fails
# another condition runs unwrapped with a `not collectable` line on stderr. ssh never inherits descriptor 198.
#
# usage: remote_run.sh <host> <command> <remote.start field>...
#   <command>  what `ssh <host> <command>` would run
#   fields     as event.sh takes them: remote.kind= remote.log= [remote.sha= remote.marker=]
#
# exit: ssh's exit code (255 = the link died; the job may still be running) ·
#       2 usage · 65 ssh exited 0 but no pid line came back (nothing recorded) · 73 (a wrapped job) its file exists or
#       cannot be created, the job was not started (nothing recorded)

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# the conf (ROTATION_GATE_WRAP is a conf-only key) and the state directory of the run's liveness lock
. "$SCRIPT_DIR/lib.sh"

[ "$#" -ge 3 ] || { echo "usage: remote_run.sh <host> <command> <remote.start field>..." >&2; exit 2; }
HOST=$1
CMD=$2
shift 2
case "$HOST" in ''|-*|*[!A-Za-z0-9._@-]*) echo "remote_run: '$HOST' is not a plain host name" >&2; exit 2 ;; esac
for f in "$@"; do
  # refused before the job starts: remote.start would be, once it runs
  case "$f" in *=*) ;; *) echo "remote_run: '$f' is not a <key>=<value> field" >&2; exit 2 ;; esac
  case "$f" in remote.host=*|remote.pid=*|remote.pidStart=*|remote.launcher=*|remote.wrapped=*|remote.runLog=*)
    echo "remote_run: $f is set by remote_run.sh, not by the caller" >&2; exit 2 ;;
  esac
done

# sh, bash and zsh all split the unquoted command substitution, and "$*" joins it back with single spaces
PRELUDE='set -- $(ps -o lstart= -p $$); echo "ROTATION_REMOTE_PID=$$ $*"'
LAUNCHER=$$
SEEN=$(mktemp)
trap 'rm -f "${SEEN:?}"' EXIT

TEXT="$PRELUDE; $CMD"
EXTRA=()
KIND= RSHA= RLOG=
for f in "$@"; do
  case "$f" in
    remote.kind=*) KIND=${f#*=} ;;
    remote.sha=*) RSHA=${f#*=} ;;
    remote.log=*) RLOG=${f#*=} ;;
  esac
done
if [ "${ROTATION_GATE_WRAP:-0}" = 1 ] \
  && [[ ${ROTATION_GATE_RUN:-} =~ ^[0-9a-f]{32}$ ]] \
  && [[ ${ROTATION_GATE_SHA:-} =~ ^[0-9a-f]{40}$ ]] \
  && [[ $KIND =~ ^gate(-[A-Za-z0-9._-]+)?$ ]]; then
  T=$ROTATION_GATE_RUN
  LIVE="$STATE_DIR/gate-run/$T.live"
  why=""
  python3 "$SCRIPT_DIR/gate_live.py" launch "$LIVE"
  case $? in
    0)
      if [ "$RSHA" != "$ROTATION_GATE_SHA" ]; then
        why="remote.sha=$RSHA is not ROTATION_GATE_SHA=$ROTATION_GATE_SHA"
      elif ! [[ $RLOG =~ ^(/|~/)[A-Za-z0-9._/+-]+$ ]]; then
        why="remote.log=$RLOG is not an absolute or ~/ path of [A-Za-z0-9._/+-]"
      fi ;;
    2) why="outside the launcher tree (descriptor 198 is not the run's liveness lock)" ;;
    *)
      rm -f "${LIVE:?}"
      echo "remote_run: cannot record the launch attempt; the job was not started" >&2
      exit 2 ;;
  esac
  if [ -n "$why" ]; then
    echo "remote_run: gate job not collectable: $why" >&2
  else
    RUNLOG="$RLOG.rotation-$T-$KIND"
    # the job's command, single-quoted for the remote shell
    quote="'"
    escaped="'\\''"
    Q=${CMD//$quote/$escaped}
    TEXT="rotation_l=$RUNLOG; mkdir -p \"\$(dirname \"\$rotation_l\")\" && [ ! -e \"\$rotation_l\" ] && [ ! -L \"\$rotation_l\" ] && ( set -C; printf 'ROTATION-RUN %s kind=%s sha=%s\\n' $T $KIND $ROTATION_GATE_SHA > \"\$rotation_l\" ) || { echo \"remote_run: the log \$rotation_l exists or cannot be created; the job was not started\" >&2; exit 73; }; $PRELUDE; rotation_c='$Q'; ( eval \"\$rotation_c\" ) >> \"\$rotation_l\" 2>&1; rotation_rc=\$?; printf '\\nROTATION-END %s rc=%s\\n' $T \"\$rotation_rc\" >> \"\$rotation_l\"; cat \"\$rotation_l\"; exit \"\$rotation_rc\""
    EXTRA=("remote.wrapped=raw:true" "remote.runLog=$RUNLOG")
  fi
fi

# descriptor 198 (a gate run's liveness lock) is not handed to ssh: a connection that outlives the gate would hold it
ssh "$HOST" "$TEXT" 198>&- | {
  while IFS= read -r line; do
    case "$line" in
      ROTATION_REMOTE_PID=*)
        rec=${line#ROTATION_REMOTE_PID=}
        pid=${rec%% *}
        start=${rec#* }
        case "$pid" in
          ''|*[!0-9]*) echo "remote_run: unreadable pid line from $HOST: $line" >&2 ;;
          *)
            "$SCRIPT_DIR/event.sh" remote.start "$@" "remote.host=$HOST" "remote.pid=int:$pid" \
              "remote.pidStart=$start" "remote.launcher=int:$LAUNCHER" ${EXTRA[@]+"${EXTRA[@]}"} >/dev/null && echo "$pid" > "$SEEN" ;;
        esac
        break ;;
    esac
    printf '%s\n' "$line"
  done
  cat
}
rc=${PIPESTATUS[0]}
if [ "$rc" -eq 0 ] && [ ! -s "$SEEN" ]; then
  echo "remote_run: $HOST ran the job but no pid line was recorded; remote.start is missing" >&2
  exit 65
fi
exit "$rc"
