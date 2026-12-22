# shellcheck shell=bash
# Check the lane's frozen rotation configuration.

# ── rotation.conf ───────────────────────────────────────────────────────
conf_parsed=1
case "$ROTATION_CONF_ERROR" in
  '') pass conf "$ROTATION_CONF_FILE sha256=${ROTATION_CONF_SHA256:0:12}" ;;
  *'written for conf format'*) pass conf "$ROTATION_CONF_FILE sha256=${ROTATION_CONF_SHA256:0:12}" ;;
  *) fail conf "$ROTATION_CONF_ERROR"; conf_parsed=0 ;;
esac

if [ "$conf_parsed" -eq 1 ]; then
  conf_kernel="${ROTATION_CONF_KERNEL:-}"
  if [ -z "$conf_kernel" ]; then
    fail conf.kernel "ROTATION_CONF_KERNEL missing (kernel $ROTATION_KERNEL_VERSION reads conf format $ROTATION_CONF_FORMAT; write $ROTATION_CONF_FORMAT)"
  elif [ "${conf_kernel%%.*}" != "$ROTATION_CONF_FORMAT" ]; then
    fail conf.kernel "rotation.conf is written for conf format ${conf_kernel%%.*}, kernel $ROTATION_KERNEL_VERSION reads conf format $ROTATION_CONF_FORMAT"
  else
    # a digit after the dot is a kernel minor recorded before 2.0.0; it is not compared
    pass conf.kernel "conf format $ROTATION_CONF_FORMAT · kernel $ROTATION_KERNEL_VERSION"
  fi

  keys_bad=0
  for k in ROTATION_TRIG1_MIN_COMMITS ROTATION_TRIG1_MIN_CLOSED ROTATION_TRIG2_MIN_WALL_SEC ROTATION_TRIG2_MAX_WALL_SEC ROTATION_TRIG5_SAME_AXIS_MAX ROTATION_TRIG5_BENCH_MAX_AGE_DAYS; do
    eval "v=\${$k:-}"
    is_int "$v" || { fail "conf.$k" "must be an integer, got '$v'"; keys_bad=1; }
  done
  for k in ROTATION_COLD_START_WINDOW ROTATION_BOOTSTRAP_ROUNDS ROTATION_WORKER_STALE ROTATION_OPEN_WORKER_STALE ROTATION_CLOSE_LIMIT_SEC; do
    eval "v=\${$k:-}"
    [ -z "$v" ] || is_int "$v" || { fail "conf.$k" "must be an integer when set, got '$v'"; keys_bad=1; }
  done
  # read from the file: nothing reads the key any more, so a value in the environment means nothing either
  grep -qE '^[[:space:]]*ROTATION_WAKE_AFTER[[:space:]]*=' "$ROTATION_CONF_FILE" 2>/dev/null \
    && warn conf.ROTATION_WAKE_AFTER "is no longer read: watchdog.sh --wake sets the wait after a remote.end too; delete the line"
  case "${ROTATION_TRIG2_MEASURE:-trigger}" in trigger|active) ;; *) fail conf.ROTATION_TRIG2_MEASURE "must be trigger or active, got '$ROTATION_TRIG2_MEASURE'"; keys_bad=1 ;; esac
  for k in ROTATION_TRIG1A_MODE ROTATION_TRIG2_MODE; do
    eval "v=\${$k:-enforce}"
    case "$v" in enforce|observe) ;; *) fail "conf.$k" "must be enforce or observe, got '$v'"; keys_bad=1 ;; esac
  done
  read -ra kinds <<< "${ROTATION_EVENT_KINDS:-}"
  for k in ${kinds[@]+"${kinds[@]}"}; do
    [[ "$k" =~ ^[a-z]+(\.[a-z]+)*\.([a-z]+|\*)$ ]] \
      || { fail conf.ROTATION_EVENT_KINDS "'$k' is neither a kind (word.word) nor <prefix>.*; the list is blank-separated and takes no quotes"; keys_bad=1; }
  done
  case "${ROTATION_BUNDLE_MODE:-}" in
    '') ;;
    enforce|observe)
      [ "${ROTATION_PLAN_MODE:-}" = bundles ] || { fail conf.ROTATION_BUNDLE_MODE "requires ROTATION_PLAN_MODE=bundles"; keys_bad=1; } ;;
    *) fail conf.ROTATION_BUNDLE_MODE "must be observe or enforce when set"; keys_bad=1 ;;
  esac
  grep -qE '^[[:space:]]*ROTATION_BEST_VIA[[:space:]]*=' "$ROTATION_CONF_FILE" 2>/dev/null \
    && warn conf.ROTATION_BEST_VIA "is no longer read: this machine's ~/.config/rotation/worker-backend decides whether designer, reviewer-plan and debug run as helpers; delete the line"
  case "${ROTATION_PLAN_REVIEW:-off}" in
    off) ;;
    observe|enforce) [ "${ROTATION_WORKER_BACKEND:-helper}" = helper ] || { fail conf.ROTATION_PLAN_REVIEW "requires this machine's worker implementation to be helper (~/.config/rotation/worker-backend says ${ROTATION_WORKER_BACKEND}): a plan is reviewed before its round only by a helper"; keys_bad=1; } ;;
    *) fail conf.ROTATION_PLAN_REVIEW "must be off, observe or enforce, got '$ROTATION_PLAN_REVIEW'"; keys_bad=1 ;;
  esac
  case "${ROTATION_TRIG8_GATE_COVERAGE:-off}" in on|off) ;; *) fail conf.ROTATION_TRIG8_GATE_COVERAGE "must be on or off, got '$ROTATION_TRIG8_GATE_COVERAGE'"; keys_bad=1 ;; esac
  case "${ROTATION_TRIG9_VERDICT_RED:-off}" in on|off) ;; *) fail conf.ROTATION_TRIG9_VERDICT_RED "must be on or off, got '$ROTATION_TRIG9_VERDICT_RED'"; keys_bad=1 ;; esac
  [ -n "$(printf '%s' "${ROTATION_AXES:-}" | tr -d ' ,')" ] || { fail conf.ROTATION_AXES "must name at least one axis"; keys_bad=1; }
  [ -n "$(printf '%s' "${ROTATION_STAMPS:-}" | tr -d ' ')" ] || { fail conf.ROTATION_STAMPS "must name at least one stamp (TRIG-6 fails on an empty list)"; keys_bad=1; }
  [ -n "${ROTATION_SWEEP_STAMP:-}" ] || { fail conf.ROTATION_SWEEP_STAMP "must name the sweep stamp (TRIG-7 fails without it)"; keys_bad=1; }
  [ -n "${ROTATION_CLOSE_RULES:-}" ] || { fail conf.ROTATION_CLOSE_RULES "must point at the close rules table"; keys_bad=1; }
  [ "$keys_bad" -eq 1 ] || pass conf.keys "thresholds integer, modes legal, axes=${ROTATION_AXES} stamps=${ROTATION_STAMPS} sweepStamp=${ROTATION_SWEEP_STAMP}"
fi

if [ "$conf_parsed" -eq 1 ]; then
  # the kernel reads the value as a decimal integer, so leading zeros are dropped the same way here
  case "${ROTATION_DESIGN_REVIEW_LIMIT:-}" in
    '') ;;
    *[!0123456789]*) fail conf.ROTATION_DESIGN_REVIEW_LIMIT "must be a non-negative integer (0 or unset is off), got '$ROTATION_DESIGN_REVIEW_LIMIT'" ;;
    *) design_limit=$(printf '%s' "$ROTATION_DESIGN_REVIEW_LIMIT" | sed 's/^0*//')
       if [ -z "$design_limit" ]; then
         pass conf.ROTATION_DESIGN_REVIEW_LIMIT "$ROTATION_DESIGN_REVIEW_LIMIT: design review failures are not counted"
       else
         pass conf.ROTATION_DESIGN_REVIEW_LIMIT "a step's $design_limit design review failures in a row are recorded as a step.redesign"
       fi ;;
  esac
fi

if [ "$conf_parsed" -eq 1 ]; then
  case "${ROTATION_DISPATCH_STEP:-warn}" in
    warn|require) ;;
    *) fail conf.ROTATION_DISPATCH_STEP "must be warn or require, got '$ROTATION_DISPATCH_STEP'" ;;
  esac
fi
