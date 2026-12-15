# rotation kernel — common bash helpers.
# CARVE-OUT: shared shell library for the rotation kernel
#
# Source me, don't run me:
#   . "$(dirname "$0")/lib.sh"
#
# Conventions:
#   - All paths absolute; never trust CWD (the kernel may be invoked from
#     anywhere — Stop hook, agent turn, operator shell).
#   - Zero external deps beyond macOS-built-in (python3 / shasum / git /
#     date / awk), or alt in place of git (vcs.sh). No jq, no perl one-liners.
#   - Functions return strings via stdout; errors via stderr; exit codes
#     reserved for callers that explicitly opt in.
#   - The kernel knows no project. Everything project-specific arrives
#     through two files in the project's `.claude/rotation/`: `project.sh`
#     (commands and directories, sourced) and `rotation.conf` (plain
#     key=value: the thresholds, axes, stamp list, rules table). The kernel
#     itself lives in the plugin directory; the project reaches it through
#     the two-line shims `init.sh` writes beside those two files.

# shellcheck shell=bash

set -u

# the environment the caller handed in, before project.sh and rotation.conf export their values: the --all modes
# (lane_lib.sh autorun_run_all) start each lane from it, or a lane would inherit the previous lane's exports
: "${_ROTATION_ENTRY_EXPORTS=$(export -p)}"

ROTATION_KERNEL_VERSION="2.6.12"
# The rotation.conf format this kernel reads; a conf states it as
# ROTATION_CONF_KERNEL. Independent of the product version: it rises only
# when an existing key changes meaning incompatibly, never for a release or
# for keys added with defaults.
ROTATION_CONF_FORMAT="1"

# ── Path discovery ──────────────────────────────────────────────────────
# AUTORUN_DIR = the kernel directory (this file's parent, the plugin's bin/).
# The project root is the top level (git, or alt: vcs.sh) of the working directory the kernel
# is invoked from: a hook runs in the session's cwd, a shim in the operator's,
# and either may be a subdirectory of the repository (the hook environment's
# CLAUDE_PROJECT_DIR is that cwd, not the root, so it is not used). A
# self-test gives the root explicitly (ROTATION_PROJECT_DIR) and points it at
# a throwaway repository.
AUTORUN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=vcs.sh
. "$AUTORUN_DIR/vcs.sh"
rotation_vcs_select "${ROTATION_PROJECT_DIR:-.}"
PROJECT_DIR="${ROTATION_PROJECT_DIR:-$("$ROTATION_VCS_BIN" rev-parse --show-toplevel 2>/dev/null)}"
# the Agent hooks (_ROTATION_MAIN_TREE=1 before sourcing) also fire in a linked worktree: an agent dispatched with
# isolation: worktree stops, or calls Agent, in it. That worktree has no .claude/rotation of its own; the project is
# the main working tree, where the events are
if [ "${_ROTATION_MAIN_TREE:-}" = 1 ] && [ -z "${ROTATION_PROJECT_DIR:-}" ] && [ -n "$PROJECT_DIR" ] && [ ! -d "$PROJECT_DIR/.claude/rotation" ]; then
  _rotation_common=$("$ROTATION_VCS_BIN" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || _rotation_common=
  if [ -n "$_rotation_common" ] && [ -d "$(dirname "$_rotation_common")/.claude/rotation" ]; then
    PROJECT_DIR=$(dirname "$_rotation_common")
  fi
fi
CLAUDE_DIR="$PROJECT_DIR/.claude"
# the project's side of the contract: project.sh, rotation.conf, the shims, kernel.path.
# A lane (ROTATION_LANE, exported by the shims `init.sh --lane` writes) is a
# second instance of the protocol in the same project — its own conf,
# project.sh, rules table, handoff, intent and state — run by its own
# executor on its own branch, so two rounds can be managed side by side
# without sharing a gate or a commit count. The kernel is the same; every
# path below follows the lane. With ROTATION_LANE unset nothing moves: the
# single-lane layout is exactly what it was, which is what makes a lane
# removable again without touching the main lane's files.
ROTATION_LANE="${ROTATION_LANE:-}"
case "$ROTATION_LANE" in
  '') PROJECT_ROTATION_DIR="$CLAUDE_DIR/rotation"; _lane_state_dir="$CLAUDE_DIR/rotation-state" ;;
  *[!a-z0-9-]*) echo "lib.sh: ROTATION_LANE must match [a-z0-9-]+, got '$ROTATION_LANE'" >&2; exit 2 ;;
  *) PROJECT_ROTATION_DIR="$CLAUDE_DIR/rotation-lanes/$ROTATION_LANE"; _lane_state_dir="$CLAUDE_DIR/rotation-state/lanes/$ROTATION_LANE" ;;
esac
# State is kept apart from the code so that replacing the kernel never
# touches what it recorded: rotations.jsonl, events.jsonl, manager.active and
# the archived handoffs live under ROTATION_STATE_DIR.
STATE_DIR="${ROTATION_STATE_DIR:-$_lane_state_dir}"
# Both logs and the handoff are overridable so the gates can be exercised
# against fixtures (see the self-tests) without touching production state.
# Unset in every real invocation. HARDEV_* are the older spellings.
ROTATIONS_LOG="${HARDEV_ROTATIONS_LOG:-${ROTATION_ROTATIONS_LOG:-$STATE_DIR/rotations.jsonl}}"
EVENTS_LOG="${HARDEV_EVENTS_LOG:-${ROTATION_EVENTS_LOG:-$STATE_DIR/events.jsonl}}"
EVENTS_LOG_DEFAULT="$STATE_DIR/events.jsonl"
MANAGER_ACTIVE_FILE="$STATE_DIR/manager.active"
# the path claims (claim.sh) are one file for every lane: the first lane's state directory
CLAIMS_FILE="${ROTATION_STATE_DIR:-$CLAUDE_DIR/rotation-state}/claims.jsonl"
# the intent and the handoff: the main lane's at .claude/, a lane's beside its conf
if [ -n "$ROTATION_LANE" ]; then
  INTENT_FILE="$PROJECT_ROTATION_DIR/autorun-intent"
  HANDOFF_FILE="${HARDEV_HANDOFF_FILE:-${ROTATION_HANDOFF_FILE:-$PROJECT_ROTATION_DIR/handoff.md}}"
else
  INTENT_FILE="$CLAUDE_DIR/autorun-intent"
  HANDOFF_FILE="${HARDEV_HANDOFF_FILE:-${ROTATION_HANDOFF_FILE:-$CLAUDE_DIR/handoff.md}}"
fi

# ── Project adapter ─────────────────────────────────────────────────────
# project.sh: the ROTATION_* commands and directories the kernel calls out
# to (stamp dir, sweep line, axis reading, remote probe, after-write hook).
# Absent = kernel defaults. A self-test points this at /dev/null.
PROJECT_SH="${ROTATION_PROJECT_SH:-$PROJECT_ROTATION_DIR/project.sh}"
# shellcheck disable=SC1090
[ -f "$PROJECT_SH" ] && . "$PROJECT_SH"

# ── rotation.conf ───────────────────────────────────────────────────────
# The frozen configuration face: thresholds, axes, blacklist additions, the
# stamp list, the rules table, the conf format it was written in. Only
# this file may set the keys below — the environment is cleared for them
# first, so a value cannot be slipped in from a shell. trigger.sh writes the
# effective values and the file's sha256 into every rotations.jsonl row.
ROTATION_CONF_FILE="${ROTATION_CONF:-$PROJECT_ROTATION_DIR/rotation.conf}"
ROTATION_CONF_ONLY_KEYS="ROTATION_TRIG1_MIN_COMMITS ROTATION_TRIG1_MIN_CLOSED ROTATION_TRIG2_MIN_WALL_SEC ROTATION_TRIG2_MAX_WALL_SEC ROTATION_TRIG2_MEASURE ROTATION_TRIG5_SAME_AXIS_MAX ROTATION_TRIG5_BENCH_MAX_AGE_DAYS ROTATION_COLD_START_WINDOW ROTATION_AXES ROTATION_BLACKLIST_EXTRA ROTATION_STAMPS ROTATION_AXIS_STAMP ROTATION_SWEEP_STAMP ROTATION_TRIGGER_SECTION ROTATION_TRIG8_GATE_COVERAGE ROTATION_TRIG1A_MODE ROTATION_TRIG2_MODE ROTATION_BOOTSTRAP_ROUNDS ROTATION_MESSAGES ROTATION_CONF_KERNEL ROTATION_CLOSE_CHECKS_OFF ROTATION_WORKER_STALE ROTATION_OPEN_WORKER_STALE ROTATION_CLOSE_LIMIT_SEC ROTATION_TRIG9_VERDICT_RED ROTATION_LANE_SHARED_DIRS ROTATION_LANE_NAME ROTATION_PLAN_FILE ROTATION_VISION_FILE ROTATION_QUEUE_HEADER ROTATION_QUEUE_STATES ROTATION_QUEUE_FINAL_STATES ROTATION_LANES_DOC ROTATION_MERGE_FROM ROTATION_INBOX_FILE ROTATION_INBOX_INSERT_LINE ROTATION_TRACE_PATTERN ROTATION_HANDOFF_SECTIONS ROTATION_PREFLIGHT_PER_COMMIT ROTATION_BATCH_MAX ROTATION_WAIT_COMMANDS ROTATION_WORKTREE_CHECK ROTATION_LANE_CLOSE_PRECHECK ROTATION_VCS ROTATION_DISPATCH_MODE ROTATION_ARBITER_MODE ROTATION_PLAN_MODE ROTATION_STEP_CLASS ROTATION_LADDER_BUDGETS ROTATION_IDLE_LANE_MAX ROTATION_MAX_COMMITTERS ROTATION_GATE_EXPORT ROTATION_GATE_ALSO ROTATION_GATE_WRAP"
ROTATION_CONF_SHA256=""
ROTATION_CONF_ERROR=""

autorun_load_conf() {
  local k line key val
  for k in $ROTATION_CONF_ONLY_KEYS; do unset "$k"; done
  # ROTATION_AGENT_TYPE_<TYPE> (agent_type.sh) is a conf key too, one per type
  for k in $(compgen -e | grep '^ROTATION_AGENT_TYPE_'); do unset "$k"; done
  if [ ! -f "$ROTATION_CONF_FILE" ]; then
    ROTATION_CONF_ERROR="no rotation.conf at $ROTATION_CONF_FILE"
    return
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) ROTATION_CONF_ERROR="not key=value: '$line' in $ROTATION_CONF_FILE"; return ;; esac
    key=$(printf '%s' "${line%%=*}" | tr -d '[:space:]')
    val=${line#*=}
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    case "$key" in
      ROTATION_[A-Z0-9_]*) ;;
      *) ROTATION_CONF_ERROR="key '$key' is not a ROTATION_* key ($ROTATION_CONF_FILE)"; return ;;
    esac
    # file and directory keys may be written relative to the project root
    case "$key" in
      ROTATION_CLOSE_RULES|ROTATION_STAMP_DIR|ROTATION_VERDICT_DIR|ROTATION_STAMP_HISTORY|ROTATION_HANDOFF_HISTORY|ROTATION_MESSAGES|ROTATION_PLAN_FILE|ROTATION_VISION_FILE|ROTATION_LANES_DOC|ROTATION_INBOX_FILE)
        case "$val" in /*|'') ;; *) val="$PROJECT_DIR/$val" ;; esac ;;
    esac
    export "$key=$val"
  done < "$ROTATION_CONF_FILE"
  ROTATION_CONF_SHA256=$(shasum -a 256 "$ROTATION_CONF_FILE" 2>/dev/null | awk '{print $1}')
  if [ -n "${ROTATION_CONF_KERNEL:-}" ] && [ "${ROTATION_CONF_KERNEL%%.*}" != "$ROTATION_CONF_FORMAT" ]; then
    ROTATION_CONF_ERROR="rotation.conf is written for conf format ${ROTATION_CONF_KERNEL%%.*}, kernel $ROTATION_KERNEL_VERSION reads conf format $ROTATION_CONF_FORMAT"
  fi
}
autorun_load_conf
# the conf may name the backend where the tree cannot show it (alt kept beside a git mirror at one level)
if [ -n "${ROTATION_VCS:-}" ]; then
  rotation_vcs_select "$PROJECT_DIR" "$ROTATION_VCS" 2>/dev/null \
    || ROTATION_CONF_ERROR="ROTATION_VCS must be git or alt, got '$ROTATION_VCS' ($ROTATION_CONF_FILE)"
fi

# Derived from the conf (kernel defaults when the conf is silent).
# The handoff section the gates read, as an extended regex on the heading
# text: `rotate-trigger`; a project that writes the heading in its own words
# sets ROTATION_TRIGGER_SECTION in rotation.conf.
TRIGGER_SECTION_RE="${ROTATION_TRIGGER_SECTION:-rotate-trigger}"
# The axis letters as an alternation for grep -E (`A|B|C|D|E`).
AXES_ALT=$(printf '%s' "${ROTATION_AXES:-A,B,C,D,E}" | tr -d ' ' | tr ',' '|')
# where trigger.sh archives the handoff each new session starts from
HANDOFF_HISTORY="${ROTATION_HANDOFF_HISTORY:-$STATE_DIR/handoff}"

# The effective configuration as one JSON object (written into every
# rotations.jsonl row and the trigger.result event).
autorun_conf_json() {
  python3 - "$ROTATION_KERNEL_VERSION" "$ROTATION_CONF_SHA256" <<'PY'
import json, os, sys
env = os.environ
def num(k):
    v = env.get(k)
    try:
        return int(v) if v not in (None, "") else None
    except ValueError:
        return v
print(json.dumps({
    "kernel": sys.argv[1], "confSha256": sys.argv[2] or None,
    "trig1MinCommits": num("ROTATION_TRIG1_MIN_COMMITS"), "trig1MinClosed": num("ROTATION_TRIG1_MIN_CLOSED"),
    "trig2MinWallSec": num("ROTATION_TRIG2_MIN_WALL_SEC"), "trig2MaxWallSec": num("ROTATION_TRIG2_MAX_WALL_SEC"),
    "trig2Measure": env.get("ROTATION_TRIG2_MEASURE") or "trigger",
    "trig8GateCoverage": env.get("ROTATION_TRIG8_GATE_COVERAGE") or "off",
    "trig1aMode": env.get("ROTATION_TRIG1A_MODE") or "enforce", "trig2Mode": env.get("ROTATION_TRIG2_MODE") or "enforce",
    "bootstrapRounds": num("ROTATION_BOOTSTRAP_ROUNDS") if env.get("ROTATION_BOOTSTRAP_ROUNDS") else 20,
    "trig5SameAxisMax": num("ROTATION_TRIG5_SAME_AXIS_MAX"), "trig5AxisReadingMaxAgeDays": num("ROTATION_TRIG5_BENCH_MAX_AGE_DAYS"),
    "coldStartWindow": num("ROTATION_COLD_START_WINDOW"),
    "axes": env.get("ROTATION_AXES"), "stamps": env.get("ROTATION_STAMPS"),
    "axisStamp": env.get("ROTATION_AXIS_STAMP"), "sweepStamp": env.get("ROTATION_SWEEP_STAMP"),
    "closeRules": env.get("ROTATION_CLOSE_RULES"),
    "closeChecksOff": env.get("ROTATION_CLOSE_CHECKS_OFF") or None,
    "workerStaleSec": num("ROTATION_WORKER_STALE") if env.get("ROTATION_WORKER_STALE") else 1200,
    "trig9VerdictRed": env.get("ROTATION_TRIG9_VERDICT_RED") or "off",
    "preflightPerCommit": num("ROTATION_PREFLIGHT_PER_COMMIT") if env.get("ROTATION_PREFLIGHT_PER_COMMIT") else 0,
    "batchMax": num("ROTATION_BATCH_MAX") if env.get("ROTATION_BATCH_MAX") else 0,
}, ensure_ascii=False, separators=(",", ":")))
PY
}

# ── Identity ────────────────────────────────────────────────────────────
# rotation_id = r-<unix-ts>-<4 hex from $RANDOM>
# Unique enough: a session triggering more than once per second per
# project is operator error; the random suffix collapses the same-second
# case to 1/65536.
autorun_new_id() {
  local ts rnd
  ts=$(date +%s)
  rnd=$(printf '%04x' $(( RANDOM & 0xffff )))
  printf 'r-%s-%s\n' "$ts" "$rnd"
}

# RFC-3339 UTC timestamp, no deps.
autorun_now_iso() {
  date -u +'%Y-%m-%dT%H:%M:%SZ'
}

# ── Project state probes ────────────────────────────────────────────────
# The name rows in rotations.jsonl are filtered by. Defaults to the
# directory name; a project whose checkout is named differently sets
# ROTATION_PROJECT_NAME (project.sh or rotation.conf).
autorun_project_name() {
  printf '%s\n' "${ROTATION_PROJECT_NAME:-$(basename "$PROJECT_DIR")}"
}

# a lane driven from the main tree is judged at its branch, not at the main tree's HEAD
autorun_git_head() {
  local ref=HEAD
  [ -n "$ROTATION_LANE" ] && [ -n "${ROTATION_BASE_BRANCH:-}" ] && ref="$ROTATION_BASE_BRANCH"
  "$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse --short "$ref" 2>/dev/null || echo unknown
}

# Returns mtime-age in seconds, or empty string if file missing.
autorun_file_age_sec() {
  local f=$1 mtime now
  [ -f "$f" ] || { echo ""; return; }
  mtime=$(python3 -c 'import os, sys; print(os.lstat(sys.argv[1]).st_mtime_ns // 1_000_000_000)' "$f" 2>/dev/null) || {
    echo ""; return
  }
  now=$(date +%s)
  echo $(( now - mtime ))
}

autorun_handoff_sha() {
  if [ ! -f "$HANDOFF_FILE" ]; then
    echo ""
    return
  fi
  local sum
  sum=$(shasum -a 256 "$HANDOFF_FILE" 2>/dev/null | awk '{print $1}')
  [ -n "$sum" ] && printf 'sha256:%s\n' "$sum" || echo ""
}

# Read the gate triple `N/F/S` from the handoff's rotate-trigger section
# `gate:` line (part of the TRIG-3 contract). Empty when the line is
# absent — never fabricated.
#
# 2026-09-07: this used to probe a memory-file layout two profile
# generations old, returned "" on every call, and the jsonl field was null
# in every row since. A probe aimed at a world that no longer exists fails
# in exactly the shape of "this rotation had no data". The source is now a
# line the agent writes by hand in the very section TRIG-3 already
# validates: a measured value with an owner.
autorun_gate_triple_now() {
  autorun_handoff_trigger_section \
    | grep -oE '^[[:space:]]*gate:[[:space:]]*[0-9]+/[0-9]+/[0-9]+' \
    | head -1 \
    | grep -oE '[0-9]+/[0-9]+/[0-9]+'
}

# ── JSON line emit ──────────────────────────────────────────────────────
# Build a JSON object literal via Python (macOS ships python3); this
# guarantees correct escaping for the handoff sha / project name / etc.
# Args are key=value pairs; values are emitted as strings unless they
# match an explicit `int:` / `null:` / `raw:` prefix.
# With AUTORUN_APPEND_TO=<file> the line is appended to that file instead of printed: one write under an exclusive
# flock, so lines written at the same moment (parallel agents ending, parallel dispatches) never interleave.
autorun_emit_jsonl() {
  python3 - "$@" <<'PY'
import fcntl, json, os, sys
out = {}
for arg in sys.argv[1:]:
    if "=" not in arg:
        continue
    k, v = arg.split("=", 1)
    if v == "" or v == "null":
        out[k] = None
    elif v.startswith("int:"):
        try:
            out[k] = int(v[4:])
        except ValueError:
            out[k] = None
    elif v.startswith("raw:"):
        # Already valid JSON literal (e.g. nested object); paste through.
        try:
            out[k] = json.loads(v[4:])
        except ValueError:
            out[k] = v[4:]
    else:
        out[k] = v
line = json.dumps(out, ensure_ascii=False, separators=(",", ":"))
dest = os.environ.get("AUTORUN_APPEND_TO")
if not dest:
    print(line)
    raise SystemExit
data = (line + "\n").encode()
fd = os.open(dest, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX)
while data:
    data = data[os.write(fd, data):]
os.close(fd)
PY
}

# The rotation now in progress: the intent file when one is pending, else
# the id of the last row in rotations.jsonl (every trigger opens the next
# session under the id it just wrote). Empty on a cold start.
# The round in progress: the intent (a handover just happened), else the
# last row's id, else the cold-start id agent_log.sh minted when the first
# executor of a project (or a lane) was registered before any row existed
# ($STATE_DIR/rotation.current; ignored as soon as a row exists).
autorun_current_rotation_id() {
  local rid=""
  [ -f "$INTENT_FILE" ] && rid=$(head -1 "$INTENT_FILE" | tr -d '[:space:]')
  if [ -z "$rid" ] && [ -f "$ROTATIONS_LOG" ]; then
    rid=$(python3 - "$ROTATIONS_LOG" <<'PY'
import json, sys
last = ""
for line in open(sys.argv[1]):
    line = line.strip()
    if line:
        try:
            last = json.loads(line).get("rotationId") or last
        except json.JSONDecodeError:
            pass
print(last)
PY
)
  fi
  if [ -z "$rid" ] && [ -f "$STATE_DIR/rotation.current" ]; then
    rid=$(head -1 "$STATE_DIR/rotation.current" | tr -d '[:space:]')
  fi
  printf '%s\n' "$rid"
}

# The project's hook after state changed (a dashboard repack, say). Runs
# only when the events log is the production one — a self-test redirecting
# the log must not trigger project side effects. Never fails the caller.
autorun_after_write() {
  [ -n "${ROTATION_AFTER_WRITE_CMD:-}" ] || return 0
  [ "$EVENTS_LOG" = "$EVENTS_LOG_DEFAULT" ] || return 0
  sh -c "$ROTATION_AFTER_WRITE_CMD" >/dev/null 2>&1 || true
}

# Append one event to events.jsonl: kind, the rotation in progress, HEAD at
# this moment, and whatever k=v the caller adds (raw:{...} for nested JSON).
# Schema is append-only: keys are never renamed or removed.
autorun_record_event() {
  local kind=$1 a
  shift
  # run: the token of the gate run this event was written in (adapter_run.sh gate exports ROTATION_GATE_RUN), set
  # here and only here, on gate.* and remote.* kinds; a caller cannot set it
  for a in "$@"; do
    case "$a" in run=*) echo "autorun_record_event: run= is set by the kernel, not by the caller" >&2; return 2 ;; esac
  done
  local -a run_kv=()
  case "$kind" in
    gate.*|remote.*)
      if [[ ${ROTATION_GATE_RUN:-} =~ ^[0-9a-f]{32}$ ]]; then run_kv=("run=$ROTATION_GATE_RUN"); fi ;;
  esac
  # every lane's events say which lane they belong to. Lanes are peers: the one without a directory
  # (the project's first) is named by ROTATION_LANE_NAME in its rotation.conf; unnamed, its rows stay
  # exactly as they were before lanes existed
  local -a lane_kv=()
  local lane_name="${ROTATION_LANE:-${ROTATION_LANE_NAME:-}}"
  [ -z "$lane_name" ] || lane_kv=("lane=$lane_name")
  mkdir -p "$(dirname "$EVENTS_LOG")"
  # id: the event's handle for the pages and rulings that cite it, <ts>-<8 hex>; events before 2.6.0 have none
  local now_ts
  now_ts=$(date +%s)
  AUTORUN_APPEND_TO="$EVENTS_LOG" autorun_emit_jsonl \
    "at=$(autorun_now_iso)" \
    "ts=int:$now_ts" \
    "id=$now_ts-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" \
    "kind=$kind" \
    "rotationId=$(autorun_current_rotation_id)" \
    "head=$(autorun_git_head)" \
    ${lane_kv[@]+"${lane_kv[@]}"} \
    "$@" \
    ${run_kv[@]+"${run_kv[@]}"} || return
  autorun_after_write
}

# One line in $STATE_DIR/hook-errors.log: a hook that failed and let the call through (`<ISO time>\t<hook>\t<what>`).
# doctor.sh reports the file. Never fails the caller.
HOOK_ERRORS_LOG="$STATE_DIR/hook-errors.log"
autorun_hook_error() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$(printf '%s' "$2" | tr '\t\n' '  ')" >> "$HOOK_ERRORS_LOG" 2>/dev/null
  return 0
}

# Every lane's events log, `:`-separated, this lane's first: window.* events are read across lanes, since a
# window belongs to a host and a lane waits on one another lane opened (recover_lib.py ROTATION_WINDOW_LOGS).
autorun_window_logs() {
  local f out="$EVENTS_LOG"
  for f in "$CLAUDE_DIR/rotation-state/events.jsonl" "$CLAUDE_DIR"/rotation-state/lanes/*/events.jsonl; do
    [ -f "$f" ] && out="$out:$f"
  done
  printf '%s\n' "$out"
}

# Last `trigger=self` row for this project from rotations.jsonl, as
# `ts<TAB>prevHead`.  Empty when no such row exists (cold start).
# Single source of truth: trig_gate.sh sources this instead of carrying
# its own copy — two spellings of one query is how they drift apart.
autorun_last_self_row() {
  if [ ! -f "$ROTATIONS_LOG" ]; then
    echo ""
    return
  fi
  python3 - "$ROTATIONS_LOG" "$(autorun_project_name)" <<'PY'
import json, sys
log, project = sys.argv[1], sys.argv[2]
last = None
try:
    with open(log) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if r.get("project") != project or r.get("trigger") != "self":
                continue
            last = r
except FileNotFoundError:
    pass
if last and last.get("ts") is not None and last.get("prevHead"):
    print(str(last["ts"]) + "\t" + last["prevHead"])
PY
}

# Last row of any trigger kind for this project, as `ts<TAB>prevHead`: where the current round began. A round the
# operator released (`trigger=manual`) ended there all the same; reading the last `self` row instead hands its
# commits to the next round, which then fails TRIG-10 / TRIG-11 on commits it never made (2026-11-12: six commits
# of a manually released round failed the following round's TRIG-10).
autorun_last_round_row() {
  [ -f "$ROTATIONS_LOG" ] || { echo ""; return; }
  python3 - "$ROTATIONS_LOG" "$(autorun_project_name)" <<'PY'
import json, sys
log, project = sys.argv[1], sys.argv[2]
last = None
try:
    with open(log) as f:
        for line in f:
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(r, dict) and r.get("project") == project and r.get("ts") is not None and r.get("prevHead"):
                last = r
except FileNotFoundError:
    pass
if last:
    print(str(last["ts"]) + "\t" + last["prevHead"])
PY
}

# Commits in a range that the main session itself made. Work landed by a
# parallel agent carries an `Agent-Origin: <agent>` trailer and is not the
# main session's work, so it never counts toward TRIG-1 or `closed:`
# (2026-09-16: rotation task/commit counts recognise the main session
# only). Only the first-parent line is counted: a `--no-ff` merge brings
# its whole branch into the range, and one merge must not satisfy a
# commit floor by itself. The pattern is overridable so the self-test can
# exercise the exclusion against real history without writing commits.
AGENT_ORIGIN_PATTERN="${ROTATION_AGENT_ORIGIN_PATTERN:-${HARDEV_AGENT_ORIGIN_PATTERN:-^Agent-Origin:}}"

autorun_main_session_revs() {
  "$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-list --first-parent --invert-grep -E --grep="$AGENT_ORIGIN_PATTERN" "$1"
}

# The commits of a range, merged branches included, with a message line matching AGENT_ORIGIN_PATTERN: one
# `<sha9> <subject>` line each. Non-zero when the range cannot be read.
autorun_origin_commits() {
  local shas sha
  shas=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-list -E --grep="$AGENT_ORIGIN_PATTERN" "$1") || return
  for sha in $shas; do
    printf '%s %s\n' "${sha:0:9}" "$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" log -1 --format=%s "$sha")"
  done
}

# Commit count for the current session: `<last self prevHead>..HEAD`.
# Empty on cold start or when git cannot answer — callers decide what an
# unknown means (TRIG-1 SKIPs it; the jsonl records null).
autorun_commits_since_last_self() {
  local row last_head revs
  row=$(autorun_last_self_row)
  [ -n "$row" ] || { echo ""; return; }
  last_head=$(printf '%s\n' "$row" | cut -f2)
  [ -n "$last_head" ] || { echo ""; return; }
  revs=$(autorun_main_session_revs "$last_head..HEAD" 2>/dev/null) || { echo ""; return; }
  printf '%s\n' "$revs" | grep -c .
}

# The two measures of the round that end at this moment, read from the
# events written since the last self row: `activeWallSec<TAB>managerCommits`,
# either field empty when unknown (callers record empty as null, never 0).
#
#   activeWallSec   now − ts of the round's latest `rotation.start`; without
#                   one, now − ts of the round's first `agent.start` whose
#                   agent.role is `rotation`; without either, unknown. In a
#                   round with an `executor.handover` it is the sum of the
#                   executors' running intervals (see managerCommits). The
#                   trigger-to-trigger wall counts the idle gap between the
#                   handover and the executor actually starting; this does not.
#   managerCommits  commits in <last self prevHead>..HEAD on the first-parent
#                   line, without an Agent-Origin trailer, whose committer
#                   time falls inside no executor's running interval. An
#                   interval is an `agent.start` with agent.role=rotation up
#                   to the next `agent.end` of the same agent name, or to now
#                   when no end was recorded; bounds are inclusive. What is
#                   left is work the main tree received from the manager (or
#                   anyone else) while no executor was running.
#
# The round's events are those with ts ≥ the last self row's ts. On a cold
# start (no self row) both are unknown.
autorun_round_measures() {
  local row last_ts last_head
  row=$(autorun_last_self_row)
  [ -n "$row" ] || { printf '\t\n'; return; }
  last_ts=$(printf '%s\n' "$row" | cut -f1)
  last_head=$(printf '%s\n' "$row" | cut -f2)
  python3 - "$EVENTS_LOG" "$last_ts" "${ROTATION_NOW:-$(date +%s)}" "$PROJECT_DIR" "$last_head" "$AGENT_ORIGIN_PATTERN" <<'PY'
import json, os, subprocess, sys
log, round_ts, now, repo, prev, origin = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
events = []
try:
    with open(log) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(e.get("ts"), int) and e["ts"] >= round_ts:
                events.append(e)
except FileNotFoundError:
    pass
events.sort(key=lambda e: e["ts"])

# active wall
start_ts = None
for e in reversed(events):
    if e.get("kind") == "rotation.start":
        start_ts = e["ts"]
        break
if start_ts is None:
    for e in events:
        if e.get("kind") == "agent.start" and (e.get("agent") if isinstance(e.get("agent"), dict) else {}).get("role") == "rotation":
            start_ts = e["ts"]
            break
active = str(now - start_ts) if start_ts is not None else ""

# executor running intervals
intervals, open_by_name = [], {}
for e in events:
    k = e.get("kind")
    a = e.get("agent") if isinstance(e.get("agent"), dict) else {}
    if a.get("role") != "rotation":
        continue
    if k == "agent.start":
        if a.get("name") in open_by_name:
            intervals.append((open_by_name.pop(a["name"]), e["ts"]))
        open_by_name[a.get("name")] = e["ts"]
    elif k == "agent.end" and a.get("name") in open_by_name:
        intervals.append((open_by_name.pop(a["name"]), e["ts"]))
intervals += [(s, now) for s in open_by_name.values()]
# a round handed from one executor to the next (`executor.handover`) has one rotation.start per executor, and the
# latest one would count the last executor alone: such a round's active wall is the time its executors were running
if intervals and any(e.get("kind") == "executor.handover" for e in events):
    active = str(sum(e - s for s, e in intervals))

r = subprocess.run([os.environ.get("ROTATION_VCS_BIN") or "git", "-C", repo, "rev-list", "--first-parent", "--invert-grep", "-E", f"--grep={origin}",
                    "--format=%ct", f"{prev}..HEAD"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
if r.returncode != 0:
    print(active + "\t")
    raise SystemExit
manager = 0
for line in r.stdout.split("\n"):
    if not line or line.startswith("commit "):
        continue
    ct = int(line)
    if not any(s <= ct <= e for s, e in intervals):
        manager += 1
print(active + "\t" + str(manager))
PY
}

# The `axis:` line from the handoff rotate-trigger section, normalised to
# uppercase comma-separated axis names (`A`, or `A,E`). Empty if absent or
# naming an axis outside ROTATION_AXES. TRIG-5 reads it back out of
# rotations.jsonl to see axis skew over time.
autorun_trigger_axis() {
  autorun_handoff_trigger_section \
    | grep -iE "^[[:space:]]*axis:[[:space:]]*($AXES_ALT)([[:space:]]*,[[:space:]]*($AXES_ALT))*[[:space:]]*\$" \
    | head -1 \
    | sed -E 's/^[[:space:]]*[Aa][Xx][Ii][Ss]:[[:space:]]*//; s/[[:space:]]//g' \
    | tr '[:lower:]' '[:upper:]'
}

# Extract the body of the handoff's rotate-trigger markdown section: lines
# between the `## ` heading matching TRIGGER_SECTION_RE and the next `## `
# heading. Empty if the section is absent or the handoff is missing. Used
# by TRIG-3 / TRIG-4 (trig_gate.sh) and by autorun_record_rotation.
autorun_handoff_trigger_section() {
  if [ ! -f "$HANDOFF_FILE" ]; then
    return
  fi
  awk -v re="^## .*($TRIGGER_SECTION_RE)" '
    $0 ~ re { in_section = 1; next }
    in_section && /^## / { in_section = 0 }
    in_section { print }
  ' "$HANDOFF_FILE"
}

# Extract the closed-enum letter from the `reason: <a|b|c|d>` line inside
# the handoff trigger section. Outputs single lowercase letter or empty.
autorun_trigger_reason() {
  autorun_handoff_trigger_section \
    | grep -iE '^[[:space:]]*reason:[[:space:]]*[abcd][[:space:]]*$' \
    | head -1 \
    | awk '{ gsub(/[[:space:]]/, ""); sub(/^[Rr][Ee][Aa][Ss][Oo][Nn]:/, ""); print tolower($0) }'
}

# Append a rotation line to rotations.jsonl. Creates the file on first
# write. trigger= self | manual | hook | daemon (future). triggerReason
# is best-effort from handoff; null when absent (manual triggers may
# legitimately have no handoff reason). The effective configuration goes
# into the same row (kernelVersion / confSha256 / thresholds; schema is
# append-only).
autorun_record_rotation() {
  local rotation_id=$1
  local trigger=$2
  local at ts head handoff_sha handoff_age conf reason axis commits

  at=$(autorun_now_iso)
  ts=$(date +%s)
  head=$(autorun_git_head)
  handoff_sha=$(autorun_handoff_sha)
  handoff_age=$(autorun_file_age_sec "$HANDOFF_FILE")
  conf=$(autorun_gate_triple_now)
  reason=$(autorun_trigger_reason)
  axis=$(autorun_trigger_axis)
  # 2026-09-07: `commitsInSession` was the literal string "null" here —
  # hardcoded, never once populated across 909 rows, while trig_gate.sh
  # computed exactly this number on every single call and discarded it.
  commits=$(autorun_commits_since_last_self)
  # the round's active wall and the commits no executor accounts for (null when unknown)
  local measures active_wall manager_commits
  measures=$(autorun_round_measures)
  active_wall=$(printf '%s\n' "$measures" | cut -f1)
  manager_commits=$(printf '%s\n' "$measures" | cut -f2)

  local line
  line=$(autorun_emit_jsonl \
    "rotationId=$rotation_id" \
    "at=$at" \
    "ts=int:$ts" \
    "project=$(autorun_project_name)" \
    "trigger=$trigger" \
    "prevHead=$head" \
    "handoffSha=$handoff_sha" \
    "handoffAgeSec=${handoff_age:+int:$handoff_age}" \
    "conformanceBefore=$conf" \
    "commitsInSession=${commits:+int:$commits}" \
    "axis=$axis" \
    "triggerReason=$reason" \
    "kernelVersion=$ROTATION_KERNEL_VERSION" \
    "confSha256=$ROTATION_CONF_SHA256" \
    "thresholds=raw:$(autorun_conf_json)" \
    "activeWallSec=${active_wall:+int:$active_wall}" \
    "managerCommits=${manager_commits:+int:$manager_commits}")

  mkdir -p "$(dirname "$ROTATIONS_LOG")"
  printf '%s\n' "$line" >> "$ROTATIONS_LOG"
}
