# shellcheck shell=bash
# a verdict on a step: the arbiter reads it now (advice only, never this script's exit code)
case "$KIND" in
  review.result|debug.result)
    for a in "${args[@]}"; do
      case "$a" in "${KIND%%.*}=raw:"*)
        sid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("step") or "")' "${a#*=raw:}")
        ROTATION_ARBITER_EXPECTED_ROUND=${ROTATION_REVIEW_ROUND:-} bash "$SCRIPT_DIR/arbiter.sh" --step "$sid" >&2 || true ;;
      esac
    done ;;
esac
