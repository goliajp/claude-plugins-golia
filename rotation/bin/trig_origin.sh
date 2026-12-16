# shellcheck shell=bash

# ── TRIG-12 — no Agent-Origin line on the base branch's unpushed commits ──
# A worker's commits land on the base branch by `cherry-pick --no-commit`, which leaves its trailer behind; a merge
# or a plain cherry-pick carries the trailer along (coin, 2026-12-11: a merged worker branch put a commit with
# `Agent-Origin: uplink4` on develop). The range is <base>@{upstream}..<base>, base = ROTATION_BASE_BRANCH or the
# current branch: pushed history cannot be reworded and is not judged. In a lane it is the lane's own commits,
# <merge-from>..HEAD, merge-from = what lane_close merged (ROTATION_LANE_MERGE_FROM), else ROTATION_MERGE_FROM,
# else develop. Every commit of the range is read, merged branches included. No upstream is a SKIP that says so.
check_trig12() {
  local base range hits n
  if [ -n "$ROTATION_LANE" ]; then
    range="${ROTATION_LANE_MERGE_FROM:-${ROTATION_MERGE_FROM:-develop}}..HEAD"
  else
    base="${ROTATION_BASE_BRANCH:-$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)}"
    if [ -z "$base" ] || [ "$base" = HEAD ]; then
      emit TRIG-12 SKIP "base branch unknown (detached HEAD, no ROTATION_BASE_BRANCH): unpushed commits not checked for Agent-Origin"
      return
    fi
    local up
    up=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse --abbrev-ref --symbolic-full-name "$base@{upstream}" 2>/dev/null)
    if [ -z "$up" ]; then
      emit TRIG-12 SKIP "upstream of $base unknown (no $base@{upstream}): unpushed commits not checked for Agent-Origin"
      return
    fi
    range="$up..$base"
  fi
  if ! hits=$(autorun_origin_commits "$range" 2>/dev/null); then
    emit TRIG-12 FAIL "cannot list $range"
    failed+=(TRIG-12)
    return
  fi
  # .claude/rotation/origin-known.txt: commits already buried under history the project will not rewrite now
  # (one sha of 9+ characters per line, `#` comments); they are named as known and do not fail the gate
  local known_file="$CLAUDE_DIR/rotation/origin-known.txt" known kept="" rest="" line
  if [ -n "$hits" ] && [ -f "$known_file" ]; then
    known=$(sed -e 's/#.*//' -e 's/[[:space:]].*//' "$known_file" | grep -E '^[0-9a-f]{9,}$' | cut -c1-9)
    while IFS= read -r line; do
      if printf '%s\n' "$known" | grep -qx "${line%% *}"; then kept+="${kept:+ }${line%% *}"; else rest+="$line"$'\n'; fi
    done <<<"$hits"
    hits=${rest%$'\n'}
  fi
  local note=""
  [ -z "$kept" ] || note=" (known in origin-known.txt: $kept)"
  if [ -n "$hits" ]; then
    n=$(printf '%s\n' "$hits" | grep -c .)
    emit TRIG-12 FAIL "$n commit(s) in $range carry /$AGENT_ORIGIN_PATTERN/: $(printf '%s\n' "$hits" | paste -sd ';' - | sed 's/;/; /g') — reword them before the push; worker commits land by cherry-pick --no-commit$note"
    failed+=(TRIG-12)
    return
  fi
  emit TRIG-12 PASS "$range: no commit carries /$AGENT_ORIGIN_PATTERN/$note"
}
