#!/usr/bin/env bash
#
# rotation kernel — run one of the project's adapter commands and hold it
# to its contract.
#
# The kernel does not know how a gate, a pre-flight, a close segment or a
# bench is run. project.sh registers one command for each
# (ROTATION_GATE_CMD, ROTATION_PREFLIGHT_CMD, ROTATION_CLOSE_SEGMENT_CMD,
# ROTATION_BENCH_CMD; the contract is the README adapter command contract), and this is
# the kernel's one call site. The arguments pass through unchanged, stdout
# is shown as it comes. A command that exits 0 has claimed success, and the
# claim must be on record: the terminal line its contract names must be in
# its output, and the events its contract names must have been appended to
# events.jsonl while it ran. A claim without the record exits 64 — the hole
# the close planner would otherwise find later as "no gate.end", found now.
# Any non-zero exit is the command's own and passes through untouched (a
# gate with F>0, a dead ssh, a usage error): only success is checked.
# A gate that exits 3 or more (did not finish: 255 the ssh dropped) and wrote
# no gate.end gets one remote.lost per runner job of the run with no recorded
# end (gate_lost.py): its end is unknown, and `gate --collect` records it once
# the job has ended. If it did write a gate.end with failures, a WARN line on
# stderr names the contract it broke.
#
# usage: adapter_run.sh gate|preflight|close-segment|bench [args...]
#   gate           <sha> ...              line `N pass / F fail / S skip`; events remote.start gate.end remote.end
#   preflight      [-q] ...               line `PREFLIGHT PASS` (`PREFLIGHT FAIL: …` exits 1); event preflight.end
#   close-segment  <head> <segment> ...   events remote.start remote.end
#   bench          <sha> [segments] ...   events remote.start remote.end
#   gate --collect <sha>                  no job is run: the gate.end (and remote.end) of a gate that ended on its
#                                         runner after the session holding its ssh died, from the project's
#                                         ROTATION_GATE_COLLECT_CMD (gate_collect.sh; its exit codes are its own:
#                                         0 F = 0 · 1 F > 0 · 2..12 refused, nothing recorded); the batch check
#                                         and the arbiter get the full sha of the gate.end it appended
#
# Every gate run records gate.exit (exit{sha,rc}: the sha as given, or the exported full sha, and the command's
# exit) after the command ends; `gate --collect` refuses a run whose recorded exit is 0, 1 or 2.
#
# A gate gets the gated commit exported clean (gate_export.sh) when rotation.conf sets ROTATION_GATE_EXPORT=1 (off by default until the project's gate command syncs ROTATION_GATE_TREE): the
# command runs with ROTATION_GATE_TREE (the exported tree, to sync instead of the main tree) and ROTATION_GATE_SHA (the
# full sha), gate.export records them before it starts, and the tree is removed when it ends.
#
# After the run, arbiter.sh judges the round's steps whose commit the run covers (its lines on stderr, prefixed
# `arbiter: `); 64, 75, 124 and 255 are read as the environment's failure, not the step's.
#
# exit: the command's exit code · 2 usage, command not registered or not a file, a gate sha that names no commit ·
#       1 the gate's commit could not be exported · 64 exit 0 without the record

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

[ "$#" -ge 1 ] || { echo "usage: adapter_run.sh gate|preflight|close-segment|bench [args...] | gate --collect <sha>" >&2; exit 2; }
WHAT=$1
shift
# a finished gate whose end was never recorded: collected, not run. The arbiter and the batch check follow a
# collected gate as they follow a gate that ran; a refusal recorded nothing for them to read
if [ "$WHAT" = gate ] && [ "${1:-}" = --collect ]; then
  shift
  before=0
  [ -f "$EVENTS_LOG" ] && before=$(wc -l < "$EVENTS_LOG" | tr -d ' ')
  bash "$SCRIPT_DIR/gate_collect.sh" "$@"
  rc=$?
  case "$rc" in
    0|1)
      # collected only when a gate.end was appended; its full sha, not the prefix given, goes on downstream
      FULL=$(tail -n +"$(( before + 1 ))" "$EVENTS_LOG" 2>/dev/null | python3 -c '
import json, sys
sha = ""
for l in sys.stdin:
    try:
        e = json.loads(l)
    except ValueError:
        continue
    if isinstance(e, dict) and e.get("kind") == "gate.end" and isinstance(e.get("gate"), dict) and e["gate"].get("via") == "collect":
        sha = e["gate"].get("sha") or ""
print(sha)')
      [ -n "$FULL" ] || { echo "adapter_run: gate --collect exited $rc and appended no gate.end: an internal error, not a result" >&2; exit 2; }
      [ "$rc" -ne 0 ] || bash "$SCRIPT_DIR/trig_gate.sh" --commits 2>&1 | sed 's/^/batch-check: /' >&2
      bash "$SCRIPT_DIR/arbiter.sh" --after gate --rc "$rc" --sha "$FULL" 2>&1 | sed 's/^/arbiter: /' >&2 || true ;;
  esac
  exit "$rc"
fi
case "$WHAT" in
  gate)          VAR=ROTATION_GATE_CMD;          LINE='[0-9]+ pass / [0-9]+ fail / [0-9]+ skip'; KINDS="remote.start gate.end remote.end" ;;
  preflight)     VAR=ROTATION_PREFLIGHT_CMD;     LINE='^PREFLIGHT PASS';                        KINDS="preflight.end" ;;
  close-segment) VAR=ROTATION_CLOSE_SEGMENT_CMD; LINE='';                                       KINDS="remote.start remote.end" ;;
  bench)         VAR=ROTATION_BENCH_CMD;         LINE='';                                       KINDS="remote.start remote.end" ;;
  *) echo "adapter_run: unknown command '$WHAT' (gate | preflight | close-segment | bench)" >&2; exit 2 ;;
esac
eval "CMD=\${$VAR:-}"
if [ -z "$CMD" ]; then
  echo "adapter_run: $VAR is not registered in project.sh" >&2
  exit 2
fi
if [ ! -f "$CMD" ]; then
  echo "adapter_run: $VAR=$CMD is not a file" >&2
  exit 2
fi

before=0
[ -f "$EVENTS_LOG" ] && before=$(wc -l < "$EVENTS_LOG" | tr -d ' ')
OUT=$(mktemp)
EXPORT_PARENT=""
trap 'rm -f "$OUT"; [ -z "$EXPORT_PARENT" ] || rm -rf "${EXPORT_PARENT:?}"' EXIT
if [ "$WHAT" = gate ] && [ "${ROTATION_GATE_EXPORT:-0}" = 1 ]; then
  [ -n "${1:-}" ] || { echo "usage: adapter_run.sh gate <sha> ..." >&2; exit 2; }
  EXPORT_PARENT=$(mktemp -d "${TMPDIR:-/tmp}/rotation-gate.XXXXXX")
  exp=$(bash "$SCRIPT_DIR/gate_export.sh" "$1" "$EXPORT_PARENT"); erc=$?
  [ "$erc" -eq 0 ] || { echo "adapter_run: gate: the commit '$1' was not exported (gate_export.sh exit $erc); the gate did not run" >&2; exit "$erc"; }
  IFS=$'\t' read -r ROTATION_GATE_SHA ROTATION_GATE_TREE exp_files <<<"$exp"
  export ROTATION_GATE_SHA ROTATION_GATE_TREE
  autorun_record_event gate.export "export=raw:$(python3 -c 'import json,sys; print(json.dumps({"sha": sys.argv[1], "tree": sys.argv[2], "files": int(sys.argv[3]), "also": sys.argv[4].split()}))' \
    "$ROTATION_GATE_SHA" "$ROTATION_GATE_TREE" "$exp_files" "${ROTATION_GATE_ALSO:-}")"
fi
bash "$CMD" "$@" | tee "$OUT"
rc=${PIPESTATUS[0]}
# the gate command's exit, on record for `gate --collect`: a run that finished (0, 1, 2) is not collected
if [ "$WHAT" = gate ]; then
  autorun_record_event gate.exit "exit=raw:$(python3 -c 'import json,sys; print(json.dumps({"sha": sys.argv[1] or None, "rc": int(sys.argv[2])}))' \
    "${ROTATION_GATE_SHA:-${1:-}}" "$rc")"
fi
# the arbiter reads the run's events for the steps whose commit it covers; its line goes to stderr and it never
# changes this script's exit code
case "$WHAT" in preflight) ARB_SHA=$(autorun_git_head) ;; *) ARB_SHA=${1:-} ;; esac
arbiter() { bash "$SCRIPT_DIR/arbiter.sh" --after "$WHAT" --rc "$1" ${ARB_SHA:+--sha "$ARB_SHA"} 2>&1 | sed 's/^/arbiter: /' >&2 || true; }
# a gate that did not finish (exit >= 3: the ssh dropped, the end marker was not read) has no result: its runner
# jobs with no recorded end are lost, not failed, and are collected from their logs once they end
if [ "$WHAT" = gate ] && [ "$rc" -ge 3 ]; then
  n=0
  while IFS= read -r -u 3 job; do
    [ -n "$job" ] || continue
    bash "$SCRIPT_DIR/event.sh" remote.lost "remote=raw:$job" >/dev/null </dev/null && n=$((n + 1))
  done 3<<<"$(python3 "$SCRIPT_DIR/gate_lost.py" "$EVENTS_LOG" "$before" "$rc")"
  [ "$n" -eq 0 ] || echo "adapter_run: gate exited $rc: the end of $n runner job(s) was not obtained, recorded remote.lost; once the job has ended: adapter_run.sh gate --collect ${1:-<sha>}" >&2
fi
[ "$rc" -eq 0 ] || { arbiter "$rc"; exit "$rc"; }

missing=()
if [ -n "$LINE" ] && ! grep -qE -- "$LINE" "$OUT"; then
  missing+=("line /$LINE/")
fi
for kind in $KINDS; do
  if ! [ -f "$EVENTS_LOG" ] || ! tail -n +"$(( before + 1 ))" "$EVENTS_LOG" | grep -qF "\"kind\":\"$kind\""; then
    missing+=("event $kind")
  fi
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "adapter_run: $WHAT ($VAR) exited 0 without its record: ${missing[*]} — the kernel cannot credit this run" >&2
  arbiter 64
  exit 64
fi
# what the round's commits have got so far (TRIG-10 / TRIG-11 / TRIG-12), said at the commit and not at the close;
# advisory here: the exit code stays the command's
case "$WHAT" in
  gate|preflight) bash "$SCRIPT_DIR/trig_gate.sh" --commits 2>&1 | sed 's/^/batch-check: /' >&2 ;;
esac
arbiter 0
exit 0
