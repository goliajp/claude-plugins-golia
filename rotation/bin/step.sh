#!/usr/bin/env bash
#
# rotation kernel — the round's own roadmap: an ordered list of steps, each with a state, kept as events.
#
# A round is hours long and the session that runs it is interrupted (a quota, an account switch, a machine
# restart). What it has finished must not depend on what the executor remembers: every step is planned,
# started and closed here, a step that was running leaves a checkpoint (`note`) saying where it stands, and
# `next` names the one thing to do now. The executor that resumes reads `list` and continues at `next`;
# nothing recorded as done is done again.
#
#   step.sh add <id> [--class mech|general|hard] [--plan .claude/bundles/main/parser/r1.plan.md#s3] [--claim <glob>]... [--by <who>] <text...>
#                                     plan a step (appended in order; an id is planned once per round). The class
#                                     bounds the step (classes.tsv); without one the step is recorded with class null
#                                     and a warning, or refused under ROTATION_STEP_CLASS=require. The plan version is
#                                     the sha256 (8 hex) of the file's `## step <id>` section (planScope=section), else
#                                     of the whole file (planScope=file). In a round that an rplan.start bound to round
#                                     plans, --plan is required and must lie under one of the bound bundles.
#                                     Relative --plan paths resolve from the project root and are stored as normalized
#                                     project-relative paths with the filename as it appears on disk. The plan identity is
#                                     lane / bundle / r<n>. The current round matches failures by step ID. An earlier
#                                     round matches if any add or replan for that step used the same plan identity.
#   step.sh start <id> [--branch B --worktree W] [--tier T]
#                                     try 1 begins: records the base commit (the branch's head, else HEAD) and the
#                                     branch and worktree (taken from the working directory when it is a linked
#                                     worktree). The step's last checkpoint is its branch's head, read, not recorded
#   step.sh retry <id> --as <action> [--branch B --worktree W] [--tier T]
#                                     the next try, as the ladder's action (launch-chain | rerun-same | retry-same |
#                                     escalate | debug | replan); it reopens a done step
#   step.sh branch <id> --branch <branch or commit> [--base <commit>]
#                                     the step is worked on another branch than the round's tree: its code reviews are
#                                     judged by that branch after a redesign. The base (where the step's own commits
#                                     begin) is taken from the commits its reviews named, else where the branch left the
#                                     others' work
#   step.sh note <id> <text...>       a checkpoint inside the step: what exists now and where it is
#   step.sh done <id> <evidence...>   finished; the evidence is a sha, a log, a reading — not a sentence. When the
#                                     first word is a commit, step.features is computed from base..sha and checked
#                                     against the class (step.misclassified)
#   step.sh reword <id> <commit> --changes <file>
#                                     the last code review found only wording to change, and <commit> holds the changes:
#                                     the file is a JSON list of {"finding": <n>, "before": "…", "after": "…"}, one or
#                                     more for each finding. The kernel compares the commit with the reviewed one and
#                                     refuses when more than the commit message and whole-line comments of
#                                     Rust and Python files changed (docs/steps.md).
#                                     `done` on this commit then needs no further review
#   step.sh fail <id> <evidence...> [--final]
#                                     this try did not work; --final closes the step as failed
#   step.sh replan <id> --plan .claude/bundles/main/parser/r2.plan.md#s3
#                                     the step continues under a new plan version (step.replan from → to), using the same path rules as add
#   step.sh drop <id> <reason...>     will not be done this round; the reason goes to the handoff
#   step.sh list [--all] [--json]     the round's steps in order: [x] done, [>] started, [-] dropped, [!] failed,
#                                     [ ] planned; --all lists open steps of earlier rounds first,
#                                     --json prints the same steps as a JSON list
#   step.sh next                      the first step that is neither done nor dropped (its last note with it);
#                                     prints nothing and exits 1 when none is left
#
# `-h` or `--help` anywhere before a `--` prints this and records nothing; another unknown option in place of the id
# or the text is refused. Text that begins with an option, or holds one of those two words, goes after `--`.
#
# done and fail run the arbiter (arbiter.sh) on the step; its line is advice and its failure never changes
# this script's exit code. exit: 0 · 1 nothing left (next) · 2 usage or an id not planned / planned twice / closed twice

set -u
. "$(dirname "$0")/help.sh" || exit 1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { echo "usage: step.sh add|start|retry|branch|note|reword|done|fail|replan|drop|rule <id> [options] [text...] | list [--all] [--json] | next" >&2; exit 2; }
[ "$#" -ge 1 ] || usage
CMD=$1; shift
RID=$(autorun_current_rotation_id)
view() { python3 "$SCRIPT_DIR/step_lib.py" view "$EVENTS_LOG" "$RID" "$@"; }

case "$CMD" in
  list)
    ALL=""; FORMAT=list
    for arg in "$@"; do
      case "$arg" in --all) ALL=all ;; --json) FORMAT=json ;; '') ;; *) usage ;; esac
    done
    case "$ALL$FORMAT" in json) view json ;; alljson) view all-json ;; alllist) view all "$PROJECT_DIR" ;; *) view list "$PROJECT_DIR" ;; esac
    exit 0 ;;
  next) [ "$#" -eq 0 ] || usage; view next; exit $? ;;
  add|start|retry|branch|note|reword|done|fail|replan|drop|rule) ;;
  *) usage ;;
esac
[ "$#" -ge 1 ] || usage
ID=$1; shift
case "$ID" in ''|-*|*[!A-Za-z0-9._-]*) echo "step.sh: id '$ID' must be letters, digits, . _ - and not begin with -" >&2; exit 2 ;; esac

CLASS=""; PLAN=""; BY=""; AS=""; BRANCH=""; BASE=""; WORKTREE=""; TIER=""; FINAL=0; INTO=""; FROM=""; REASON=""; CHANGES=""; CLAIMS=(); WORDS=()
while [ "$#" -gt 0 ]; do
  [ "$#" -gt "$LITERAL_ARGS" ] || { WORDS+=("$@"); break; }
  # in the text of another command the word is text
  if [ "$CMD:$1" = branch:--base ]; then
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    BASE=$2; shift 2; continue
  fi
  case "$1" in
    --class|--plan|--by|--as|--branch|--worktree|--tier|--claim|--into|--from|--reason|--changes)
      [ "$#" -ge 2 ] || usage
      case "$1" in
        --class) CLASS=$2 ;; --plan) PLAN=$2 ;; --by) BY=$2 ;; --as) AS=$2 ;; --branch) BRANCH=$2 ;;
        --worktree) WORKTREE=$2 ;;
        --into) INTO=$2 ;; --from) FROM=$2 ;; --reason) REASON=$2 ;; --changes) CHANGES=$2 ;; --tier) TIER=$2 ;;
        --claim) while IFS= read -r l; do [ -z "$l" ] || CLAIMS+=("$l"); done < <(printf '%s\n' "$2" | tr -s '[:space:]' '\n') ;;
      esac
      shift 2 ;;
    --final) FINAL=1; shift ;;
    # an option before the text begins is a call that means something else, not evidence; `--` ends the options
    --) shift; WORDS+=("$@"); break ;;
    --class=*|--plan=*|--by=*|--as=*|--branch=*|--worktree=*|--tier=*|--claim=*|--into=*|--from=*|--reason=*|--changes=*|--final=*)
      # with a blank in it, it is a sentence about the option; a claim is refused all the same: it may list globs
      case "$1" in --claim=*) ;; *[[:space:]]*) WORDS+=("$1"); shift; continue ;; esac
      echo "step.sh: '$1' is not read as an option, nothing recorded: write ${1%%=*} <value> (as text it goes after --)" >&2; exit 2 ;;
    --[a-z]*) [ "${#WORDS[@]}" -gt 0 ] || case "$1" in *[!a-z0-9-]*) ;; *) echo "step.sh: unknown option '$1', nothing recorded (text that begins with one goes after --)" >&2; exit 2 ;; esac
      WORDS+=("$1"); shift ;;
    *) WORDS+=("$1"); shift ;;
  esac
done
TEXT="${WORDS[*]+"${WORDS[*]}"}"
case "$BRANCH" in -*|^*) echo "step.sh: branch '$BRANCH' is not a branch name" >&2; exit 2 ;; esac
IFS=$'\037' read -r STATE TRY ATTEMPT CUR_TIER PLANVER PLANFILE STEPCLASS _BASE <<EOF
$(view info "$ID")
EOF
# event.sh nests the dotted keys and validates the kind
rec() {
  local rc=0
  bash "$SCRIPT_DIR/event.sh" "$@" >/dev/null || rc=$?
  case "$rc" in 0) ;; 3) exit 3 ;; *) exit 2 ;; esac
}
# need <state>...: the step is in one of these states, else exit 2
need() {
  local s
  for s in "$@"; do [ "$STATE" = "$s" ] && return 0; done
  [ "$STATE" = absent ] && { echo "step.sh: step '$ID' is not planned (step.sh add first)" >&2; exit 2; }
  echo "step.sh: step '$ID' is already $STATE" >&2; exit 2
}
arbiter() { bash "$SCRIPT_DIR/arbiter.sh" --step "$ID" 2>&1 || true; }
# `<file>[#<section id>]` → plan.* key=value pairs: path, section, version, scope
plan_kv() {
  local file=${1%%#*} suffix=${1#"${1%%#*}"} sec=$ID dir out relative
  case "$1" in *'#'*) sec=${1#*#} ;; esac
  case "$file" in /*) ;; *) file="$PROJECT_DIR/$file" ;; esac
  [ -f "$file" ] || { echo "step.sh: plan file '$file' not found" >&2; exit 2; }
  dir=$(cd "$(dirname "$file")" && pwd -P) || exit 2
  out=$(python3 "$SCRIPT_DIR/plan_path.py" "$dir/${file##*/}" "$PROJECT_DIR" "$CLAUDE_DIR") || exit 2
  file=${out%%$'\n'*} relative=${out#*$'\n'}
  out=$(python3 "$SCRIPT_DIR/step_lib.py" planver "$file" "$sec") || exit 2
  printf '%s\n' "step.plan=$relative$suffix" "step.planVersion=${out%% *}" "step.planScope=${out#* }"
}
# commit_of <word>: the full commit id the word names, empty when it names none. A word read as an option is
# never one (alt has no --end-of-options and answers -h with its help), and git resolves ^X to "^<id>"
commit_of() {
  local out
  case "$1" in -*) return 0 ;; esac
  out=$("$ROTATION_VCS_BIN" -C "$PROJECT_DIR" rev-parse --verify -q "$1^{commit}" 2>/dev/null)
  [[ "$out" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && echo "$out"
  return 0
}
# the branch, worktree and base of a try: given, else the working directory's when it is a linked worktree
where_kv() {
  local top gd cd base
  if [ -z "$BRANCH" ]; then
    gd=$("$ROTATION_VCS_BIN" rev-parse --absolute-git-dir 2>/dev/null); cd=$(cd "$("$ROTATION_VCS_BIN" rev-parse --git-common-dir 2>/dev/null || echo .)" 2>/dev/null && pwd)
    top=$("$ROTATION_VCS_BIN" rev-parse --show-toplevel 2>/dev/null)
    # a worker's linked worktree; a lane's own tree (ROTATION_LANE) is the lane, not a step's branch
    if [ -z "${ROTATION_LANE:-}" ] && [ -n "$gd" ] && [ -n "$cd" ] && [ "$gd" != "$cd" ] && [ "$top" != "$PROJECT_DIR" ]; then
      BRANCH=$("$ROTATION_VCS_BIN" rev-parse --abbrev-ref HEAD 2>/dev/null)
      [ -n "$WORKTREE" ] || WORKTREE=$top
    fi
  fi
  base=""
  [ -z "$BRANCH" ] || base=$(commit_of "$BRANCH")
  # no branch of its own: the lane's head (its base branch in a lane), not the main tree's
  if [ -z "$base" ]; then
    base=$(autorun_git_head)
    [ "$base" = unknown ] && base="" || base=$(commit_of "$base")
  fi
  [ -z "$base" ] || echo "step.base=$base"
  [ -z "$BRANCH" ] || echo "step.branch=$BRANCH"
  [ -z "$WORKTREE" ] || echo "step.worktree=$WORKTREE"
}
kv_lines() { local l; KV=(); while IFS= read -r l; do [ -n "$l" ] && KV+=("$l"); done; }

read_plan() {
  PK=$(plan_kv "$PLAN") || exit 2
  PLAN=${PK%%$'\n'*}
  PLAN=${PLAN#step.plan=}
}

check_bound_plan() {
  local bound root dir file bundle
  bound=$(view bound)
  [ -n "$bound" ] || return 0
  [ -n "$PLAN" ] || { echo "step.sh: this round is bound to ${bound//$'\n'/,}: $CMD needs --plan <its r<n>.plan file>[#<section>]" >&2; exit 2; }
  root=$(cd "$CLAUDE_DIR/bundles" 2>/dev/null && pwd -P)
  file=${PLAN%%#*}
  file=$(python3 -c 'import os,sys; print(os.path.realpath(os.path.join(*sys.argv[1:])))' "$PROJECT_DIR" "$file") || exit 2
  if [ -n "$root" ] && [[ "$file" == "$root/"* ]]; then
    dir=${file#"$root/"}
    while IFS= read -r bundle; do
      case "${dir#*/}" in "$bundle"/*) return 0 ;; esac
    done <<<"$bound"
  fi
  echo "step.sh: --plan $PLAN is not under a bundle this round is bound to (${bound//$'\n'/,})" >&2
  exit 2
}

case "$CMD" in
  add)
    [ -n "$TEXT" ] || { echo "step.sh: add needs the step's text" >&2; exit 2; }
    [ "$STATE" = absent ] || { echo "step.sh: step '$ID' is already planned this round ($STATE)" >&2; exit 2; }
    KV=()
    if [ -n "$CLASS" ]; then
      case "$CLASS" in mech|general|hard) ;; *) echo "step.sh: --class must be mech, general or hard, got '$CLASS'" >&2; exit 2 ;; esac
      KV+=("step.class=$CLASS")
    else
      if [ "${ROTATION_STEP_CLASS:-warn}" = require ]; then
        echo "step.sh: step '$ID' has no class (--class mech|general|hard) and ROTATION_STEP_CLASS=require" >&2; exit 2
      fi
      echo "step.sh: warning: step '$ID' has no class; recorded as class null, its size is not checked (--class mech|general|hard)" >&2
      KV+=("step.class=raw:null")
    fi
    if [ -n "$PLAN" ]; then
      read_plan
      while IFS= read -r l; do KV+=("$l"); done <<<"$PK"
    fi
    check_bound_plan
    [ -z "$BY" ] || KV+=("step.classifiedBy=$BY")
    if [ "${#CLAIMS[@]}" -gt 0 ]; then
      KV+=("step.claim=raw:$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' ${CLAIMS[@]+"${CLAIMS[@]}"})")
    fi
    [ -z "$FROM" ] || KV+=("step.from=$FROM")
    rec step.add "step.id=$ID" "step.text=$TEXT" ${KV[@]+"${KV[@]}"} ;;
  start)
    need planned started
    kv_lines < <(where_kv)
    rec step.start "step.id=$ID" "step.tier=${TIER:-main}" ${KV[@]+"${KV[@]}"} ;;
  retry)
    need started done
    case "$AS" in launch-chain|rerun-same|retry-same|escalate|debug|replan) ;; *) echo "step.sh: retry needs --as launch-chain|rerun-same|retry-same|escalate|debug|replan" >&2; exit 2 ;; esac
    counts=$(awk -F'\t' -v a="$AS" '!/^#/ && $2 == a { print $4 }' "$SCRIPT_DIR/../ladder.tsv")
    next_attempt=$ATTEMPT; [ "$counts" = yes ] && next_attempt=$((ATTEMPT + 1))
    tier=${TIER:-$CUR_TIER}
    if [ -z "$TIER" ]; then
      case "$AS" in
        escalate) case "$CUR_TIER" in lean) tier=main ;; *) tier=best ;; esac ;;
        debug) tier=best ;;
      esac
    fi
    kv_lines < <(where_kv)
    rec step.try "step.id=$ID" "step.try=int:$((TRY + 1))" "step.attempt=int:$next_attempt" "step.as=$AS" "step.tier=${tier:-main}" ${KV[@]+"${KV[@]}"} ;;
  branch)
    [ -n "$BRANCH" ] && [ -z "$TEXT" ] || usage
    need planned started done
    KV=(); [ -z "$BASE" ] || KV+=("step.base=$BASE")
    rec step.branch "step.id=$ID" "step.branch=$BRANCH" ${KV[@]+"${KV[@]}"} ;;
  note)
    [ -n "$TEXT" ] || { echo "step.sh: note needs text" >&2; exit 2; }
    need planned started
    rec step.note "step.id=$ID" "step.text=$TEXT" ;;
  reword)
    [ -n "$TEXT" ] && [ -n "$CHANGES" ] || { echo "step.sh: reword needs the commit and --changes <file>" >&2; exit 2; }
    need planned started
    out=$(cat -- "$CHANGES") || exit 2
    rec step.reword "step.id=$ID" "step.sha=$TEXT" "step.changes=raw:$out" ;;
  done)
    [ -n "$TEXT" ] || { echo "step.sh: done needs the evidence (a sha, a log, a reading)" >&2; exit 2; }
    need planned started
    first=${TEXT%% *}; sha=
    [[ "$first" =~ ^[Rr][Ee][Aa][Dd][Ii][Nn][Gg]([:=]|$) ]] || sha=$(commit_of "$first")
    KV=(); [ -z "$sha" ] || KV+=("step.sha=$sha")
    [ "${TRY:-0}" -gt 0 ] && KV+=("step.try=int:$TRY")
    rec step.done "step.id=$ID" "step.evidence=$TEXT" ${KV[@]+"${KV[@]}"}
    if [ -n "$sha" ]; then
      while IFS=$'\t' read -r kind doc; do
        [ -n "$kind" ] || continue
        rec "$kind" "step=raw:$doc"
        case "$kind" in step.misclassified) echo "step: $ID is larger than class $STEPCLASS allows: $doc" ;; esac
        case "$doc" in *'"check": "no class"'*) echo "step: $ID has no class: its size was not checked" ;; esac
      done < <(python3 "$SCRIPT_DIR/step_lib.py" features "$EVENTS_LOG" "$RID" "$ID" "$sha" "$PROJECT_DIR" "$SCRIPT_DIR/..")
    fi ;;
  fail)
    [ -n "$TEXT" ] || { echo "step.sh: fail needs the evidence (a log, a reading)" >&2; exit 2; }
    need started done
    KV=(); [ "$FINAL" -eq 1 ] && KV+=("step.final=raw:true")
    rec step.fail "step.id=$ID" "step.try=int:${TRY:-0}" "step.evidence=$TEXT" ${KV[@]+"${KV[@]}"} ;;
  replan)
    [ -n "$PLAN" ] || { echo "step.sh: replan needs --plan <file>[#<section id>]" >&2; exit 2; }
    need planned started done
    read_plan
    check_bound_plan
    to=$(printf '%s\n' "$PK" | sed -n 's/^step.planVersion=//p')
    [ "$to" != "$PLANVER" ] || { echo "step.sh: step '$ID' is already at plan version $to" >&2; exit 2; }
    rec step.replan "step.id=$ID" "step.from=${PLANVER:-}" "step.to=$to" "step.plan=$PLAN" ;;
  rule)
    KV=()
    case "$TEXT" in
      split)
        [ -n "$INTO" ] || usage
        KV+=("step.into=list:$INTO") ;;
      abandon) ;;
      change-plan)
        [ -n "$PLAN" ] || usage
        pk=$(plan_kv "$PLAN") || exit 2
        to=$(printf '%s\n' "$pk" | sed -n 's/^step.planVersion=//p')
        KV+=("step.plan=$PLAN" "step.to=$to") ;;
      *) usage ;;
    esac
    rec step.ruling "step.id=$ID" "step.action=$TEXT" "step.reason=$REASON" ${KV[@]+"${KV[@]}"} ;;
  drop)
    [ -n "$TEXT" ] || { echo "step.sh: drop needs the reason" >&2; exit 2; }
    need planned started
    rec step.drop "step.id=$ID" "step.reason=$TEXT" ;;
esac
echo "step: $CMD $ID"
case "$CMD" in done|fail) arbiter ;; esac
exit 0
