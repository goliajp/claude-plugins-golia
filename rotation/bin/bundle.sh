#!/usr/bin/env bash
#
# rotation kernel — the plan / bundle / round-plan layers as events (docs/bundles.md). The manager writes every
# ruling, revision and acceptance through here; nothing about a plan's state is written by hand. Plan files live
# under .claude/bundles/ and are frozen by their sha256 when accepted.
#
#   bundle.sh open <bundle> <goal text…>                 bundle.open (refused after an unmet close with no plan revise)
#   bundle.sh accept <bundle>                            freeze <lane>/<bundle>/bundle.md; bundle.accept with its sha256
#                                                        and its planned rounds (exit 1 when the page names none)
#   accept, rplan accept and rplan start are refused (exit 2) for a bundle whose bundle.open is not in this lane's log
#   bundle.sh revise <bundle> --basis <why> <text…>      bundle.revise
#   bundle.sh close <bundle> met|unmet <reading…>        bundle.close
#   bundle.sh rplan check <bundle> <n> [--base <sha>]    the mechanical check of r<n>.plan.md
#   bundle.sh rplan accept <bundle> <n> [--pre]          check, freeze, rplan.accept (stage pre: at the plan's base;
#                                                        final: at the lane's head, after the round before it landed)
#   bundle.sh rplan start <bundle> <n>                   rplan.start binding this round to the plan; refused unless
#                                                        the file's sha256 equals the last final acceptance and, when
#                                                        the head moved since that acceptance, the check passes again
#
# rplan.accept, rplan.start and bundle.accept are written only through here: event.sh refuses them otherwise.
#   bundle.sh rplan revise <bundle> <n> --basis <why> <text…>
#   bundle.sh plan revise --basis <why> <text…>          plan.revise (freezes bundles/plan.md when it exists)
#   bundle.sh account switch <text…>                     account.switch: an announced account change
#
# exit: 0 recorded · 1 the mechanical check failed · 2 usage, a refused start, a file missing

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
# the head the lane is judged at: its own branch in a lane, not the main tree's HEAD
ROTATION_HEAD=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse "$(autorun_git_head)" 2>/dev/null) || ROTATION_HEAD=HEAD
if [ "${1:-}" = check ]; then
  ROTATION_BUNDLE_WORKTREES=$(rotation_vcs_trees -C "$PROJECT_DIR") || exit "$?"
  export ROTATION_BUNDLE_WORKTREES ROTATION_BUNDLE_PROJECT="$PROJECT_DIR"
  if [ -n "$ROTATION_LANE" ]; then export ROTATION_BUNDLE_BRANCH="${ROTATION_BASE_BRANCH:-}"; fi
fi
HARDEV_LITERAL_ARGS="$LITERAL_ARGS" ROTATION_HEAD="$ROTATION_HEAD" ROTATION_CLAUDE_DIR="$CLAUDE_DIR" ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}" \
  ROTATION_EVENT_SH="$SCRIPT_DIR/event.sh" ROTATION_WINDOW_LOGS="$(autorun_window_logs)" \
  ROTATION_BUNDLE_VCS="$ROTATION_VCS_BIN" ROTATION_BUNDLE_CHECK_CMD="${ROTATION_BUNDLE_CHECK_CMD:-}" \
  ROTATION_REPO="${ROTATION_REPO:-$PROJECT_DIR}" exec python3 "$SCRIPT_DIR/bundle_lib.py" "$@"
