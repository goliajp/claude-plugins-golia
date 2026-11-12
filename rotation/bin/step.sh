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
#   step.sh add <id> <text...>        plan a step (appended in order; an id is planned once per round)
#   step.sh start <id>                the step is being worked on
#   step.sh note <id> <text...>       a checkpoint inside the step: what exists now and where it is
#                                     (branch, sha, remote log, file) — enough to continue without redoing
#   step.sh done <id> <evidence...>   finished; the evidence is a sha, a log, a reading — not a sentence
#   step.sh drop <id> <reason...>     will not be done this round; the reason goes to the handoff
#   step.sh list [--json]             the round's steps in order: [x] done, [>] started, [-] dropped, [ ] planned
#   step.sh next                      the first step that is neither done nor dropped (its last note with it);
#                                     prints nothing and exits 1 when none is left
#
# Steps are facts in events.jsonl (step.add / step.start / step.note / step.done / step.drop, with the
# round's rotationId); list and next are read from them. exit: 0 · 1 nothing left (next) · 2 usage or an
# id not planned / planned twice / closed twice

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { echo "usage: step.sh add|start|note|done|drop <id> [text...] | list [--json] | next" >&2; exit 2; }
[ "$#" -ge 1 ] || usage
CMD=$1; shift
RID=$(autorun_current_rotation_id)

view() {  # view list|json|next|state <id>
  python3 - "$EVENTS_LOG" "$RID" "$@" <<'PY'
import json, sys
log, rid, mode = sys.argv[1], sys.argv[2], sys.argv[3]
steps, order = {}, []
try:
    for line in open(log):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        k = e.get("kind", "")
        if not k.startswith("step.") or e.get("rotationId") != rid:
            continue
        s = e.get("step") if isinstance(e.get("step"), dict) else {}
        i = str(s.get("id") or "")
        if not i:
            continue
        if k == "step.add":
            if i not in steps:
                steps[i] = {"id": i, "text": s.get("text", ""), "state": "planned", "note": None, "evidence": None, "at": e.get("at")}
                order.append(i)
            continue
        if i not in steps:
            continue
        st = steps[i]
        st["at"] = e.get("at")
        if k == "step.start" and st["state"] == "planned":
            st["state"] = "started"
        elif k == "step.note":
            st["note"] = s.get("text", "")
            if st["state"] == "planned":
                st["state"] = "started"
        elif k == "step.done":
            st["state"], st["evidence"] = "done", s.get("evidence", "")
        elif k == "step.drop":
            st["state"], st["evidence"] = "dropped", s.get("reason", "")
except OSError:
    pass
rows = [steps[i] for i in order]
if mode == "state":
    i = sys.argv[4]
    print(steps[i]["state"] if i in steps else "absent")
elif mode == "json":
    print(json.dumps(rows, ensure_ascii=False))
elif mode == "next":
    for st in rows:
        if st["state"] in ("planned", "started"):
            print("%s\t%s\t%s\t%s" % (st["id"], st["state"], st["text"], st["note"] or ""))
            break
    else:
        sys.exit(1)
else:
    mark = {"planned": "[ ]", "started": "[>]", "done": "[x]", "dropped": "[-]"}
    done = sum(1 for st in rows if st["state"] == "done")
    print("steps %s: %d planned, %d done, %d dropped" % (rid, len(rows), done, sum(1 for st in rows if st["state"] == "dropped")))
    for st in rows:
        tail = ""
        if st["state"] in ("done", "dropped") and st["evidence"]:
            tail = " — " + st["evidence"]
        elif st["state"] == "started" and st["note"]:
            tail = " — at: " + st["note"]
        print("%s %s  %s%s" % (mark[st["state"]], st["id"], st["text"], tail))
PY
}

case "$CMD" in
  list) if [ "${1:-}" = --json ]; then view json; else view list; fi; exit 0 ;;
  next) view next; exit $? ;;
  add|start|note|done|drop) ;;
  *) usage ;;
esac
[ "$#" -ge 1 ] || usage
ID=$1; shift
case "$ID" in ''|*[!A-Za-z0-9._-]*) echo "step.sh: id '$ID' must be letters, digits, . _ -" >&2; exit 2 ;; esac
TEXT="$*"
STATE=$(view state "$ID")
# event.sh nests the dotted keys and validates the kind
rec() { bash "$SCRIPT_DIR/event.sh" "$@" >/dev/null || exit 2; }
case "$CMD" in
  add)
    [ -n "$TEXT" ] || { echo "step.sh: add needs the step's text" >&2; exit 2; }
    [ "$STATE" = absent ] || { echo "step.sh: step '$ID' is already planned this round ($STATE)" >&2; exit 2; }
    rec step.add "step.id=$ID" "step.text=$TEXT" ;;
  start)
    case "$STATE" in absent) echo "step.sh: step '$ID' is not planned (step.sh add first)" >&2; exit 2 ;; done|dropped) echo "step.sh: step '$ID' is already $STATE" >&2; exit 2 ;; esac
    rec step.start "step.id=$ID" ;;
  note)
    [ -n "$TEXT" ] || { echo "step.sh: note needs text" >&2; exit 2; }
    case "$STATE" in absent) echo "step.sh: step '$ID' is not planned (step.sh add first)" >&2; exit 2 ;; done|dropped) echo "step.sh: step '$ID' is already $STATE" >&2; exit 2 ;; esac
    rec step.note "step.id=$ID" "step.text=$TEXT" ;;
  done)
    [ -n "$TEXT" ] || { echo "step.sh: done needs the evidence (a sha, a log, a reading)" >&2; exit 2; }
    case "$STATE" in absent) echo "step.sh: step '$ID' is not planned (step.sh add first)" >&2; exit 2 ;; done|dropped) echo "step.sh: step '$ID' is already $STATE" >&2; exit 2 ;; esac
    rec step.done "step.id=$ID" "step.evidence=$TEXT" ;;
  drop)
    [ -n "$TEXT" ] || { echo "step.sh: drop needs the reason" >&2; exit 2; }
    case "$STATE" in absent) echo "step.sh: step '$ID' is not planned (step.sh add first)" >&2; exit 2 ;; done|dropped) echo "step.sh: step '$ID' is already $STATE" >&2; exit 2 ;; esac
    rec step.drop "step.id=$ID" "step.reason=$TEXT" ;;
esac
echo "step: $CMD $ID"
