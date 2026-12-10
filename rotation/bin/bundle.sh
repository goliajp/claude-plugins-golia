#!/usr/bin/env bash
#
# rotation kernel — the plan / bundle / round-plan layers as events (docs/bundles.md). The manager writes every
# ruling, revision and acceptance through here; nothing about a plan's state is written by hand. Plan files live
# under .claude/bundles/ and are frozen by their sha256 when accepted.
#
#   bundle.sh open <bundle> <goal text…>                 bundle.open (refused after an unmet close with no plan revise)
#   bundle.sh accept <bundle>                            freeze <lane>/<bundle>/bundle.md; bundle.accept with its sha256
#   bundle.sh revise <bundle> --basis <why> <text…>      bundle.revise
#   bundle.sh close <bundle> met|unmet <reading…>        bundle.close
#   bundle.sh rplan check <bundle> <n> [--base <sha>]    the mechanical check of r<n>.plan.md
#   bundle.sh rplan accept <bundle> <n> [--pre]          check, freeze, rplan.accept (stage pre: at the plan's base;
#                                                        final: at HEAD, after the round before it landed)
#   bundle.sh rplan start <bundle> <n>                   rplan.start binding this round to the plan; refused unless
#                                                        the file's sha256 equals the last final acceptance
#   bundle.sh rplan revise <bundle> <n> --basis <why> <text…>
#   bundle.sh plan revise --basis <why> <text…>          plan.revise (freezes bundles/plan.md when it exists)
#   bundle.sh account switch <text…>                     account.switch: an announced account change
#
# exit: 0 recorded · 1 the mechanical check failed · 2 usage, a refused start, a file missing

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
ROTATION_CLAUDE_DIR="$CLAUDE_DIR" ROTATION_LANE_LABEL="${ROTATION_LANE:-${ROTATION_LANE_NAME:-main}}" \
  ROTATION_EVENT_SH="$SCRIPT_DIR/event.sh" ROTATION_WINDOW_LOGS="$(autorun_window_logs)" \
  ROTATION_REPO="${ROTATION_REPO:-$PROJECT_DIR}" exec python3 "$SCRIPT_DIR/bundle_lib.py" "$@"
