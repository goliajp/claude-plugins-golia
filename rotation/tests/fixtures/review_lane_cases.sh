# shellcheck shell=bash
lane_event() {
  local lane=$1
  shift
  run env ROTATION_LANE="$lane" ROTATION_STATE_DIR="$TMP/$lane" bash "$BIN/event.sh" "$@"
}
for lane in redlane bluelane; do
  mkdir -p "$TMP/$lane" "$TMP/$lane-verdict"
  printf 'r-%s
' "$lane" > "$TMP/$lane/rotation.current"
  lane_event "$lane" agent.start "agent.name=$lane" "agent.id=$lane" agent.role=reviewer agent.review.family=codex     agent.review.type=reviewer agent.review.dispatch=same-generation agent.review.step=s1 agent.review.attempt=int:1 >/dev/null || exit 1
  lane_event "$lane" agent.end "agent.name=$lane" "agent.id=$lane" agent.review.dispatch=same-generation >/dev/null || exit 1
  printf '{"prevSha":"abc","headSha":"def","checks":[],"rotationId":"r-%s"}
' "$lane" > "$TMP/$lane-verdict/r-$lane.verdict.json"
  printf '<!-- results:begin -->
<!-- results:end -->
' > "$TMP/$lane-verdict/r-$lane.verdict.md"
done
lane_event redlane review.result review.sha=HEAD review.step=s1 review.try=int:1 review.reviewer=redlane review.dispatch=same-generation   review.verdict=pass review.points=int:0 >/dev/null || exit 1
lane_event bluelane review.result review.sha=HEAD review.step=s1 review.try=int:1 review.reviewer=redlane review.dispatch=same-generation   review.verdict=pass review.points=int:0 >/dev/null 2>&1
eq 'matching generation spelling cannot cross to another lane actor' "$?" 2
for lane in redlane bluelane; do
  run env ROTATION_LANE="$lane" ROTATION_STATE_DIR="$TMP/$lane" ROTATION_STAMP_DIR="$TMP"     ROTATION_VERDICT_DIR="$TMP/$lane-verdict" bash "$BIN/close_verdict_fill.sh" "r-$lane" >/dev/null || exit 1
done
python3 - "$TMP" <<'PYTEST'
from pathlib import Path
import json, sys
root = Path(sys.argv[1])
for lane, expected in (("redlane", "linked"), ("bluelane", "missing")):
    result = json.loads((root / f"{lane}-verdict" / f"r-{lane}.verdict.json").read_text())["results"]["reviewEvidence"]
    row = result["dispatches"][0]
    assert result["completed"] == 1 and row["dispatch"] == "same-generation"
    assert row["reviewers"] == [lane] and row["status"] == expected
PYTEST
eq 'each lane fill reads its own log, even when both generations use the same spelling' "$?" 0
