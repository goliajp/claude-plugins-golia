"""Validate and encode one event.sh request."""

import difflib, json, os, re, subprocess, sys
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
    if parts[0] in ('at', 'ts', 'kind', 'rotationId', 'head', 'id', 'run', 'reviewHookRound', 'reviewBasis', 'reviewedFiles', 'splitCarry', 'managerProof', 'managerProofProblem', 'managerStart', '_managerInitial', 'planReview', 'planSha256') or not all(parts):
        fail(f"key '{key}' is reserved or empty")
    for p in parts[:-1]:
        node = node.setdefault(p, {})
        if not isinstance(node, dict):
            fail(f"key '{key}' nests under a value")
    node[parts[-1]] = v
if isinstance(doc.get("bundle"), dict) and "auto" in doc["bundle"]:
    fail("bundle.auto is assigned by the kernel")
if isinstance(doc.get("manager"), dict) and {"replaces", "threadKind", "warning"} & doc["manager"].keys():
    fail("manager.replaces, manager.threadKind and manager.warning are assigned by the kernel")
remote = doc.get('remote') if isinstance(doc.get('remote'), dict) else {}
if 'logFrom' in remote:
    fail('remote.logFrom is assigned by the kernel')
for key in ('agent', 'note'):
    if key in doc and not isinstance(doc[key], dict):
        fail(f"{key}= must be an object (write {key}.name=... / {key}.text=...), not a bare value: readers of the log take it as one")
if kind == 'agent.start' and isinstance(doc.get('agent'), dict) and 'reopened' in doc['agent']:
    fail('agent.reopened is recorded only by trigger.sh')
if kind == 'rotation.start':
    fail('rotation.start is recorded only by hardev agent start of an executor')
if kind in ('agent.start', 'agent.end', 'agent.stop'):
    from helper_lib import forged
    if problem := forged(doc, events_log):
        fail(problem)
if kind in ('agent.end', 'review.result', 'design.review') and 'hook' in doc:
    fail(f'{kind} hook evidence is recorded only by the kernel')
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
if kind == 'remote.start':
    from dispatch_audit import read_events
    from marker_lib import run_start
    if begin := run_start(os.environ['AUTORUN_EVENT_PROJECT'], read_events(events_log), remote):
        remote['logFrom'] = begin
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
if kind == 'remote.end' and remote.get('status') == 'fail' and str(remote.get('rc')).strip() == '75':
    # 75 is a wait for a machine that ran out: the segment ran nothing, so it did not fail
    from dispatch_audit import read_events
    job = remote.get('kind') or next((r.get('kind') for e in reversed(read_events(events_log)) if e.get('kind') == 'remote.start'
                                      and isinstance(r := e.get('remote'), dict) and r.get('log') == remote.get('log')), None)
    if isinstance(job, str) and job.startswith('close.'):
        print(f"event.sh: {job} ended with remote.rc=75: it got no machine and is recorded as remote.status=no-result, not fail", file=sys.stderr)
        remote['status'] = 'no-result'
if kind == 'remote.end' and remote.get('status') not in (None, 'ok', 'fail', 'abandoned', 'timeout', 'no-result'):
    print(f"event.sh: warning: remote.status={str(remote['status'])[:80]!r} is none of ok, fail, abandoned, timeout, no-result; recorded as it is, "
          "and nothing reads it as a result", file=sys.stderr)
if kind == 'executor.waiting' and 'process' in waiting:
    from dispatch_audit import read_events
    from proc_lib import same_process
    pid = waiting['process']
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
        fail('waiting.process=int:<pid> names a shell registered with process.start')
    last = next((e for e in reversed(read_events(events_log)) if e.get('kind') in ('process.start', 'process.end')
                 and isinstance(e.get('process'), dict) and e['process'].get('pid') == pid), None)
    if last is None or last['kind'] == 'process.end' or not same_process(pid, last.get('ts')):
        why = 'no process.start of it' if last is None else 'its process.end is recorded' if last['kind'] == 'process.end' else 'it is not running'
        fail(f"executor.waiting waiting.process={pid}: {why}; the wait would be satisfied at once. Register the shell as it starts "
             "(process.start process.pid=int:$$ at its top) and wait on that pid while it runs")
if kind == 'executor.waiting' and not ((remote.get('log') and remote.get('marker')) or doc.get('workers') or waiting.get('window') or waiting.get('manager') or waiting.get('process')):
    fail('executor.waiting needs remote.log= and remote.marker=, or workers=list:<names>, or waiting.window=<name>, or waiting.process=int:<pid>, or waiting.manager=true')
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
# the kinds table: required fields of the kind's row. A kind with no row, and not the project's own, is refused only in
# a project that lists its kinds: elsewhere scripts write kinds nobody declared, and a refusal would stop them mid-run
if kinds_lib.row(kind) is None and not kinds_lib.project_kind(kind):
    near = difflib.get_close_matches(kind, kinds_lib.rows(), 1)
    refused = os.environ.get('ROTATION_EVENT_KINDS') is not None
    message = (f"unknown kind '{kind}'" + (f", did you mean {near[0]}?" if near else ': it has no row in kinds.tsv.')
               + (' Nothing was recorded.' if refused else " Recorded, never counted as the executor's activity.")
               + " A note goes into executor.note note.text=…; a kind of the project's own is named in"
                 " ROTATION_EVENT_KINDS (rotation.conf)")
    if refused:
        fail(message)
    print(f"event.sh: {message}", file=sys.stderr)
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
        # alt has no --end-of-options, so a value that would parse as an option is refused here
        if verdict["sha"].startswith("-"):
            fail("review.sha does not resolve to a commit")
        vcs = [os.environ.get("ROTATION_VCS_BIN") or "git", "-C", os.environ.get("ROTATION_PROJECT_DIR") or os.getcwd()]
        sha = subprocess.run([*vcs, "rev-parse", "--verify", verdict["sha"] + "^{commit}"],
                             text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        # git resolves ^HEAD to "^<sha>": only a bare commit id counts
        if sha.returncode or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", sha.stdout.strip()):
            fail("review.sha does not resolve to a commit")
        verdict["sha"] = sha.stdout.strip()
        if {"contentBasis", "fileRoots", "line"} & verdict.keys():
            fail("review.contentBasis, review.fileRoots and review.line are assigned by the kernel")
        if "files" in verdict:
            from review_files import ReviewedFiles, Unreadable
            try:
                verdict["files"], verdict["fileRoots"] = ReviewedFiles(
                    os.environ["AUTORUN_EVENT_PROJECT"], vcs[0], verdict["sha"]).read(verdict["files"])
            except Unreadable as problem:
                fail(f"review.files: {problem}")
        if verdict.get("verdict") == "pass":
            from dispatch_audit import read_events
            from review_accounting import Reviews
            from rework_lib import calculate
            from step_branch import judge
            from step_vcs import Vcs
            ledger = Reviews(read_events(events_log), os.environ.get("ROTATION_REVIEW_ROUND"))
            state = calculate(ledger, verdict["step"])
            if state.released >= 0:
                doc["reviewBasis"] = {"release": state.release_event, **judge(
                    Vcs(vcs[2], vcs[0]), ledger, state, verdict["step"], verdict["sha"], "files" in verdict)}
    elif "sha" in verdict:
        fail("design.review uses design.planVersion")
if kind == "step.done" and os.environ.get("ROTATION_REVIEW_ROUND"):
    # read before the log is locked: other events would wait for large files
    from dispatch_audit import read_events
    from review_accounting import Reviews
    from review_files import ReviewedFiles
    from rework_lib import calculate
    done = doc["step"]
    state = calculate(Reviews(read_events(events_log), os.environ["ROTATION_REVIEW_ROUND"]), done["id"])
    if isinstance(done.get("sha"), str) and (passed := state.content_passes.get(done["sha"])):
        reader = ReviewedFiles(os.environ["AUTORUN_EVENT_PROJECT"], os.environ.get("ROTATION_VCS_BIN") or "git", done["sha"])
        doc["reviewedFiles"] = {ident: reader.pass_problem(review) for ident, review in passed.items()}
if kind == "step.branch":
    from dispatch_audit import read_events
    from review_accounting import Reviews
    from step_branch import register
    from step_lib import steps
    from step_vcs import Vcs
    named = doc["step"]
    if {"head", "authored", "committed", "cause", "basis"} & named.keys():
        fail("step.head, step.authored, step.committed, step.cause and step.basis are assigned by the kernel")
    ledger = Reviews(read_events(events_log), os.environ.get("ROTATION_REVIEW_ROUND"))
    if (ledger.rid, named["id"]) not in steps(ledger.events, ledger.rid):
        fail(f"step.id: '{named['id']}' is not a step of this round")
    problem, doc["step"] = register(Vcs(), ledger, named["id"], named["branch"], named.get("base"))
    if problem:
        fail(problem)
if kind == "step.ruling":
    if "managerSession" in doc or "managerAgent" in doc:
        fail("manager identity is taken from the calling session")
    from manager_auth import caller_session

    doc["managerSession"] = caller_session()
    doc["managerAgent"] = os.environ.get("CLAUDE_CODE_AGENT_ID") or os.environ.get("CODEX_THREAD_ID")
if "bundleProtocol" in doc and (kind not in ("bundle.open", "bundle.reading", "bundle.close", "bundle.revise", "bundle.park", "rplan.start") or os.environ.get("ROTATION_BUNDLE_WRITER") != "1"):
    fail("bundleProtocol is recorded by hardev bundle or round")
if kind in ("bundle.reading", "bundle.park") and doc.get("bundleProtocol") != 2:
    fail(f"{kind} is recorded by hardev bundle")
if kind == "lane.accepted":
    fail("lane.accepted is recorded by hardev lane accept")
if kind in ("lane.return.withdrawn", "lane.return.moved", "lane.delivered", "lane.held"):
    command = {"lane.return.withdrawn": "hardev lane withdraw", "lane.return.moved": "hardev lane move-return",
               "lane.delivered": "hardev lane deliver", "lane.held": "hardev lane close"}[kind]
    fail(f"{kind} is recorded by {command}")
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
