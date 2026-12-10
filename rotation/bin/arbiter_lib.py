#!/usr/bin/env python3
"""rotation kernel — the arbiter: what a step's last try asks for next, read from the events by the ladder.

ladder.tsv lists the rungs top to bottom; the first whose trigger holds and whose budget for the step's class is not
spent is the suggestion. The signals are facts in the log: checks (gate.end, preflight.end, remote.end of a gate,
pre-flight or close segment, whose sha is the try's commit or a descendant of it), review.result and debug.result
for the step and try, step.fail, quota.hit in the try, and the dispatch hook's checks (agent.deviation,
agent.unverified) for agents dispatched for the step. A failure with a verdict (a failing check, a failing review,
step.fail) is the product's; one without (a job that timed out or was abandoned, an adapter exit 64/75/124/255, a
quota, debug cause=env) is the environment's.

Each suggestion is recorded once, as arbiter.suggest, under the key <rotationId>/<lane>/<step>/<planVersion>/<try>/
<action>: read, compare and append happen under rotation-state/arbiter.lock. A key already on record prints that
suggestion again with `duplicate`. A try that had a suggestion other than pass never gets pass.

usage: arbiter_lib.py <events log> <rid> <lane> <repo> <kernel dir> <state dir> <event.sh>
                      [--step ID] [--after WHAT --rc N [--sha SHA]]
"""
import fcntl
import hashlib
import json
import os
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from step_lib import SIZE, TIERS, bound, class_rows, git, read_events, steps, table  # noqa: E402

ENV_RC = (64, 75, 124, 255)
CHECK_REMOTES = ('gate', 'preflight', 'close-segment')


def ladder(kdir):
    return {r['action']: r for r in table(os.path.join(kdir, 'ladder.tsv'))}


def budgets(rungs, cls):
    """action → budget (None = not counted) for the class, with the project's overrides"""
    out = {}
    for a, r in rungs.items():
        v = r.get(f'budget_{cls}', '-')
        out[a] = None if v in ('-', '') else int(v)
    if os.environ.get('ROTATION_PLAN_MODE') == 'bundles':
        out['escalate'], out['debug'] = 0, 0
    for item in (os.environ.get('ROTATION_LADDER_BUDGETS') or '').split(','):
        if '=' in item:
            a, n = item.split('=', 1)
            if a.strip() in out and n.strip().isdigit():
                out[a.strip()] = int(n)
    return out


def covers(repo, sha, check_sha):
    if not sha or not check_sha:
        return False
    if sha.startswith(check_sha) or check_sha.startswith(sha):
        return True
    return git(repo, 'merge-base', '--is-ancestor', sha, check_sha) is not None


def same(a, b):
    return bool(a and b) and (a.startswith(b) or b.startswith(a))


def check_of(events, tr, repo):
    """the try's check: the latest on its own sha, else the first on a descendant; None when there is none"""
    done = tr.get('done') or {}
    sha, since = done.get('sha'), done.get('ts') or tr['ts']
    found = []
    for e in events:
        if (e.get('ts') or 0) < since:
            continue
        k = e.get('kind')
        if k == 'gate.end' and isinstance(e.get('gate'), dict):
            g = e['gate']
            res = ('fail', f"gate:fail({g.get('fail')})") if (g.get('fail') or 0) > 0 else ('pass', 'gate:pass')
            found.append((e, g.get('sha'), res, {'gate': g.get('sha'), 'log': g.get('log')}))
        elif k == 'preflight.end' and isinstance(e.get('preflight'), dict):
            p = e['preflight']
            res = ('fail', 'preflight:FAIL') if p.get('result') == 'FAIL' else ('pass', 'preflight:pass')
            found.append((e, p.get('sha'), res, {'preflight': p.get('sha')}))
        elif k == 'remote.end' and isinstance(e.get('remote'), dict) and e['remote'].get('kind') in CHECK_REMOTES:
            r = e['remote']
            st = r.get('status')
            if st == 'fail':
                res = ('fail', f"remote.end:fail({r.get('rc')})")
            elif st in ('timeout', 'abandoned'):
                res = ('env', f"remote.end:{st}({r.get('rc')})")
            else:
                continue
            found.append((e, r.get('sha'), res, {'remote': r.get('log')}))
    mine = [f for f in found if covers(repo, sha, f[1])]
    exact = [f for f in mine if same(sha, f[1])]
    pick = exact[-1] if exact else (mine[0] if mine else None)
    if pick is None:
        return None
    return {'state': pick[2][0], 'reason': pick[2][1], 'evidence': pick[3], 'ts': pick[0].get('ts') or 0}


def for_step(events, kind, key, sid, tr):
    out = [e for e in events if e.get('kind') == kind and isinstance(e.get(key), dict)
           and e[key].get('step') == sid and e[key].get('try') == tr['try']]
    return out[-1][key] if out else None


def window(events, st, tr):
    nxt = next((t['ts'] for t in st['tries'] if t['try'] > tr['try']), None)
    return [e for e in events if (e.get('ts') or 0) >= tr['ts'] and (nxt is None or (e.get('ts') or 0) < nxt)]


def launch_of(events, st, tr):
    """('deviation'|'no-evidence', reason) or (None, evidence of the launch: ok | none | unknown)"""
    if not any(e.get('kind') == 'agent.dispatch' for e in events):
        return None, 'unknown'
    win = window(events, st, tr)
    mine = [e for e in win if e.get('kind') == 'agent.dispatch' and (e.get('dispatch') or {}).get('step') == st['id']]
    if not mine:
        return None, 'none'
    for e in win:
        c = e.get('check') if isinstance(e.get('check'), dict) else {}
        if c.get('step') != st['id']:
            continue
        if e.get('kind') == 'agent.deviation':
            k = (c.get('diff') or ['type'])[0]
            exp = (c.get('expected') or {}).get(k) if isinstance(c.get('expected'), dict) else None
            act = (c.get('actual') or {}).get(k) if isinstance(c.get('actual'), dict) else None
            return 'deviation', f"deviation:{k}(expected {exp}, actual {act})"
        if e.get('kind') == 'agent.unverified' and 'not in the transcript' in str(c.get('reason') or '') \
                or e.get('kind') == 'agent.unverified' and 'transcript not found' in str(c.get('reason') or ''):
            return 'no-evidence', 'no-evidence'
    return None, 'ok'


def used(st, tr, action, rows):
    if action == 'replan':
        return len(st['replans'])
    return sum(1 for t in st['tries'] if t.get('as') == action and t['planVersion'] == tr['planVersion'] and t['try'] <= tr['try'])


def reviewed_by(events, rv):
    """a review counts once its writer is known as a reviewer: a check or a registration of a reviewer type"""
    who = rv.get('reviewer')
    for e in events:
        c = e.get('check') if isinstance(e.get('check'), dict) else {}
        a = e.get('agent') if isinstance(e.get('agent'), dict) else {}
        if c.get('agentId') == who and str(c.get('subagentType') or '').split(':')[-1].startswith('reviewer'):
            return True
        if e.get('kind') == 'agent.start' and a.get('role') == 'reviewer' and who in (a.get('id'), a.get('name')):
            return True
    return False


def signals(events, st, tr, ctx):
    """the try's facts: hard (reasons), env (reason, what), review, debug, launch, pending (what is missing)"""
    repo = ctx['repo']
    chk = check_of(events, tr, repo)
    if ctx.get('rc') in ENV_RC and covers(repo, (tr.get('done') or {}).get('sha'), ctx.get('sha')):
        chk = {'state': 'env', 'reason': f"{ctx['after']}:rc({ctx['rc']})", 'evidence': {'rc': ctx['rc']}, 'ts': 1 << 62}
    rv = for_step(events, 'review.result', 'review', st['id'], tr)
    dbg = for_step(events, 'debug.result', 'debug', st['id'], tr)
    hard, env = [], None
    if chk and chk['state'] == 'fail':
        hard.append(chk['reason'])
    if rv and rv.get('verdict') == 'fail':
        hard.append(f"review:fail({rv.get('points')})")
    if tr.get('fail') and not tr['fail']['final']:
        quota = any(e.get('kind') == 'quota.hit' for e in window(events, st, tr))
        if quota:
            env = ('quota.hit', 'agent')
        else:
            hard.append(f"step.fail({tr['fail']['evidence']})")
    if chk and chk['state'] == 'env':
        env = (chk['reason'], 'job')
    if dbg and dbg.get('cause') == 'env':
        env = ('debug:env', 'agent')
    pending = []
    if not hard and not env:
        if not tr.get('done'):
            pending.append('step not done')
        elif tr['done'].get('sha'):
            if not chk:
                pending.append('no check on its commit')
            row = ctx['classes'].get(st.get('class') or '')
            if row and row.get('review') == 'commit' and not (rv and rv.get('verdict') == 'pass'):
                pending.append('review pending')
    return {'check': chk, 'hard': hard, 'env': env, 'review': rv, 'debug': dbg, 'pending': pending,
            'launch': launch_of(events, st, tr)}


def flags_of(st, tr, row):
    out = []
    f = st['features'].get(tr['try']) or {}
    if st.get('class') is None:
        out.append('no-class')
    if f.get('outOfClaim') is not None and bound(row, 'max_out_of_claim') is not None and f['outOfClaim'] > bound(row, 'max_out_of_claim'):
        out.append(f"out-of-claim({f['outOfClaim']})")
    for k, col in (('calls', 'max_calls'), ('maxContext', 'max_context')):
        if f.get(k) is not None and bound(row, col) is not None and f[k] > bound(row, col):
            out.append(f"overrun:{k}({f[k]})")
    if tr.get('inferred'):
        out.append('inferred')
    return out


def decide(st, tr, sig, ctx):
    """(action, rung, reason, extra) for the try"""
    rungs = ctx['ladder']
    b = budgets(rungs, st.get('class') or 'general')
    fail = tr.get('fail') or {}
    if fail.get('final'):
        return 'to-manager', 7, f"step.fail final({fail.get('evidence')})", {}
    lk, lreason = sig['launch']
    failing = bool(sig['hard'] or sig['env'])
    if lk and failing:
        if b['launch-chain'] is None or used(st, tr, 'launch-chain', rungs) < b['launch-chain']:
            return 'launch-chain', 1, lreason, {}
        return 'to-manager', 7, f"launch-chain budget spent: {lreason}", {}
    if sig['debug'] and sig['debug'].get('cause') == 'plan':
        if used(st, tr, 'replan', rungs) < (b['replan'] or 0):
            return 'replan', 6, 'debug:plan', {}
        return 'to-manager', 7, 'replan budget spent: debug:plan', {}
    if sig['env'] and not sig['hard']:
        if used(st, tr, 'rerun-same', rungs) < (b['rerun-same'] or 0):
            return 'rerun-same', 2, sig['env'][0], {'what': sig['env'][1]}
        return 'to-manager', 7, f"rerun-same budget spent: {sig['env'][0]}", {}
    if sig['hard']:
        return ladder_down(st, tr, sig, b, rungs)
    if sig['pending']:
        return 'wait', None, ', '.join(sig['pending']), {}
    extra = {'flags': [f"launch:{lreason}"]} if lk else {}
    return 'pass', 0, 'clean', extra


def ladder_down(st, tr, sig, b, rungs):
    reason = ', '.join(sig['hard'])
    if used(st, tr, 'retry-same', rungs) < (b['retry-same'] or 0):
        return 'retry-same', 3, reason, {}
    below_best = tr.get('tier') in TIERS[:-1]
    esc_left = used(st, tr, 'escalate', rungs) < (b['escalate'] or 0)
    if below_best and esc_left:
        return 'escalate', 4, reason, {'toTier': TIERS[TIERS.index(tr['tier']) + 1]}
    if used(st, tr, 'debug', rungs) < (b['debug'] or 0):
        return 'debug', 5, reason, {}
    if not b['debug'] and (not below_best or not esc_left) and used(st, tr, 'replan', rungs) < (b['replan'] or 0):
        return 'replan', 6, reason, {}
    return 'to-manager', 7, f"budgets spent: {reason}", {}


def would_permit(events, st, tr, to_tier, kdir):
    tiers = table(os.path.join(kdir, 'tiers.tsv'))
    row = [t for t in tiers if t['tier'] == to_tier and t['family'] == 'claude' and t['status'] in ('active', 'canary')]
    row = row[-1] if row else {}
    disp = [e['dispatch'] for e in events if e.get('kind') == 'agent.dispatch' and isinstance(e.get('dispatch'), dict)
            and e['dispatch'].get('step') == st['id']]
    sub = (disp[-1].get('subagentType') if disp else None) or 'rotation:worker'
    return {'subagentType': sub, 'model': row.get('model'), 'effort': row.get('effort'), 'fromTier': tr.get('tier'), 'toTier': to_tier}


def verdict_problem(kind, doc, events):
    """event.sh's check of review.result / debug.result: what is wrong, or None"""
    key = kind.split('.')[0]
    v = doc.get(key) if isinstance(doc.get(key), dict) else {}
    if not isinstance(v.get('step'), str) or not v['step'] or not isinstance(v.get('try'), int) or isinstance(v.get('try'), bool):
        return f"{kind} needs {key}.step= and {key}.try=int:<n>"
    if kind == 'debug.result':
        if v.get('cause') not in ('code', 'plan', 'env') or not v.get('report'):
            return 'debug.result needs debug.cause=code|plan|env and debug.report=<path or text>'
        return None
    if v.get('verdict') not in ('pass', 'fail') or not isinstance(v.get('points'), int) or not v.get('reviewer'):
        return 'review.result needs review.verdict=pass|fail review.points=int:<n> review.reviewer=<agent id or name>'
    who = v['reviewer']
    # the writer is a reviewer of the round and not the step's implementer: an agent registered or checked as a
    # reviewer type, or, while its own check has not come yet, a reviewer type dispatched and not yet answered
    impl = any(isinstance(e.get('check'), dict) and e['check'].get('agentId') == who and e['check'].get('step') == v['step']
               and not str(e['check'].get('subagentType') or '').split(':')[-1].startswith('reviewer') for e in events)
    if impl:
        return f"review.reviewer '{who}' implemented step {v['step']}: a step is not reviewed by its own implementer"
    known = reviewed_by(events, v) or any(
        e.get('kind') == 'agent.dispatch' and str((e.get('dispatch') or {}).get('subagentType') or '').split(':')[-1].startswith('reviewer')
        for e in events)
    if not known:
        return f"review.reviewer '{who}' is no reviewer of this log: no reviewer was dispatched or registered"
    return None


def infer_tries(events, st, rungs):
    """observe mode: a dispatch for the step after a non-pass suggestion on its last try, with no step.try after it,
    opens the next try as that suggestion (inferred)"""
    while st['tries']:
        tr = st['tries'][-1]
        sug = [e['arbiter'] for e in events if e.get('kind') == 'arbiter.suggest' and isinstance(e.get('arbiter'), dict)
               and e['arbiter'].get('step') == st['id'] and e['arbiter'].get('try') == tr['try']
               and e['arbiter'].get('action') not in ('pass', 'to-manager')]
        if not sug:
            return
        s_ts = max(e.get('ts') or 0 for e in events if e.get('kind') == 'arbiter.suggest'
                   and (e.get('arbiter') or {}).get('key') == sug[-1].get('key'))
        d = next((e for e in events if e.get('kind') == 'agent.dispatch' and (e.get('ts') or 0) > s_ts
                  and (e.get('dispatch') or {}).get('step') == st['id']), None)
        if d is None:
            return
        act = sug[-1]['action']
        counts = (rungs.get(act) or {}).get('counts_attempt') == 'yes'
        tier = ((d['dispatch'].get('expected') or {}).get('tier')) or sug[-1].get('toTier') or tr['tier']
        moved = {k: tr[k] for k in ('done', 'fail') if tr.get(k) and tr[k]['ts'] > (d.get('ts') or 0)}
        for k in moved:
            tr[k] = None
        st['tries'].append({'try': tr['try'] + 1, 'attempt': tr['attempt'] + (1 if counts else 0), 'as': act,
                            'tier': tier, 'base': (tr.get('done') or {}).get('sha') or tr.get('base'),
                            'ts': d.get('ts') or 0, 'planVersion': st['planVersion'], 'done': moved.get('done'),
                            'fail': moved.get('fail'), 'inferred': True})


def key_of(ctx, st, tr, action):
    return f"{ctx['rid']}/{ctx['lane'] or '-'}/{st['id']}/{tr['planVersion'] or '-'}/{tr['try']}/{action}"


def line_of(s, dup=False, report_only=False):
    out = (f"ARBITER {s['action']} step={s['step']} try={s['try']} attempt={s['attempt']} class={s['class'] or '-'} "
           f"tier={s['tier']} rung={s['rung']}")
    if s.get('what'):
        out += f" what={s['what']}"
    out += f" key={s['key']} reason={s['reason']}"
    if s.get('flags'):
        out += ' flags=' + ','.join(s['flags'])
    if s.get('commit') is False:
        out += ' report-only'
    if s.get('wouldPermit'):
        w = s['wouldPermit']
        out += f" wouldPermit={w['subagentType']}:{w['model']}/{w['effort']}"
    if s.get('permit'):
        out += f" permit={s['permit']}"
    return out + (' duplicate' if dup else '')


def record(ctx, kind, doc):
    r = subprocess.run(['bash', ctx['event_sh'], kind, f"{kind.split('.')[0]}=raw:{json.dumps(doc, ensure_ascii=False)}"]
                       if kind != 'permit.issue' else ['bash', ctx['event_sh'], kind] + [f"permit.{k}={v}" for k, v in doc.items()],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(f"arbiter: {kind} not recorded: {r.stderr.strip()}", file=sys.stderr)
    return r.returncode == 0


def build(ctx, st, tr, events):
    sig = signals(events, st, tr, ctx)
    action, rung, reason, extra = decide(st, tr, sig, ctx)
    if action == 'wait':
        return None, f"ARBITER wait step={st['id']} try={tr['try']} reason={reason}", sig
    row = ctx['classes'].get(st.get('class') or '')
    s = {'key': key_of(ctx, st, tr, action), 'action': action, 'rung': rung, 'step': st['id'],
         'planVersion': tr['planVersion'], 'try': tr['try'], 'attempt': tr['attempt'], 'class': st.get('class'),
         'declaredClass': st.get('declaredClass'), 'tier': tr.get('tier') or 'main', 'reason': reason,
         'signals': {'check': (sig['check'] or {}).get('reason'), 'review': (sig['review'] or {}).get('verdict'),
                     'outOfPlan': (st['features'].get(tr['try']) or {}).get('outOfClaim'),
                     'attempts': tr['attempt'], 'env': sig['env'][0] if sig['env'] else None},
         'flags': flags_of(st, tr, row) + extra.get('flags', []), 'evidence': [sig['check']['evidence']] if sig['check'] else [],
         'launchEvidence': sig['launch'][1] if not sig['launch'][0] else sig['launch'][0], 'mode': ctx['mode'],
         'permit': None, 'supersedes': None}
    if extra.get('what'):
        s['what'] = extra['what']
    if action == 'debug' and os.environ.get('ROTATION_PLAN_MODE') == 'bundles':
        s['commit'] = False
    if action == 'escalate':
        s['wouldPermit'] = would_permit(events, st, tr, extra['toTier'], ctx['kdir'])
    if sig['review'] and not reviewed_by(events, sig['review']):
        s['flags'].append('review-writer-unmatched')
    return s, None, sig


def unattributed(events, cur, ctx, done):
    """steps whose last try has no suggestion yet and whose commit the same failing gate covers: no step is blamed"""
    by_gate = {}
    for st in cur:
        tr = st['tries'][-1] if st['tries'] else None
        if not tr or not (tr.get('done') or {}).get('sha') or tr['try'] in done.get(st['id'], set()):
            continue
        chk = check_of(events, tr, ctx['repo'])
        if chk and chk['state'] == 'fail' and 'gate' in chk['evidence']:
            by_gate.setdefault(chk['evidence']['gate'], []).append(st['id'])
    return {g: ids for g, ids in by_gate.items() if len(ids) > 1}


def run_step(ctx, st, events, prior):
    """(lines, events to record) for the step's last try"""
    tr = st['tries'][-1]
    if any(r['ts'] > tr['ts'] for r in st['replans']):
        return [], []
    out = []
    # under-classified and this try failed: judged from now on as the class its size showed (step.reclass)
    under = [m for m in st['misclassified'] if m.get('try') == tr['try'] and m.get('direction') == 'under']
    if under and signals(events, st, tr, ctx)['hard'] and st.get('class') != under[-1].get('observed'):
        out.append(('step.reclass', {'id': st['id'], 'try': tr['try'], 'from': st.get('class'), 'to': under[-1].get('observed')}))
        st['class'] = under[-1].get('observed')
    s, wait, sig = build(ctx, st, tr, events)
    if s is None:
        return [wait], []
    mine = [p for p in prior if p.get('step') == st['id'] and p.get('try') == tr['try']]
    old = next((p for p in mine if p.get('key') == s['key']), None)
    if old:
        return [line_of(old, dup=True)], []
    # a try once judged failing never passes; a job rerun after the environment failed (rerun-same) may
    judged = [p for p in mine if p.get('action') not in ('pass', 'rerun-same')]
    if s['action'] == 'pass' and judged:
        last = judged[-1]
        return [line_of(last, dup=True)], []
    if mine:
        s['supersedes'] = mine[-1]['key']
    if s['action'] == 'pass' and tr['try'] == 1 and st.get('class') in ('general', 'hard'):
        lower = ctx['classes'].get({'general': 'mech', 'hard': 'general'}[st['class']])
        f = st['features'].get(1) or {}
        if f.get('source') == 'vcs' and lower and all(f.get(k) is not None and (bound(lower, col) is None or f[k] <= bound(lower, col))
                                                     for k, col in SIZE[:3]):
            out.append(('step.misclassified', {'id': st['id'], 'try': 1, 'direction': 'over', 'declared': st['class'],
                                               'observed': lower['class'], 'classifiedBy': st.get('classifiedBy'),
                                               'planVersion': tr['planVersion']}))
    if s['action'] == 'escalate' and ctx['mode'] == 'enforce':
        w = s['wouldPermit']
        s['permit'] = 'p-' + hashlib.sha256(s['key'].encode()).hexdigest()[:12]
        out.append(('permit.issue', {'id': s['permit'], 'type': w['subagentType'].split(':')[-1], 'model': w['model'],
                                     'effort': w['effort'], 'step': st['id'], 'attempt': f"int:{tr['attempt'] + 1}",
                                     'tier': w['toTier']}))
    if ctx['mode'] == 'enforce':
        s.pop('wouldPermit', None) if s['action'] != 'escalate' else None
    out.append(('arbiter.suggest', s))
    return [line_of(s)], out


def run(ctx, only=None):
    lock_path = os.path.join(ctx['state'], 'arbiter.lock')
    os.makedirs(ctx['state'], exist_ok=True)
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
    fcntl.flock(fd, fcntl.LOCK_EX)
    try:
        events = read_events(ctx['log'])
        rungs = ctx['ladder']
        cur = [st for st in steps(events, ctx['rid']).values() if st['tries'] and (only is None or st['id'] == only)]
        if ctx.get('after'):
            # after an adapter run: only the steps whose commit the run covers
            cur = [st for st in cur if ctx.get('sha') and covers(ctx['repo'], (st['tries'][-1].get('done') or {}).get('sha'), ctx['sha'])]
        prior = [e['arbiter'] for e in events if e.get('kind') == 'arbiter.suggest' and isinstance(e.get('arbiter'), dict)
                 and str(e['arbiter'].get('key') or '').startswith(f"{ctx['rid']}/")]
        for st in cur:
            infer_tries(events, st, rungs)
        done = {}
        for p in prior:
            done.setdefault(p.get('step'), set()).add(p.get('try'))
        skip = set()
        for g, ids in unattributed(events, cur, ctx, done).items():
            print(f"ARBITER unattributed steps={','.join(ids)} gate={g} reason=one failing gate covers steps with no verdict yet")
            skip.update(ids)
        for st in cur:
            if st['id'] in skip or st['state'] in ('dropped',):
                continue
            lines, recs = run_step(ctx, st, events, prior)
            for kind, doc in recs:
                record(ctx, kind, doc)
            for l in lines:
                print(l)
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
    return 0


def main(argv):
    if len(argv) < 7:
        print(__doc__.split('\n\n')[-1], file=sys.stderr)
        return 2
    log, rid, lane, repo, kdir, state, event_sh = argv[:7]
    opts, rest = {}, argv[7:]
    while rest:
        if rest[0] in ('--step', '--after', '--rc', '--sha') and len(rest) >= 2:
            opts[rest[0][2:]] = rest[1]
            rest = rest[2:]
        else:
            print(f"arbiter: unknown argument {rest[0]}", file=sys.stderr)
            return 2
    mode = os.environ.get('ROTATION_ARBITER_MODE') or 'observe'
    if mode == 'off':
        return 0
    ctx = {'log': log, 'rid': rid, 'lane': lane, 'repo': repo, 'kdir': kdir, 'state': state, 'event_sh': event_sh,
           'mode': mode, 'ladder': ladder(kdir), 'classes': class_rows(kdir), 'after': opts.get('after'),
           'rc': int(opts['rc']) if (opts.get('rc') or '').isdigit() else None, 'sha': opts.get('sha')}
    return run(ctx, opts.get('step'))


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
