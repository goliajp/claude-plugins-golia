#!/usr/bin/env bash
#
# Append one event to events.jsonl. The general entry for the kinds that
# have no script of their own; recover.sh and watchdog.sh read them back.
#
# usage: event.sh <kind> [key=value ...]
#   a dotted key nests:   remote.log=/tmp/x.log  →  {"remote": {"log": "/tmp/x.log"}}
#   value prefixes:       int:<n> · list:a,b,c · raw:<json>   (anything else is a string)
#
# The kinds the recovery tools read, and what each must carry:
#   remote.start      remote.kind= remote.log=  [remote.sha= remote.marker=<regexp of the terminal line> remote.host=]
#                     [remote.platforms=list:<p>,<p>  — a multi-platform gate's summary row: the platforms it expects]
#                     [remote.pid=int: remote.pidStart= remote.launcher=int:]  — remote_run.sh adds these three
#   remote.end        remote.log= (or remote.kind= + remote.sha=)  [remote.status=ok|fail|abandoned|timeout remote.rc=int:]
#                     remote.rc 75 or 124 (a wait that ran out, `timeout`'s code) with remote.status=ok is not
#                     recorded as ok: the status is written as timeout and a line on stderr says so
#   remote.lost       remote.kind= remote.log= remote.reason=ssh-255|no-marker  [remote.sha= remote.marker= remote.host=
#                     remote.pid=int: remote.platform= remote.rc=int:]  — adapter_run.sh gate: the job's end was not
#                     obtained; it is not an end, and `adapter_run.sh gate --collect <sha>` records the end
#   remote.abandon    remote.log= (or remote.kind= + remote.sha=) remote.reason=<why>  — the manager gives up a lost
#                     job (one with a remote.lost and no end; refused otherwise): it is not an end, and the next
#                     close's reaper ends its registered pid, which it spares while the job is lost
#   executor.waiting  remote.log= remote.marker= [remote.host=]   or   workers=list:<name>,<name>
#                     and/or waiting.window=<name>: held while that window is open (window.sh); refused when no
#                     lane's events log has a window.open of that name
#   window.open / window.extend   window.name= window.until=int:<epoch> window.untilAt=<ISO> [window.host= window.reason=]
#   window.close      window.name= [window.reason=]          — window.sh writes these three; call it, not this
#   quota.hit         quota.resets=<epoch | ISO time | HH:MM local>  [quota.agent=<name or id>]
#   process.start     process.pid=int:<pid> [process.what=<label>]  — a shell this round started
#                     (`process.pid=int:$$` at the top of a background command); the trigger's
#                     reaper ends every registered pid still alive, and nothing it was not told about
#   process.end       process.pid=int:<pid>  — that shell finished on its own
#   manager.start / manager.spawn / manager.resume / manager.verify / manager.stop
#                     every one carries managerSession= (the session id, or raw:null when unknown);
#                     spawn and resume need manager.agent=raw:{"id":…[,"name":…]}; resume needs
#                     manager.reason=quota|restart|wake; verify needs manager.checks=raw:{"1":"pass",…}
#                     and manager.result=pass|fail. manager_log.sh builds these; call it, not this.
#   permit.issue      permit.id=<[A-Za-z0-9._-], not issued before in this log> permit.type=<a type of roles.tsv> permit.model=<full name>
#                     permit.effort= permit.step=<the step of the dispatch it allows> [permit.attempt=int: permit.tier=]
#                     — one escalated dispatch of that type and step, in the round it is issued in (the event's
#                     rotationId). Anyone who can run this script can issue one: who may is not checked yet
#   design.review     design.step= design.try=int: design.verdict=pass|fail design.reviewer= design.dispatch=
#                     a qualifying pass clears the first redesign. Two effective code failures record step.redesign;
#                     a repeated redesign needs a manager ruling.
#
# With ROTATION_LANE unset, a call from inside a lane's tree is refused (autorun_lane_of_cwd: under
# .claude/lanes/<lane>/, or a worktree on a lane's branch): there the first lane's log is what the links resolve
# to, and the event would land in the wrong lane's chain. The lane's shim sets ROTATION_LANE.
#
# exit: 0 recorded · 2 usage, a required key missing, or a lane's tree without ROTATION_LANE

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
. "$SCRIPT_DIR/lane_lib.sh"
. "$SCRIPT_DIR/review_effects.sh"

[ "$#" -ge 1 ] || { echo "usage: event.sh <kind> [key=value ...]" >&2; exit 2; }
if [ -z "$ROTATION_LANE" ]; then
  in_lane=$(autorun_lane_of_cwd)
  if [ -n "$in_lane" ]; then
    echo "event.sh: $PWD is lane $in_lane's tree and ROTATION_LANE is unset — run it through the lane's shim .claude/rotation-lanes/$in_lane/event.sh" >&2
    exit 2
  fi
fi
KIND=$1
shift
case "$KIND" in review.rejected|review.unlinked|step.redesign|step.rejected|step.carry|step.reopen) echo "event.sh: $KIND is recorded by review submission" >&2; exit 2 ;; esac

# a wait on a window is checked against every lane's log (a lane waits on a window another lane opened)
[ "$KIND" != executor.waiting ] || export ROTATION_WINDOW_LOGS="$(autorun_window_logs)"
case "$KIND" in
  review.result|design.review|agent.start|agent.end|step.done|step.drop|step.replan|step.ruling|step.add) export ROTATION_REVIEW_ROUND="$(autorun_current_rotation_id)" ;;
esac
pairs=$(python3 - "$SCRIPT_DIR/../roles.tsv" "$EVENTS_LOG" "$KIND" "$@" <<'PY'
import json, os, re, subprocess, sys
roles_tsv, events_log, kind, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(roles_tsv), 'bin'))
import kinds_lib
def fail(msg):
    print(f"event.sh: {msg}", file=sys.stderr)
    raise SystemExit(2)
if not re.fullmatch(r'[a-z]+(\.[a-z]+)+', kind):
    fail(f"kind must look like word.word, got '{kind}'")
if (kinds_lib.row(kind) or {}).get('writer') == 'hook' or kind == 'agent.unverified':
    fail(f"{kind} is recorded only by the kernel")
doc = {}
for arg in args:
    if '=' not in arg:
        fail(f"expected key=value, got '{arg}'")
    key, v = arg.split('=', 1)
    if v.startswith('int:'):
        try:
            v = int(v[4:])
        except ValueError:
            fail(f"{key}: not an integer")
    elif v.startswith('list:'):
        v = [x for x in v[5:].split(',') if x]
    elif v.startswith('raw:'):
        try:
            v = json.loads(v[4:])
        except ValueError:
            fail(f"{key}: not valid JSON")
    node = doc
    parts = key.split('.')
    if parts[0] in ('at', 'ts', 'kind', 'rotationId', 'head', 'id', 'run', 'reviewHookRound', 'reviewBasis', 'splitCarry') or not all(parts):
        fail(f"key '{key}' is reserved or empty")
    for p in parts[:-1]:
        node = node.setdefault(p, {})
        if not isinstance(node, dict):
            fail(f"key '{key}' nests under a value")
    node[parts[-1]] = v
remote = doc.get('remote') if isinstance(doc.get('remote'), dict) else {}
for key in ('agent', 'note'):
    if key in doc and not isinstance(doc[key], dict):
        fail(f"{key}= must be an object (write {key}.name=... / {key}.text=...), not a bare value: readers of the log take it as one")
if kind == 'agent.end' and 'hook' in doc:
    fail('agent.end hook evidence is recorded only by the kernel')
if kind == 'remote.start' and not (remote.get('kind') and remote.get('log')):
    fail('remote.start needs remote.kind= and remote.log=')
if kind == 'remote.end' and not (remote.get('log') or (remote.get('kind') and remote.get('sha'))):
    fail('remote.end needs remote.log= (or remote.kind= and remote.sha=)')
if kind == 'remote.start' and 'platforms' in remote:
    # a multi-platform gate's summary row: the platforms its run expects, each a gate-<platform> row
    pl = remote['platforms']
    pl = [p for p in pl.split(',') if p] if isinstance(pl, str) else pl
    if not isinstance(pl, list) or not pl or not all(isinstance(p, str) and re.fullmatch(r'[A-Za-z0-9._-]+', p) for p in pl):
        fail('remote.platforms= is a non-empty list of platform names ([A-Za-z0-9._-]+): remote.platforms=list:<p>,<p>')
    remote['platforms'] = pl
if kind == 'remote.lost' and remote.get('reason') not in ('ssh-255', 'no-marker'):
    fail('remote.lost needs remote.reason=ssh-255 or remote.reason=no-marker')
if kind == 'remote.abandon' and not (remote.get('log') or (remote.get('kind') and remote.get('sha'))):
    fail('remote.abandon needs remote.log= (or remote.kind= and remote.sha=) naming the lost job')
if kind == 'remote.abandon' and not remote.get('reason'):
    fail('remote.abandon needs remote.reason=<why the job is given up>')
if kind == 'remote.abandon':
    # only a lost job is given up this way: a job with no remote.lost is ended by the close as it is, and one
    # already ended has nothing left to end
    def names(r):
        return r.get('log') == remote.get('log') if remote.get('log') else (r.get('kind'), r.get('sha')) == (remote.get('kind'), remote.get('sha'))
    state = None
    try:
        with open(events_log, encoding='utf-8', errors='replace') as f:
            for l in f:
                try:
                    e = json.loads(l)
                except ValueError:
                    continue
                r = e.get('remote') if isinstance(e, dict) and isinstance(e.get('remote'), dict) else (
                    e.get('gate') if isinstance(e, dict) and e.get('kind') == 'gate.end' and isinstance(e.get('gate'), dict) else None)
                if r is None or not names(r):
                    continue
                k = e.get('kind')
                if k == 'remote.start':
                    state = 'open'
                elif k == 'remote.lost' and state == 'open':
                    state = 'lost'
                elif k in ('remote.end', 'gate.end'):
                    state = 'ended'
    except OSError:
        pass
    if state != 'lost':
        what = remote.get('log') or f"{remote.get('kind')}@{remote.get('sha')}"
        fail(f"remote.abandon: {what} is not a lost job in {events_log} ("
             + {None: 'no remote.start of it', 'open': 'no remote.lost: the close ends it as it is', 'ended': 'its end is recorded'}[state]
             + "); remote.abandon gives up only a job with a remote.lost and no end")
waiting = doc.get('waiting') if isinstance(doc.get('waiting'), dict) else {}
if kind == 'remote.end' and remote.get('status') == 'ok' and str(remote.get('rc')).strip() in ('75', '124'):
    print(f"event.sh: remote.end with remote.rc={remote['rc']} is a timeout, not ok; recorded as remote.status=timeout", file=sys.stderr)
    remote['status'] = 'timeout'
if kind == 'executor.waiting' and not ((remote.get('log') and remote.get('marker')) or doc.get('workers') or waiting.get('window') or waiting.get('manager')):
    fail('executor.waiting needs remote.log= and remote.marker=, or workers=list:<names>, or waiting.window=<name>, or waiting.manager=true')
if kind == 'executor.waiting' and waiting.get('window'):
    # a window nobody opened reads as one already closed: the wait would be satisfied at once and wake the
    # manager. a lane may wait on a window another lane opened, so every lane's log is read
    name = waiting['window']
    opened = False
    for path in [x for x in os.environ.get('ROTATION_WINDOW_LOGS', events_log).split(':') if x]:
        try:
            with open(path, encoding='utf-8', errors='replace') as f:
                for l in f:
                    if '"window.open"' not in l:
                        continue
                    try:
                        e = json.loads(l)
                    except ValueError:
                        continue
                    if e.get('kind') == 'window.open' and isinstance(e.get('window'), dict) and e['window'].get('name') == name:
                        opened = True
                        break
        except OSError:
            continue
        if opened:
            break
    if not opened:
        fail(f"executor.waiting waiting.window={name}: no window.open of '{name}' in any lane's events log; a wait on a "
             f"window never opened would be satisfied at once. Open it first (window.sh open {name} --until …), or "
             f"wait on what the window's holder runs (remote.log= remote.marker=, or workers=list:…)")
if kind.startswith('window.'):
    win = doc.get('window') if isinstance(doc.get('window'), dict) else {}
    if kind not in ('window.open', 'window.extend', 'window.close'):
        fail(f"unknown window kind '{kind}'")
    if not win.get('name'):
        fail(f'{kind} needs window.name=')
    if kind != 'window.close' and (not isinstance(win.get('until'), int) or isinstance(win.get('until'), bool)):
        fail(f'{kind} needs window.until=int:<epoch>')
if kind == 'quota.hit' and (not isinstance(doc.get('quota'), dict) or doc['quota'].get('resets') in (None, '')):
    fail('quota.hit needs quota.resets=')
if kind in ('process.start', 'process.end'):
    proc = doc.get('process') if isinstance(doc.get('process'), dict) else {}
    if not isinstance(proc.get('pid'), int) or isinstance(proc.get('pid'), bool) or proc['pid'] <= 0:
        fail(f'{kind} needs process.pid=int:<pid>')
if kind.startswith('manager.'):
    if kind not in ('manager.start', 'manager.spawn', 'manager.resume', 'manager.verify', 'manager.stop'):
        fail(f"unknown manager kind '{kind}'")
    if 'managerSession' not in doc:
        fail(f'{kind} needs managerSession= (the session id, or raw:null)')
    m = doc.get('manager') if isinstance(doc.get('manager'), dict) else {}
    agent = m.get('agent') if isinstance(m.get('agent'), dict) else {}
    if kind in ('manager.spawn', 'manager.resume') and not agent.get('id'):
        fail(f'{kind} needs manager.agent=raw:{{"id":…}}')
    if kind == 'manager.resume' and m.get('reason') not in ('quota', 'restart', 'wake'):
        fail('manager.resume needs manager.reason=quota|restart|wake')
    if kind == 'manager.verify' and (not isinstance(m.get('checks'), dict) or not m['checks'] or m.get('result') not in ('pass', 'fail')):
        fail('manager.verify needs manager.checks=raw:{"<n>":"pass|fail",…} and manager.result=pass|fail')
if kind == 'permit.issue':
    pm = doc.get('permit') if isinstance(doc.get('permit'), dict) else {}
    missing = [k for k in ('id', 'type', 'model', 'effort', 'step') if not isinstance(pm.get(k), str) or not pm.get(k)]
    if missing:
        fail('permit.issue needs ' + ' '.join(f'permit.{k}=' for k in missing))
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', pm['id']):
        fail(f"permit.id '{pm['id']}' must be letters, digits, '.', '_' or '-'")
    with open(roles_tsv, encoding='utf-8') as f:
        types = [l.split('\t')[0] for l in f.read().split('\n')[1:] if l and not l.startswith('#')]
    if pm['type'] not in types:
        fail(f"permit.type '{pm['type']}' is not a type of roles.tsv ({', '.join(types)})")
    if 'attempt' in pm and (not isinstance(pm['attempt'], int) or isinstance(pm['attempt'], bool)):
        fail('permit.attempt must be int:<n>')
    # a permit is used once, by its id: a second permit.issue of an id the log already has could never be used
    try:
        with open(events_log, encoding='utf-8', errors='replace') as f:
            for l in f:
                if pm['id'] not in l or '"permit.issue"' not in l:
                    continue
                try:
                    e = json.loads(l)
                except ValueError:
                    continue
                if e.get('kind') == 'permit.issue' and (e.get('permit') or {}).get('id') == pm['id']:
                    fail(f"permit.id '{pm['id']}' was issued before ({e.get('at')}): give this permit a new id")
    except OSError:
        pass
# the kinds table: required fields of the kind's row; a kind with no row is written, with a line on stderr, and is
# never counted as the executor's activity
if kinds_lib.row(kind) is None:
    print(f"event.sh: kind '{kind}' has no row in kinds.tsv: recorded, never counted as the executor's activity", file=sys.stderr)
gone = kinds_lib.missing(kind, doc)
if kind == "bundle.close" and doc.get("bundleProtocol") == 2:
    gone = [field for field in gone if field != "bundle.result"]
if gone:
    fail(f"{kind} needs " + ' '.join(f'{k}=' for k in gone))
# an acceptance or a round's binding carries a sha256 bundle.sh computed after the mechanical check; written by hand
# it would bind a plan nobody checked
if kind in ("review.result", "design.review"):
    key = "review" if kind == "review.result" else "design"
    verdict = doc[key]
    if "ordinal" in verdict or "type" in verdict:
        fail(f"{key}.ordinal and {key}.type are assigned by the kernel")
    if key == "review":
        if not isinstance(verdict.get("sha"), str) or not verdict["sha"]:
            fail("review.result needs review.sha=<reviewed commit>")
        sha = subprocess.run(["git", "-C", os.environ.get("ROTATION_PROJECT_DIR") or os.getcwd(),
                              "rev-parse", "--verify", "--end-of-options", verdict["sha"] + "^{commit}"],
                             text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if sha.returncode:
            fail("review.sha does not resolve to a commit")
        verdict["sha"] = sha.stdout.strip()
        if verdict.get("verdict") == "pass":
            from dispatch_audit import read_events
            from review_accounting import Reviews
            from rework_lib import calculate
            ledger = Reviews(read_events(events_log), os.environ.get("ROTATION_REVIEW_ROUND"))
            state = calculate(ledger, verdict["step"])
            if state.released >= 0:
                clearance = ledger.events[state.released]
                head = clearance.get("head")
                if head:
                    ago = subprocess.run(
                        ["git", "-C", os.environ.get("ROTATION_PROJECT_DIR") or os.getcwd(),
                         "merge-base", "--is-ancestor", head, verdict["sha"]],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    if ago.returncode == 0 and not verdict["sha"].startswith(head):
                        doc["reviewBasis"] = state.release_event
    elif "sha" in verdict:
        fail("design.review uses design.planVersion")
if kind == "step.ruling":
    if "managerSession" in doc or "managerAgent" in doc:
        fail("manager identity is taken from the calling session")
    doc["managerSession"] = os.environ.get("CLAUDE_CODE_SESSION_ID") or (
        "codex:" + os.environ["CODEX_THREAD_ID"] if os.environ.get("CODEX_THREAD_ID") else None
    )
    doc["managerAgent"] = os.environ.get("CLAUDE_CODE_AGENT_ID") or os.environ.get("CODEX_THREAD_ID")
if "bundleProtocol" in doc and (kind not in ("bundle.open", "bundle.reading", "bundle.close", "bundle.revise", "bundle.park", "rplan.start") or os.environ.get("ROTATION_BUNDLE_WRITER") != "1"):
    fail("bundleProtocol is recorded by hardev bundle or round")
if kind in ("bundle.reading", "bundle.park") and doc.get("bundleProtocol") != 2:
    fail(f"{kind} is recorded by hardev bundle")
if kind == "lane.accepted":
    fail("lane.accepted is recorded by hardev lane accept")
if kind in ('round.unbundled', 'round.attributed'):
    fail(f"{kind} is recorded by hardev round")
if kind in ('rplan.accept', 'rplan.start', 'bundle.accept') and os.environ.get('ROTATION_BUNDLE_WRITER') != '1':
    fail(f"{kind} is written only by bundle.sh (hardev rplan|bundle …), which checks and freezes the plan first")
if kind == 'debug.result':
    import arbiter_lib
    if bad := arbiter_lib.debug_problem(doc):
        fail(bad)
for k, v in doc.items():
    print(f"{k}=raw:{json.dumps(v, ensure_ascii=False)}")
PY
) || exit 2
args=()
while IFS= read -r line; do
  [ -n "$line" ] && args+=("$line")
done <<EOF
$pairs
EOF
rec_rc=0
autorun_record_with_review_receipt "$KIND" ${args[@]+"${args[@]}"} || rec_rc=$?
if [ "$rec_rc" -eq 5 ]; then exit 3; fi
if [ "$rec_rc" -eq 3 ]; then
  autorun_after_write
  exit 2
fi
if [ "$rec_rc" -eq 4 ]; then
  autorun_after_write
  echo "event: review.unlinked → $EVENTS_LOG (received without a dispatch step/try)"
  exit 0
fi
if [ "$rec_rc" -ne 0 ]; then
  case "$KIND" in
    gate.*|remote.*)
      if [[ ${ROTATION_GATE_RUN:-} =~ ^[0-9a-f]{32}$ ]]; then
        live="$STATE_DIR/gate-run/$ROTATION_GATE_RUN.live"
        python3 "$SCRIPT_DIR/gate_live.py" write-error "$live" "$KIND" || rm -f "${live:?}"
      fi ;;
  esac
  echo "event.sh: could not append $KIND to $EVENTS_LOG" >&2
  exit 2
fi
echo "event: $KIND → $EVENTS_LOG"
autorun_arbitrate_review
[ "$KIND" != debug.result ] || autorun_arbitrate_debug_result ${args[@]+"${args[@]}"}
