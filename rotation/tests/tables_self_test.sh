#!/usr/bin/env bash
# Which model and effort a role runs on: `agent brief`, `codex-model` and doctor read ~/.config/rotation/ when it exists,
# else the kernel's tables; a broken table there is an error, never a reason to fall back. The shipped agents/*.md follow
# the kernel's own tables only.
#
# Every role is also compared with `tier-model --task <task> --family <family>` when ROTATION_TIER_MODEL or PATH has that
# command; without it a SKIP line says so.
#
# exit: 0 every case passed · 1 otherwise
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixtures/best_helper_lib.sh"

TIER_MODEL=${ROTATION_TIER_MODEL:-$(command -v tier-model)}
skipped=""
if [ -z "$TIER_MODEL" ]; then
  skipped=', SKIPPED the comparison with tier-model (not on PATH, ROTATION_TIER_MODEL not set)'
  echo "SKIP no tier-model command: the roles are compared with the rows of this file only"
fi
brief() {
  (cd "$REPO" && env -u CODEX_THREAD_ID -u CLAUDE_CODE_SESSION_ID ROTATION_AGENT_FAMILY="$1" ROTATION_PROJECT_DIR="$REPO" \
    ROTATION_PROJECT_SH=/dev/null ROTATION_STATE_DIR="$TMP/none" ROTATION_CONF=/dev/null bash "$BIN/agent_brief.sh" "$2" 2>&1)
}
short() { python3 -c 'import json,sys; b=json.loads(sys.argv[1]); print(b["task"], b["model"], b["effort"])' "$(brief "$1" "$2")"; }
# stdin: `<type> <task> <claude model> <effort> <codex model> <effort>`
compare_roles() {
  local ty task cm ce xm xe fam
  while read -r ty task cm ce xm xe; do
    eq "$1: $ty, claude" "$(short claude "$ty")" "$task $cm $ce"
    eq "$1: $ty, codex" "$(short codex "$ty")" "$task $xm $xe"
    [ -n "$TIER_MODEL" ] || continue
    for fam in claude codex; do
      eq "$1: $ty, $fam, as the tier-model command says" "$(short "$fam" "$ty")" \
        "$task $(cd "$REPO" && "$TIER_MODEL" --task "$task" --family "$fam" | cut -f2,3 | tr '\t' ' ')"
    done
  done
}
# the kernel's own tables are read only while ~/.config/rotation is absent; the fixture made one for worker-backend
worker_backend_none
compare_roles 'kernel tables' <<'ROWS'
designer design claude-fable-5-2 medium gpt-6.3-astra medium
reviewer-plan plan-review claude-fable-5-2 medium gpt-6.3-astra medium
debug debug claude-fable-5-2 medium gpt-6.3-astra medium
reviewer code-review claude-opus-5-5 medium gpt-6.2-sol medium
worker implement claude-opus-5-5 medium gpt-6.2-sol medium
worker-sonnet implement-first claude-sonnet-5-5 medium gpt-6.2-sol medium
worker-mech mechanical claude-opus-5-5 medium gpt-6.2-sol medium
research research claude-sonnet-5-5 low gpt-6.2-sol low
collector collect claude-sonnet-5-5 low gpt-6.2-sol low
executor manage claude-opus-5-5 medium gpt-6.2-sol medium
ROWS
PUB="$HOME/.config/rotation"
mkdir -p "$PUB"
cp "$KDIR/tiers.tsv" "$KDIR/tasks.tsv" "$PUB/"
worker_backend subagent
# a new best row, a canary that names this project, one that names another, and one without a scope
{
  printf 'n1\tbest\tclaude\tclaude-next-6\thigh\tactive\t2026-12-18\ttest\t-\tt1\t-\n'
  printf 'n2\tlean\tcodex\tgpt-next\tlow\tcanary\t2026-12-18\ttest\t-\tt6\tother,repo\n'
  printf 'n3\tmain\tclaude\tclaude-elsewhere\tlow\tcanary\t2026-12-18\ttest\t-\tt3\tother\n'
  printf 'n4\tmain\tcodex\tgpt-unscoped\tlow\tcanary\t2026-12-18\ttest\t-\tt4\t-\n'
} >> "$PUB/tiers.tsv"
compare_roles 'published tables' <<'ROWS'
designer design claude-next-6 high gpt-6.3-astra medium
reviewer-plan plan-review claude-next-6 high gpt-6.3-astra medium
debug debug claude-next-6 high gpt-6.3-astra medium
reviewer code-review claude-opus-5-5 medium gpt-6.2-sol medium
worker implement claude-opus-5-5 medium gpt-6.2-sol medium
worker-sonnet implement-first claude-sonnet-5-5 medium gpt-6.2-sol medium
worker-mech mechanical claude-opus-5-5 medium gpt-6.2-sol medium
research research claude-sonnet-5-5 low gpt-next low
collector collect claude-sonnet-5-5 low gpt-next low
executor manage claude-opus-5-5 medium gpt-6.2-sol medium
ROWS
eq 'codex-model reads the published table' "$(cd "$REPO" && bash "$BIN/codex_model.sh" research)" '{"model":"gpt-next","reasoning_effort":"low"}'
eq 'the shipped definitions do not follow it' "$(bash "$BIN/gen_agents.sh" --check; echo $?)" 0

# ── doctor ──────────────────────────────────────────────────────────────
fresh claude
doctor() { run bash "$BIN/doctor.sh" 2>&1; }
out=$(doctor)
has 'doctor names the published tables and their checksums' "$out" "^PASS tables $PUB tiers=[0-9a-f]{12} tasks=[0-9a-f]{12}$"
has 'doctor: helper mode with marspot-peer' "$out" '^PASS best.via helper, '
eq 'doctor: a role run as a helper has no definition to drift' "$(grep -c '^WARN agents.model' <<<"$out")" 0
worker_backend subagent
has 'doctor, subagent: warns of a definition that differs, with both models and the table' "$(doctor)" \
  "^WARN agents.model designer: agents/designer.md runs on claude-fable-5-2 medium, row n1 says claude-next-6 high \($PUB tiers=[0-9a-f]{12} tasks="
worker_backend helper "$TMP/path/marspot-peer"
printf 'ROTATION_BEST_VIA=sometimes\n' > "$CONF"
out=$(doctor)
has 'doctor: any ROTATION_BEST_VIA left in the conf is a warning to delete it' "$out" \
  '^WARN conf.ROTATION_BEST_VIA is no longer read: .*worker-backend.*delete the line'
eq '…not a FAIL' "$(grep -c '^FAIL conf.ROTATION_BEST_VIA' <<<"$out")" 0
printf 'ROTATION_BEST_VIA=subagent\n' > "$CONF"
out=$(doctor)
has 'doctor: ROTATION_BEST_VIA=subagent is the same warning' "$out" '^WARN conf.ROTATION_BEST_VIA is no longer read'
has '…and best.via still passes on the helper implementation' "$out" '^PASS best.via helper, '
: > "$CONF"
# PATH without any marspot-peer
nopeer=""
IFS=: read -r -a dirs <<<"$PATH"
for d in ${dirs[@]+"${dirs[@]}"}; do [ -x "$d/marspot-peer" ] || nopeer="$nopeer${nopeer:+:}$d"; done
has 'doctor: worker-backend names marspot-peer, none on PATH: best.via passes with that path' \
  "$(PATH="$nopeer" doctor)" "^PASS best.via helper, $TMP/path/marspot-peer$"
printf '#!/bin/sh\necho helper\n' > "$PUB/worker-backend"
has 'doctor: worker-backend names no path, none on PATH: best.via fails' "$(PATH="$nopeer" doctor)" \
  '^FAIL best.via .*names no marspot-peer and none is on PATH'
has 'doctor: worker-backend names no path, marspot-peer on PATH: best.via passes with that one' "$(doctor)" \
  "^PASS best.via helper, $TMP/path/marspot-peer$"
out=$(PATH="$nopeer" launch designer --task-file "$TASK" 2>&1); rc=$?
has 'launch without marspot-peer stops' "$rc $out" '^2 agent launch: .*names no marspot-peer and none is on PATH'
eq '…and records nothing' "$(py 'len(of("agent.dispatch"))')" 0
worker_backend helper "$TMP/path/marspot-peer"

# ── a broken published table ────────────────────────────────────────────
for broken in empty short missing; do
  cp "$KDIR/tiers.tsv" "$KDIR/tasks.tsv" "$PUB/"
  case "$broken" in
    empty) : > "$PUB/tasks.tsv" ;;
    short) cut -f1-5 "$KDIR/tiers.tsv" > "$PUB/tiers.tsv" ;;
    missing) mv "$PUB/tasks.tsv" "$TMP/tasks.away" ;;
  esac
  out=$(brief claude designer); rc=$?
  has "a published table that is $broken: agent brief stops and names it" "$rc $out" "^2 agent brief: $PUB/t"
  out=$(launch designer --task-file "$TASK" 2>&1); rc=$?
  has "a published table that is $broken: launch stops" "$rc $out" "^2 agent launch: $PUB/t"
  has "a published table that is $broken: doctor fails" "$(doctor)" "^FAIL tables $PUB/t"
done
# a registration goes on: the agent is already running
register() { run env ROTATION_AGENT_ID="$1" ROTATION_AGENT_TYPE="$2" bash "$BIN/agent_log.sh" start "$1-name" worker claude-fable-5-2 2>&1; }
out=$(register a1 debug); rc=$?
has 'a broken table: the agent is registered, with a warning' "$rc $(flat "$out")" "^0 .*registered without its tier: $PUB/tasks.tsv"
eq '…under the role of its type, its tier unavailable' \
  "$(py 'last("agent.start")["agent"]["id"], last("agent.start")["agent"]["role"], checks[-1]["expected"]')" "('a1', 'worker', {'model': 'unavailable'})"
has '…and the table is in the hook error log' "$(cat "$STATE/hook-errors.log")" "agent_log.*$PUB/tasks.tsv"
out=$(register a2 nosuch); rc=$?
has 'an unknown type is still refused' "$rc $out" "^2 .*unknown role type 'nosuch'"

# ── a published path that is no directory ───────────────────────────────
rm -rf "${PUB:?}"
for broken in link file; do
  if [ "$broken" = link ]; then ln -s "$TMP/nowhere" "$PUB"; else rm -f "${PUB:?}"; echo x > "$PUB"; fi
  out=$(brief claude designer); rc=$?
  has "~/.config/rotation is a $broken: agent brief stops" "$rc $out" "^2 agent brief: $PUB: not a directory"
  has "~/.config/rotation is a $broken: doctor fails" "$(doctor)" "^FAIL tables $PUB: not a directory"
done

echo
echo "tables_self_test: $pass passed, $fail failed$skipped"
[ "$fail" -eq 0 ]
