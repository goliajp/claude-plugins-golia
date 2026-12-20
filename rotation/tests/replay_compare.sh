#!/usr/bin/env bash
#
# rotation kernel — replay real projects' state through two kernels and compare what they print.
#
# usage: replay_compare.sh [--current <kernel dir>] [--candidate <kernel dir>] [--remote] [--tries N] [--keep]
#                          <project dir>...
#
#   --current    the kernel in use (a plugin `rotation/` directory); default: each project's
#                .claude/rotation/kernel.path
#   --candidate  the kernel to release; default: the kernel this script belongs to
#   --remote     keep the projects' remote probe / grep / collect commands (default: blanked for both
#                kernels, so a runner's log moving between two runs is not read as a difference)
#   --tries      how many times an unstable comparison is retried (default 3)
#   --keep       keep the temporary directory and print its path
#
# For each project the state directory (.claude/rotation-state, every lane's state under it) is copied once
# into a temporary directory. Each kernel then runs, lane by lane, against a fresh copy of that snapshot at
# the same path, so no run sees an event another one wrote and nothing is written to the project's state:
#   recover.sh --no-probe · recover.sh --json --no-probe · watchdog.sh --once · lanes.sh --one <lane> ·
#   stats.sh · stats.sh --effect · stats.sh --suggest · doctor.sh (last: it records an event)
# The project's repository, conf, project.sh and agent transcripts are read in place (read-only); a lane is run
# with ROTATION_LANE and ROTATION_STATE_DIR pointed at its copy, never through the --all modes, which would
# resolve every lane to the project's own state. The clock the recovery reads (ROTATION_NOW) is pinned to the
# snapshot time, and so is the time the kernels stamp on the events they write (a `date` first on their PATH).
# Both clocks give the same value, as in production where ROTATION_NOW is unset, so a kernel that reads `date`
# where it should read ROTATION_NOW prints the same here: the replay cannot catch that, the self-tests must.
# Kernel and copy paths are replaced by <KERNEL> and <STATE>, and each kernel's own version where it is printed as
# `kernel <version>` / `kernel=<version>` by <VERSION>, before comparing.
#
# Records check: the candidate also runs against the snapshot with one event of each record-only kind the dispatch
# hooks and the watchdog write (agent.dispatch, agent.verified, agent.deviation, agent.unverified, permit.issue,
# permit.use, deviation.reported), of every other kind the candidate's kinds.tsv counts as no activity (the plan,
# bundle, round-plan, account, notice and step-14 records; not step.carry, rplan.start and round.unbundled, which
# are the round's state) and of one kind with no row appended
# to every lane's events log at the snapshot time. Its recover.sh and watchdog.sh output must equal the candidate's
# without them: those events are records, never a sign of the executor's activity.
#
# The kernels run in the order current, candidate, current. A project still changing (a lane committing, a
# transcript being written) can make the two current runs differ; that comparison is retried, and after
# --tries it is reported UNSTABLE rather than as a difference of the candidate.
#
# Output: one line per project — `SAME <project> lanes=<n> outputs=<m>`, `DIFF <project>` followed by a
# unified diff (current → candidate), or `UNSTABLE <project>` followed by the diff between the two current
# runs — then `RECORDS-SAME <project>` or `RECORDS-DIFF <project>` with the diff (without → with the records;
# a RECORDS-DIFF counts as a difference). Last line `REPLAY SAME`, `REPLAY DIFF n=<projects>` or
# `REPLAY UNSTABLE n=<projects>`.
#
# exit: 0 every project the same · 1 a difference · 3 unstable (no difference found) · 2 usage

set -u
SELF_KERNEL="$(cd "$(dirname "$0")/.." && pwd)"
usage() { echo "usage: replay_compare.sh [--current DIR] [--candidate DIR] [--remote] [--tries N] [--keep] <project dir>..." >&2; exit 2; }

CURRENT=""; CANDIDATE="$SELF_KERNEL"; REMOTE=0; TRIES=3; KEEP=0; PROJECTS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --current) [ "$#" -ge 2 ] || usage; CURRENT=$2; shift 2 ;;
    --candidate) [ "$#" -ge 2 ] || usage; CANDIDATE=$2; shift 2 ;;
    --remote) REMOTE=1; shift ;;
    --tries) [ "$#" -ge 2 ] || usage; case "$2" in ''|*[!0-9]*|0) usage ;; esac; TRIES=$2; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -*) usage ;;
    *) PROJECTS+=("$1"); shift ;;
  esac
done
[ "${#PROJECTS[@]}" -gt 0 ] || usage
for k in "$CURRENT" "$CANDIDATE"; do
  [ -z "$k" ] || [ -f "$k/bin/lib.sh" ] || { echo "replay_compare: not a kernel directory: $k" >&2; exit 2; }
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/rotation-replay.XXXXXX")
if [ "$KEEP" -eq 1 ]; then echo "kept: $TMP" >&2; else trap 'rm -rf "${TMP:?}"' EXIT; fi

# a `date` first on the kernels' PATH that answers the current time with the snapshot time (REPLAY_DATE_NOW): the
# event writer stamps at and ts with `date`, not ROTATION_NOW, and a later command of the same run prints the stamp
# (watchdog.sh --once records close.overdue, lanes.sh shows it as lastEvent). Any other use of date goes to the real one.
# An unset or empty REPLAY_DATE_NOW fails the call instead of stamping the epoch (`date -r ""` answers 0)
REAL_DATE=$(command -v date)
if "$REAL_DATE" -d @0 >/dev/null 2>&1; then pin='-d "@${REPLAY_DATE_NOW:?}"'; else pin='-r "${REPLAY_DATE_NOW:?}"'; fi
mkdir -p "$TMP/clock"
cat > "$TMP/clock/date" <<EOF
#!/bin/sh
for a in "\$@"; do case "\$a" in -u|+*) ;; *) exec '$REAL_DATE' "\$@" ;; esac; done
exec '$REAL_DATE' $pin "\$@"
EOF
chmod +x "$TMP/clock/date"

# lanes of a project, one per line `<ROTATION_LANE value>|<name>`, the way lane_lib.sh autorun_lanes lists them
project_lanes() {
  local claude=$1/.claude d n first
  if [ -f "$claude/rotation/rotation.conf" ]; then
    first=$(sed -n 's/^[[:space:]]*ROTATION_LANE_NAME[[:space:]]*=[[:space:]]*//p' "$claude/rotation/rotation.conf" | tail -1 | tr -d '[:space:]')
    printf '|%s\n' "${first:-main}"
  fi
  for d in "$claude"/rotation-lanes/*/; do
    [ -f "$d/rotation.conf" ] || continue
    n=$(basename "$d")
    case "$n" in *[!a-z0-9-]*) continue ;; esac
    printf '%s|%s\n' "$n" "$n"
  done
}

# write_wrapper <project.sh> <out>: a project.sh that sources the real one and, unless --remote, blanks the
# commands that reach a runner
write_wrapper() {
  {
    printf '[ -f %q ] && . %q\n' "$1" "$1"
    [ "$REMOTE" -eq 1 ] || printf 'unset ROTATION_REMOTE_PROBE_CMD ROTATION_REMOTE_GREP_CMD ROTATION_REMOTE_COLLECT_CMD\n'
  } > "$2"
}

# run_kernel <kernel> <project> <snapshot> <work> <now> <out>: every command of every lane, into <out>
run_kernel() {
  local kernel=$1 proj=$2 snap=$3 work=$4 now=$5 out=$6 val name state psh wrap c rc
  rm -rf "${work:?}"
  mkdir -p "$work"
  cp -Rp "$snap" "$work/state"
  : > "$out"
  while IFS='|' read -r -u 3 val name; do
    if [ -z "$val" ]; then
      state="$work/state"; psh="$proj/.claude/rotation/project.sh"
    else
      state="$work/state/lanes/$val"; psh="$proj/.claude/rotation-lanes/$val/project.sh"
      mkdir -p "$state"
      # a lane reads the project's one claims file (lib.sh CLAIMS_FILE); with ROTATION_STATE_DIR set it would
      # look beside the lane's state instead
      [ -e "$state/claims.jsonl" ] || [ ! -e "$work/state/claims.jsonl" ] || ln -s "$work/state/claims.jsonl" "$state/claims.jsonl"
    fi
    wrap="$work/project-${val:-main}.sh"
    write_wrapper "$psh" "$wrap"
    # doctor.sh last: it records a doctor.result event, which every later reading of the log would show
    for c in "recover.sh --no-probe" "recover.sh --json --no-probe" "watchdog.sh --once" \
             "lanes.sh --one $name" "stats.sh" "stats.sh --effect" "stats.sh --suggest" "doctor.sh"; do
      printf '### lane=%s %s\n' "$name" "$c" >> "$out"
      # shellcheck disable=SC2086
      (cd "$proj" && env -i HOME="$HOME" PATH="$TMP/clock:$PATH" REPLAY_DATE_NOW="$now" USER="${USER:-}" LANG="${LANG:-C}" TMPDIR="${TMPDIR:-/tmp}" \
        ROTATION_PROJECT_DIR="$proj" ROTATION_LANE="$val" ROTATION_STATE_DIR="$state" \
        ROTATION_PROJECT_SH="$wrap" ROTATION_NOW="$now" \
        bash "$kernel/bin/"$c </dev/null >> "$out" 2>&1)
      rc=$?
      printf 'exit=%d\n' "$rc" >> "$out"
    done
  done 3< <(project_lanes "$proj")
  # the paths that differ by construction
  python3 - "$out" "$kernel" "$work" <<'PY'
import re, sys
path, kernel, work = sys.argv[1:4]
text = open(path, encoding="utf-8", errors="replace").read()
text = text.replace(work, "<STATE>").replace(kernel.rstrip("/"), "<KERNEL>")
m = re.search(r'^ROTATION_KERNEL_VERSION="([^"]+)"', open(kernel.rstrip("/") + "/bin/lib.sh").read(), re.M)
if m:
    text = re.sub(r"(kernel[= ])" + re.escape(m.group(1)) + r"(?![0-9A-Za-z.])", r"\1<VERSION>", text)
open(path, "w", encoding="utf-8").write(text)
PY
}

# inject_records <snapshot> <copy> <now>: the snapshot with one event of each record-only kind appended to every
# lane's events log, stamped <now> and with the log's last rotationId
inject_records() {
  rm -rf "${2:?}"
  cp -Rp "$1" "$2"
  python3 - "$2" "$3" "$CANDIDATE/kinds.tsv" <<'PY'
import datetime, glob, json, os, sys
root, now, kinds = sys.argv[1], int(sys.argv[2]), sys.argv[3]
at = datetime.datetime.fromtimestamp(now, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
for log in [os.path.join(root, "events.jsonl")] + sorted(glob.glob(os.path.join(root, "lanes", "*", "events.jsonl"))):
    if not os.path.isfile(log):
        continue
    last = {}
    for line in open(log, encoding="utf-8", errors="replace"):
        try:
            last = json.loads(line)
        except ValueError:
            pass
    base = {"at": at, "ts": now, "rotationId": last.get("rotationId"), "head": last.get("head")}
    if "lane" in last:
        base["lane"] = last["lane"]
    check = {"dispatch": "toolu_replay", "toolUseId": "toolu_replay", "agentId": "a-replay", "subagentType": "rotation:worker",
             "type": "worker", "expected": {"model": "claude-opus-5-5", "effort": "medium"},
             "actual": {"model": "claude-sonnet-5-5", "effort": "low"}, "diff": ["model", "effort"], "reason": None}
    rows = [
        {"kind": "agent.dispatch", "dispatch": {"id": "toolu_replay", "mode": "observe", "decision": "allow",
                                                "caller": {"agentId": None, "session": "replay"}, "subagentType": "rotation:worker",
                                                "type": "worker", "toolUseId": "toolu_replay", "expected": check["expected"]}},
        {"kind": "agent.verified", "check": check},
        {"kind": "agent.deviation", "check": check},
        {"kind": "agent.unverified", "check": dict(check, reason="no transcript path in the payload")},
        {"kind": "permit.issue", "permit": {"id": "p-replay", "type": "worker", "model": "claude-fable-5-2", "effort": "medium"}},
        {"kind": "permit.use", "permit": {"id": "p-replay", "dispatch": "toolu_replay"}},
        {"kind": "deviation.reported", "reported": {"dispatches": ["toolu_replay"]}},
    ]
    # every other kind the candidate's kinds.tsv counts as no activity (manager.* aside: the readers act on them),
    # with its required fields, and one kind with no row. Also aside, the kinds that are the round's own state though
    # not the executor's activity: step.carry puts a step into the round (one with every field its writer gives is
    # listed as a started step), rplan.start binds the round to a bundle and round.unbundled decides it has none;
    # recover.sh is meant to show them (a step to resume, BIND gone)
    have = {r["kind"] for r in rows} | {"step.carry", "rplan.start", "round.unbundled"}
    for line in (open(kinds, encoding="utf-8") if os.path.isfile(kinds) else []):
        cols = line.rstrip("\n").split("\t")
        if line.startswith("#") or len(cols) < 4 or cols[0] == "kind" or cols[2] != "no" or cols[0].endswith(".*") \
                or cols[0].startswith("manager.") or cols[0] in have:
            continue
        r = {"kind": cols[0]}
        for key in ([] if cols[3] == "-" else cols[3].split()):
            node, parts = r, key.split(".")
            for part in parts[:-1]:
                node = node.setdefault(part, {})
            node[parts[-1]] = 1 if parts[-1] == "n" else "replay"
        rows.append(r)
    rows.append({"kind": "replay.unlisted", "replay": {"x": 1}})
    with open(log, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(dict(base, **r), ensure_ascii=False, separators=(",", ":")) + "\n")
PY
}

# recover_watch <out>: only the recover.sh and watchdog.sh sections of a run's output
recover_watch() {
  awk '/^### /{keep = ($0 ~ / (recover|watchdog)\.sh/)} keep' "$1"
}

ndiff=0; nunstable=0; i=0
for proj in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
  i=$((i + 1))
  proj=$(cd "$proj" 2>/dev/null && pwd) || { echo "replay_compare: no such directory: $proj" >&2; exit 2; }
  pname=$(basename "$proj")
  [ -d "$proj/.claude/rotation-state" ] || { echo "replay_compare: $proj has no .claude/rotation-state" >&2; exit 2; }
  cur=$CURRENT
  if [ -z "$cur" ]; then
    cur=$(head -1 "$proj/.claude/rotation/kernel.path" 2>/dev/null)
    [ -n "$cur" ] && [ -f "$cur/bin/lib.sh" ] || { echo "replay_compare: $proj: no usable kernel.path; pass --current" >&2; exit 2; }
  fi
  base="$TMP/$i-$pname"
  mkdir -p "$base"
  cp -Rp "$proj/.claude/rotation-state" "$base/snapshot"
  now=$(date +%s)
  lanes=$(project_lanes "$proj" | wc -l | tr -d ' ')
  verdict=UNSTABLE
  t=0
  while [ "$t" -lt "$TRIES" ]; do
    t=$((t + 1))
    run_kernel "$cur" "$proj" "$base/snapshot" "$base/work" "$now" "$base/current1.out"
    run_kernel "$CANDIDATE" "$proj" "$base/snapshot" "$base/work" "$now" "$base/candidate.out"
    inject_records "$base/snapshot" "$base/injected" "$now"
    run_kernel "$CANDIDATE" "$proj" "$base/injected" "$base/work" "$now" "$base/records.out"
    run_kernel "$cur" "$proj" "$base/snapshot" "$base/work" "$now" "$base/current2.out"
    cmp -s "$base/current1.out" "$base/current2.out" || continue
    if cmp -s "$base/current1.out" "$base/candidate.out"; then verdict=SAME; else verdict=DIFF; fi
    break
  done
  outputs=$(grep -c '^### ' "$base/current1.out")
  case "$verdict" in
    SAME) echo "SAME $pname lanes=$lanes outputs=$outputs tries=$t" ;;
    DIFF) echo "DIFF $pname lanes=$lanes outputs=$outputs tries=$t"
          diff -u --label "current $cur" --label "candidate $CANDIDATE" "$base/current1.out" "$base/candidate.out"
          ndiff=$((ndiff + 1)) ;;
    UNSTABLE) echo "UNSTABLE $pname lanes=$lanes outputs=$outputs tries=$t"
          diff -u --label "current run 1" --label "current run 2" "$base/current1.out" "$base/current2.out"
          nunstable=$((nunstable + 1)) ;;
  esac
  if [ "$verdict" != UNSTABLE ]; then
    recover_watch "$base/candidate.out" > "$base/candidate.rw"
    recover_watch "$base/records.out" > "$base/records.rw"
    if cmp -s "$base/candidate.rw" "$base/records.rw"; then
      echo "RECORDS-SAME $pname sections=$(grep -c '^### ' "$base/candidate.rw")"
    else
      echo "RECORDS-DIFF $pname"
      diff -u --label "candidate" --label "candidate with records" "$base/candidate.rw" "$base/records.rw"
      [ "$verdict" = DIFF ] || ndiff=$((ndiff + 1))
    fi
  fi
done

if [ "$ndiff" -gt 0 ]; then echo "REPLAY DIFF n=$ndiff"; exit 1; fi
if [ "$nunstable" -gt 0 ]; then echo "REPLAY UNSTABLE n=$nunstable"; exit 3; fi
echo "REPLAY SAME"
