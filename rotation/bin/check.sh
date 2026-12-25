#!/usr/bin/env bash
#
# rotation kernel — INV-1..6 pre-act gate.
#
# Run by the Stop hook at every turn end while a rotation intent is
# pending (.claude/autorun-intent): green consumes the intent, red keeps
# it for the next turn end.
#
# Usage:
#   .claude/rotation/check.sh [rotation_id]
#
# rotation_id is optional. When present, INV-5 (uniqueness) runs against
# `rotations.jsonl`. When absent, INV-5 is skipped (still PASS, marked
# "skipped").
#
# Exit codes:
#   0  — all applicable INVs PASS
#   1  — at least one INV FAIL; stderr summarises with `FAILED: INV-x ...`
#   2  — internal error (helper missing, project dir unreadable, etc.)
#
# stdout: one line per INV, `INV-N STATE one-line-detail`. STATE is one
# of PASS / FAIL / SKIP. Lines are stable for greppability by P1.2/P1.3
# and for self-test assertions.
#
# stderr (FAIL only): a `FAILED: INV-N [INV-M ...]` summary line, plus
# any extra context the per-INV check emitted.

set -u
. "$(dirname "$0")/help.sh" || exit 1
at_most 1 "$@"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

ROTATION_ID="${1:-}"

failed=()

emit() {
  # INV-N STATE detail
  printf '%s %s %s\n' "$1" "$2" "$3"
}

# ── INV-1 — handoff.md mtime age < 90 s ─────────────────────────────────
# Why: row #6 of the P0 baseline (`r-1779265047-549c`) recorded a
# handoffAgeSec of 7489 — handoff.md was 2 h stale relative to
# trigger.sh. The new session would resume on a handoff that describes
# state preceding the actual prevHead. 90 s matches README Layer 1
# planned threshold (allows the agent to save then trigger inside the
# same turn).
check_inv1() {
  if [ ! -f "$HANDOFF_FILE" ]; then
    emit INV-1 FAIL "handoff.md missing at $HANDOFF_FILE"
    failed+=(INV-1)
    return
  fi
  local age
  age=$(autorun_file_age_sec "$HANDOFF_FILE")
  if [ -z "$age" ]; then
    emit INV-1 FAIL "could not stat handoff.md"
    failed+=(INV-1)
    return
  fi
  if [ "$age" -lt 90 ]; then
    emit INV-1 PASS "handoff.md age ${age}s (<90)"
  else
    emit INV-1 FAIL "handoff.md age ${age}s >= 90 (stale)"
    failed+=(INV-1)
  fi
}

# ── INV-2 — working tree clean ──────────────────────────────────────────
# Why: rotation is about to /clear the session. Any uncommitted change
# (unstaged or staged-but-uncommitted) becomes invisible to the new
# session — the handoff.md narrates committed state. Forcing clean tree
# converts the silent loss into a loud gate failure.
check_inv2() {
  local porcelain
  porcelain=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" status --porcelain 2>/dev/null) || {
    emit INV-2 FAIL "$ROTATION_VCS_KIND status failed (not a repo?)"
    failed+=(INV-2)
    return
  }
  if [ -z "$porcelain" ]; then
    emit INV-2 PASS "tree clean"
  else
    local n
    n=$(printf '%s\n' "$porcelain" | wc -l | tr -d ' ')
    emit INV-2 FAIL "tree dirty: ${n} entr$([ "$n" -eq 1 ] && echo y || echo ies)"
    failed+=(INV-2)
  fi
}

# ── INV-3 — gate pass count non-decreasing vs last jsonl row ────────────
# Why: P0 baseline already exhibits monotonic-non-decreasing across 10
# rows; P1 turns the observation into a machine gate. The current
# reading comes from the same helper `autorun_record_rotation` uses for
# the row's `conformanceBefore` field (the gate triple, schema name kept),
# so this check matches what the next row records.
#
# 2026-09-07: that helper used to probe a profile memory layout two
# generations dead and returned "" on every call, so INV-3 had been
# SKIPping unconditionally — present in the output, deciding nothing.
# It now reads the handoff `gate: N/F/S` line (TRIG-3 contract), so the
# invariant actually compares two numbers. Prior rows all recorded null,
# so the first real comparison happens one rotation after the fix.
check_inv3() {
  local current_conf last_conf last_pass cur_pass
  current_conf=$(autorun_gate_triple_now)
  if [ -z "$current_conf" ]; then
    emit INV-3 SKIP "no current gate triple in the handoff"
    return
  fi
  if [ ! -s "$ROTATIONS_LOG" ]; then
    emit INV-3 PASS "current $current_conf (no prior row)"
    return
  fi
  last_conf=$(tail -1 "$ROTATIONS_LOG" | python3 -c '
import json, sys
try:
    row = json.loads(sys.stdin.read().strip())
    v = row.get("conformanceBefore")
    print(v if v else "")
except Exception:
    print("")
' 2>/dev/null)
  if [ -z "$last_conf" ]; then
    emit INV-3 PASS "current $current_conf (prior row had null conf)"
    return
  fi
  cur_pass=$(printf '%s' "$current_conf" | cut -d/ -f1)
  last_pass=$(printf '%s' "$last_conf" | cut -d/ -f1)
  if [ "$cur_pass" -ge "$last_pass" ]; then
    emit INV-3 PASS "current $current_conf >= prior $last_conf"
  else
    emit INV-3 FAIL "current $current_conf < prior $last_conf (regression)"
    failed+=(INV-3)
  fi
}

# ── INV-4 — handoff.md non-empty + carries a real rotate-trigger section ─
# Why: file existence + mtime are not enough. A 0-byte handoff, a stray
# `touch`, or a half-written save is a "phantom" handoff that would
# mislead a new session.
#
# 2026-09-07: this used to require a `> saved:` blockquote — metadata
# written by the `/handoff:handoff save` plugin. That plugin has been
# broken for months and the protocol explicitly says the agent writes
# handoff.md by hand (autorun-pipeline, rotation close sequence step 1),
# so the line has not existed in any handoff since. INV-4 therefore
# FAILed on every turn-end, which means stop_hook's green path — the
# one that consumes the intent — was structurally
# unreachable, and `check_self_test.sh` case 1 (the GREEN happy path)
# had been failing accordingly. Nobody noticed because a red stop_hook
# only writes to stderr. Same family as the two rotted probes in lib.sh
# fixed the same day: a rule and its implementation drifted apart, and
# the symptom was absorbed in silence.
#
# The check now asks for what a hand-written handoff actually has, and
# what a phantom one cannot fake: a rotate-trigger section, and at least
# one commit sha somewhere in the file. Contents of that section are
# TRIG-3's job at trigger time; INV-4 only certifies the file is real.
check_inv4() {
  if [ ! -f "$HANDOFF_FILE" ]; then
    emit INV-4 FAIL "handoff.md missing"
    failed+=(INV-4)
    return
  fi
  if [ ! -s "$HANDOFF_FILE" ]; then
    emit INV-4 FAIL "handoff.md empty"
    failed+=(INV-4)
    return
  fi
  if ! grep -qE "^## .*($TRIGGER_SECTION_RE)" "$HANDOFF_FILE"; then
    emit INV-4 FAIL "handoff.md has no '## <$TRIGGER_SECTION_RE>' section"
    failed+=(INV-4)
    return
  fi
  if ! grep -qE '\b[0-9a-f]{7,40}\b' "$HANDOFF_FILE"; then
    emit INV-4 FAIL "handoff.md references no commit sha (phantom handoff)"
    failed+=(INV-4)
    return
  fi
  local bytes
  bytes=$(wc -c < "$HANDOFF_FILE" | tr -d ' ')
  emit INV-4 PASS "handoff.md ${bytes}B with rotate-trigger section + sha"
}

# ── INV-5 — rotation_id not yet present in rotations.jsonl ──────────────
# Why: rotation_id is `r-<unix-ts>-<4 hex>`, so same-second collisions
# collapse to 1 / 65536. Tiny absolute risk, near-zero cost to guard.
# Without the guard, a duplicate id would silently corrupt downstream
# audit / dashboard joins.
#
# IMPORTANT: this check is only meaningful at the *pre-append* moment
# (i.e. inside trigger.sh BEFORE it calls autorun_record_rotation). By
# the time stop_hook runs, trigger.sh has already appended
# the rid → any check that passes the rid will FAIL here. The fix is
# at the call site: stop_hook MUST omit the rid → INV-5
# SKIPs. See stop_hook.sh for the rationale comments,
# and check_self_test.sh case-4 for the path that does pass a rid
# (simulating a same-second collision).
check_inv5() {
  if [ -z "$ROTATION_ID" ]; then
    emit INV-5 SKIP "no rotation_id provided"
    return
  fi
  if [ ! -s "$ROTATIONS_LOG" ]; then
    emit INV-5 PASS "rotation_id $ROTATION_ID unique (empty log)"
    return
  fi
  if grep -q "\"rotationId\":\"$ROTATION_ID\"" "$ROTATIONS_LOG"; then
    emit INV-5 FAIL "rotation_id $ROTATION_ID already present in jsonl"
    failed+=(INV-5)
    return
  fi
  emit INV-5 PASS "rotation_id $ROTATION_ID unique"
}

# ── INV-6 — no agent worktree outlives its agent ────────────────────────
# Why: the executor's "worktrees removed" in its report is its own word.
# A worktree at .claude/worktrees/agent-* of this tree is an agent's; there
# may be no more of them than agents still open: an agent.start with no
# later agent.end of the same name, started since the previous row (when
# the check runs after the trigger that is the round that just closed, and
# the new one). ROTATION_WORKTREE_CHECK=0 (rotation.conf) skips it.
check_inv6() {
  if [ "${ROTATION_WORKTREE_CHECK:-1}" = 0 ]; then
    emit INV-6 SKIP "ROTATION_WORKTREE_CHECK=0"
    return
  fi
  local out rc
  out=$(python3 - "$PROJECT_DIR" "$EVENTS_LOG" "$ROTATIONS_LOG" <<'PY'
import json, os, subprocess, sys
repo, events, rows_path = sys.argv[1:4]
def jsonl(path):
    try:
        with open(path) as f:
            for l in f:
                l = l.strip()
                if l:
                    try:
                        yield json.loads(l)
                    except json.JSONDecodeError:
                        pass
    except FileNotFoundError:
        return
rows = list(jsonl(rows_path))
since = (rows[-2].get('ts') or 0) if len(rows) >= 2 else 0
open_agents = {}
for e in jsonl(events):
    k = e.get('kind')
    name = (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('name')
    if k == 'agent.start' and (e.get('ts') or 0) >= since:
        open_agents[name] = (e.get('agent') if isinstance(e.get('agent'), dict) else {}).get('worktree')
    elif k == 'agent.end':
        open_agents.pop(name, None)
vcs = os.environ.get('ROTATION_VCS_KIND') or 'git'
sub = 'workspace' if vcs == 'alt' else 'worktree'
r = subprocess.run([os.environ.get('ROTATION_VCS_BIN') or 'git', '-C', repo, sub, 'list', '--porcelain'], capture_output=True, text=True)
if r.returncode != 0:
    print(f'{vcs} {sub} list failed')
    sys.exit(2)
home = os.path.realpath(os.path.join(repo, '.claude', 'worktrees'))
trees = [l[len('worktree '):] for l in r.stdout.splitlines() if l.startswith('worktree ')]
# a worker's git worktree is under .claude/worktrees/; an alt workspace cannot be inside the repository, so there
# a worker's tree is any workspace named agent-*
trees = [t for t in trees if (vcs == 'alt' or os.path.dirname(os.path.realpath(t)) == home) and os.path.basename(t).startswith('agent-')]
owned = {os.path.basename(w.rstrip('/')) for w in open_agents.values() if w}
n, m = len(trees), len(open_agents)
if n <= m:
    print(f"agent worktrees {n} <= open agents {m}")
    sys.exit(0)
extra = [t for t in trees if os.path.basename(t) not in owned] or trees
print(f"agent worktrees {n} > open agents {m}: remove the worktrees of ended agents")
for t in extra:
    print(f"  {t}")
sys.exit(1)
PY
)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    emit INV-6 PASS "$out"
  else
    emit INV-6 FAIL "$(printf '%s\n' "$out" | head -1)"
    printf '%s\n' "$out" | tail -n +2 >&2
    failed+=(INV-6)
  fi
}

# ── run ─────────────────────────────────────────────────────────────────
check_inv1
check_inv2
check_inv3
check_inv4
check_inv5
check_inv6

if [ ${#failed[@]} -eq 0 ]; then
  exit 0
fi

printf 'FAILED: %s\n' "${failed[*]}" >&2
exit 1
