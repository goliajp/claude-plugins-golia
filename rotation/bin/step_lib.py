#!/usr/bin/env python3
"""rotation kernel — the round's steps read back from events.jsonl, for step.sh and arbiter_lib.py.

A step is planned (step.add), started (step.start: try 1, its base commit, branch and worktree), tried again
(step.try), closed (step.done / step.drop / step.fail with final) and, when its plan changes, re-versioned
(step.replan). Each try keeps its own base, tier, plan version and result, so the arbiter can count what was spent
on a step under one plan version. Nothing here is stored besides the events: every view is recomputed.

usage: step_lib.py view <log> <rid> list|json|next|all|info <id> [<repo>]
       step_lib.py planver <file> <section id>                 → `<8 hex> section|file`
       step_lib.py features <log> <rid> <id> <sha> <repo> <kernel dir>   → event lines to record (kind<TAB>json)
"""
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys

CLASSES = ('mech', 'general', 'hard')
TIERS = ('lean', 'main', 'best')


def read_events(path):
    out = []
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            for line in f:
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                if isinstance(e, dict):
                    out.append(e)
    except OSError:
        pass
    return out


def table(path):
    rows, header = [], None
    with open(path, encoding='utf-8') as f:
        for line in f.read().split('\n'):
            if not line or line.startswith('#'):
                continue
            cells = line.split('\t')
            if header is None:
                header = cells
                continue
            rows.append(dict(zip(header, cells)))
    return rows


def class_rows(kdir):
    """class → the row in force (the last one whose status is active or canary)"""
    out = {}
    for r in table(os.path.join(kdir, 'classes.tsv')):
        if r.get('status') in ('active', 'canary'):
            out[r['class']] = r
    return out


def bound(row, col):
    v = (row or {}).get(col, '-')
    return None if v in ('-', '', None) else int(v)


def git(repo, *args):
    try:
        p = subprocess.run([os.environ.get('ROTATION_VCS_BIN') or 'git', '-C', repo, *args], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return p.stdout.strip() if p.returncode == 0 else None


def plan_version(path, sid):
    """sha256 (8 hex) of the plan file's `## step <sid>` section, else of the whole file"""
    text = open(path, encoding='utf-8', errors='replace').read()
    lines, start = text.split('\n'), None
    head = re.compile(r'^##\s+step\s+' + re.escape(sid) + r'(\s|$)')
    for i, l in enumerate(lines):
        if start is None and head.match(l):
            start = i
        elif start is not None and l.startswith('## '):
            return hashlib.sha256('\n'.join(lines[start:i]).encode()).hexdigest()[:8], 'section'
    if start is not None:
        return hashlib.sha256('\n'.join(lines[start:]).encode()).hexdigest()[:8], 'section'
    return hashlib.sha256(text.encode()).hexdigest()[:8], 'file'


def new_step(e, s, i):
    return {'id': i, 'rid': e.get('rotationId'), 'text': s.get('text', ''), 'state': 'planned', 'note': None,
            'evidence': None, 'at': e.get('at'), 'class': s.get('class'), 'declaredClass': s.get('class'),
            'classifiedBy': s.get('classifiedBy'), 'plan': s.get('plan'), 'planVersion': s.get('planVersion'),
            'planScope': s.get('planScope'), 'claim': s.get('claim') if isinstance(s.get('claim'), list) else None,
            'branch': None, 'worktree': None, 'tries': [], 'replans': [], 'misclassified': [], 'features': {},
            'lane': e.get('lane')}


def add_try(st, s, e, as_=None):
    st['tries'].append({'try': s.get('try') or len(st['tries']) + 1, 'attempt': s.get('attempt') or 1,
                        'as': as_ or s.get('as'), 'tier': s.get('tier') or 'main', 'base': s.get('base'),
                        'ts': e.get('ts') or 0, 'planVersion': st['planVersion'], 'done': None, 'fail': None,
                        'inferred': False, 'agentType': s.get('agentType')})


def apply(st, k, s, e):
    st['at'] = e.get('at')
    tr = st['tries'][-1] if st['tries'] else None
    if k == 'step.start':
        if st['state'] == 'planned':
            st['state'] = 'started'
        st['branch'] = s.get('branch') or st['branch']
        st['worktree'] = s.get('worktree') or st['worktree']
        if not st['tries']:
            add_try(st, dict(s, **{'try': 1, 'attempt': 1}), e)
    elif k == 'step.try':
        st['state'], st['evidence'] = 'started', None
        st['branch'] = s.get('branch') or st['branch']
        st['worktree'] = s.get('worktree') or st['worktree']
        add_try(st, s, e)
    elif k == 'step.note':
        st['note'] = s.get('text', '')
        if st['state'] == 'planned':
            st['state'] = 'started'
    elif k == 'step.done':
        st['state'], st['evidence'] = 'done', s.get('evidence', '')
        if tr:
            tr['done'] = {'sha': s.get('sha'), 'evidence': s.get('evidence'), 'ts': e.get('ts') or 0}
    elif k == 'step.reopen' and st['state'] == 'done':
        st['state'], st['evidence'] = 'started', None
        if tr:
            tr['done'] = None
    elif k == 'step.drop':
        st['state'], st['evidence'] = 'dropped', s.get('reason', '')
    elif k == 'step.fail':
        if tr:
            tr['fail'] = {'evidence': s.get('evidence'), 'final': bool(s.get('final')), 'ts': e.get('ts') or 0}
        if s.get('final'):
            st['state'], st['evidence'] = 'failed', s.get('evidence', '')
        elif st['state'] == 'done':
            # found wrong after it was closed: the step is open again
            st['state'], st['evidence'] = 'started', None
    elif k == 'step.replan':
        st['replans'].append({'from': s.get('from'), 'to': s.get('to'), 'ts': e.get('ts') or 0})
        st['planVersion'], st['plan'] = s.get('to'), s.get('plan') or st['plan']
    elif k == 'step.branch' and s.get('cause') == 'registered':
        st['branch'] = s.get('branch') or st['branch']
        if tr:
            tr['base'] = s.get('base') or tr['base']
    elif k == 'step.reclass':
        st['class'] = s.get('to') or st['class']
    elif k == 'step.misclassified':
        st['misclassified'].append(dict(s, ts=e.get('ts') or 0))
    elif k == 'step.features':
        st['features'][s.get('try')] = s


def steps(events, rid=None):
    """(rid, id) → step, in the order planned; rid=None keeps every round"""
    out = {}
    for e in events:
        k = e.get('kind') or ''
        if not k.startswith('step.') or (rid is not None and e.get('rotationId') != rid):
            continue
        s = e.get('step') if isinstance(e.get('step'), dict) else {}
        i = str(s.get('id') or '')
        if not i:
            continue
        key = (e.get('rotationId'), i)
        if k in ('step.add', 'step.carry'):
            out.setdefault(key, new_step(e, s, i))
            if k == 'step.carry':
                out[key]['state'] = 'started'
                out[key]['tries'] = [dict(attempt, done=None, fail=None) for attempt in s.get('tries', [])]
                out[key]['note'] = 'manager ruling carried from ' + (s.get('originRound') or 'previous rotation')
        elif key in out:
            apply(out[key], k, s, e)
    return out


def branch_state(st, repo):
    """the step's branch head, how far it is ahead of the try's base, uncommitted files in its worktree"""
    if not st.get('branch') or not repo:
        return None
    head = git(repo, 'rev-parse', '--short', st['branch'])
    if head is None:
        return {'branch': st['branch'], 'head': None}
    base = st['tries'][-1]['base'] if st['tries'] else None
    ahead = git(repo, 'rev-list', '--count', f"{base}..{st['branch']}") if base else None
    dirty = None
    if st.get('worktree') and os.path.isdir(st['worktree']):
        out = git(st['worktree'], 'status', '--porcelain')
        dirty = len([l for l in (out or '').split('\n') if l]) if out is not None else None
    return {'branch': st['branch'], 'head': head, 'ahead': int(ahead) if ahead else ahead, 'dirty': dirty}


MARK = {'planned': '[ ]', 'started': '[>]', 'done': '[x]', 'dropped': '[-]', 'failed': '[!]'}


def line_of(st, repo, prefix=''):
    tail = ''
    if st['state'] in ('done', 'dropped', 'failed') and st['evidence']:
        tail = ' — ' + st['evidence']
    elif st['state'] == 'started' and st['note']:
        tail = ' — at: ' + st['note']
    cls = f" ({st['class']})" if st.get('class') else ''
    out = '%s%s %s%s  %s%s' % (prefix, MARK[st['state']], st['id'], cls, st['text'], tail)
    b = branch_state(st, repo) if st['state'] == 'started' else None
    if b:
        out += f" · branch {b['branch']} head {b['head'] or '?'}"
        if b.get('ahead') is not None:
            out += f" ahead {b['ahead']}"
        if b.get('dirty'):
            out += f" uncommitted {b['dirty']}"
    return out


def view(log, rid, mode, arg=None, repo=None):
    events = read_events(log)
    if mode in ('all', 'all-json'):
        allst = steps(events)
        old = [st for (r, _), st in allst.items() if r != rid and st['state'] in ('planned', 'started')]
        cur = [st for (r, _), st in allst.items() if r == rid]
        rows = cur
        if mode == 'all':
            for st in old:
                print(line_of(st, repo, prefix=f"{st['rid']} "))
            mode = 'list'
    else:
        rows = list(steps(events, rid).values())
    if mode in ("list", "json", "all-json", "next"):
        from review_accounting import Reviews
        from rework_lib import calculate, effective_order

        ledger = Reviews(events, rid)
        ordered = effective_order(ledger)
        for st in rows:
            state = calculate(ledger, st["id"], ordered)
            if st["state"] in ("planned", "started", "done") and state.status in ("manager-hold", "redesign", "design-required"):
                st["state"] = "started"
                st["note"] = f"{state.status}: redesign {state.count}"
                st["rework"] = state.status
    if mode == 'all-json':
        rows = old + rows
        mode = 'json'
    if mode == 'bound':
        # the bundles this round's rplan.start events bound it to, one per line, in order
        seen = []
        for e in events:
            r = e.get('rplan') if isinstance(e.get('rplan'), dict) else {}
            if e.get('kind') == 'rplan.start' and e.get('rotationId') == rid and r.get('bundle') and r['bundle'] not in seen:
                seen.append(r['bundle'])
        print('\n'.join(seen))
        return 0
    if mode == 'info':
        st = next((s for s in rows if s['id'] == arg), None)
        if st is None:
            print('absent')
            return 0
        tr = st['tries'][-1] if st['tries'] else {}
        print('\x1f'.join(str(x if x is not None else '') for x in (
            st['state'], tr.get('try', 0), tr.get('attempt', 0), tr.get('tier', ''), st['planVersion'],
            st['plan'], st['class'], tr.get('base'))))
    elif mode == 'json':
        print(json.dumps([{k: v for k, v in st.items() if k not in ('features',)} for st in rows], ensure_ascii=False))
    elif mode == 'next':
        for st in rows:
            if st['state'] in ('planned', 'started') and st.get('rework') != 'manager-hold':
                print('%s\t%s\t%s\t%s' % (st['id'], st['state'], st['text'], st['note'] or ''))
                return 0
        return 1
    else:
        done = sum(1 for st in rows if st['state'] == 'done')
        dropped = sum(1 for st in rows if st['state'] == 'dropped')
        failed = sum(1 for st in rows if st['state'] == 'failed')
        print('steps %s: %d planned, %d done, %d dropped' % (rid, len(rows), done, dropped)
              + (f', {failed} failed' if failed else ''))
        for st in rows:
            print(line_of(st, repo))
    return 0


def claims_of(st, events):
    if st.get('claim'):
        return st['claim'], 'step'
    held = {}
    for e in events:
        c = e.get('claim') if isinstance(e.get('claim'), dict) else {}
        if e.get('kind') == 'claim.add' and c.get('glob'):
            held[c['glob']] = True
        elif e.get('kind') == 'claim.drop' and c.get('glob'):
            held.pop(c['glob'], None)
    return (list(held), 'lane') if held else (None, None)


def crates(repo, sha, files):
    tree = git(repo, 'ls-tree', '-r', '--name-only', sha)
    if tree is None:
        return None
    roots = {os.path.dirname(p) for p in tree.split('\n') if os.path.basename(p) in ('Cargo.toml', 'package.json')}
    found = set()
    for f in files:
        d = os.path.dirname(f)
        while True:
            if d in roots:
                found.add(d)
                break
            if not d:
                break
            d = os.path.dirname(d)
    return len(found)


def usage_of(events, sid, since):
    """calls summed and the largest context over the stops of agents dispatched for this step since the try began"""
    ids = {(e.get('dispatch') or {}).get('id') for e in events if e.get('kind') == 'agent.dispatch'
           and isinstance(e.get('dispatch'), dict) and e['dispatch'].get('step') == sid and (e.get('ts') or 0) >= since}
    calls, ctx = None, None
    for e in events:
        d = e.get('dispatch') if isinstance(e.get('dispatch'), dict) else {}
        if e.get('kind') in ('agent.stop', 'agent.end') and d.get('id') in ids and isinstance(e.get('actual'), dict):
            a = e['actual']
            if isinstance(a.get('calls'), int):
                calls = (calls or 0) + a['calls']
            if isinstance(a.get('maxContext'), int):
                ctx = a['maxContext'] if ctx is None else max(ctx, a['maxContext'])
    return calls, ctx


def observed_class(rows, feats):
    for c in CLASSES:
        r = rows.get(c)
        if r and all(bound(r, col) is None or feats.get(k) is None or feats[k] <= bound(r, col) for k, col in SIZE):
            return c
    return 'hard'


SIZE = (('files', 'max_files'), ('crates', 'max_crates'), ('diffLines', 'max_diff_lines'),
        ('outOfClaim', 'max_out_of_claim'))


def features(log, rid, sid, sha, repo, kdir):
    events = read_events(log)
    st = steps(events, rid).get((rid, sid))
    if st is None or not st['tries']:
        return []
    tr = st['tries'][-1]
    base = tr.get('base')
    feats = {'id': sid, 'try': tr['try'], 'sha': sha, 'base': base, 'files': None, 'crates': None,
             'diffLines': None, 'outOfClaim': None, 'source': 'none'}
    numstat = git(repo, 'diff', '--numstat', f'{base}..{sha}') if base and sha else None
    if numstat is not None and numstat:
        paths, total = [], 0
        for l in numstat.split('\n'):
            a, d, p = l.split('\t', 2)
            paths.append(p)
            total += (int(a) if a.isdigit() else 0) + (int(d) if d.isdigit() else 0)
        globs, scope = claims_of(st, events)
        feats.update({'files': len(paths), 'diffLines': total, 'crates': crates(repo, sha, paths), 'source': 'vcs',
                      'outOfClaim': None if globs is None else sum(1 for p in paths if not any(fnmatch.fnmatch(p, g) for g in globs)),
                      'claimFrom': scope})
    feats['calls'], feats['maxContext'] = usage_of(events, sid, tr['ts'])
    out = []
    rows = class_rows(kdir)
    cls = st.get('class')
    # without a branch of its own the step's base..sha also holds whatever else landed on the tree meanwhile:
    # recorded as a range, never judged against the class
    feats['range'] = not st.get('branch')
    if cls is None:
        feats['check'] = 'no class'
    elif feats['source'] == 'none':
        feats['check'] = 'no diff'
    elif feats['range']:
        feats['check'] = 'range'
    else:
        row = rows.get(cls)
        over = {k: feats[k] for k, col in SIZE if feats.get(k) is not None and bound(row, col) is not None and feats[k] > bound(row, col)}
        feats['check'] = 'under' if over else 'within'
        if over:
            out.append(('step.misclassified', {'id': sid, 'try': tr['try'], 'direction': 'under', 'declared': cls,
                                               'observed': observed_class(rows, feats), 'over': over,
                                               'classifiedBy': st.get('classifiedBy'), 'planVersion': tr['planVersion']}))
    return [('step.features', feats)] + out


def main(argv):
    if len(argv) >= 4 and argv[0] == 'view':
        return view(argv[1], argv[2], argv[3], argv[4] if argv[3] == 'info' else None,
                    argv[5] if argv[3] == 'info' and len(argv) > 5 else (argv[4] if argv[3] != 'info' and len(argv) > 4 else None))
    if len(argv) == 3 and argv[0] == 'planver':
        print('%s %s' % plan_version(argv[1], argv[2]))
        return 0
    if len(argv) == 7 and argv[0] == 'features':
        for kind, doc in features(*argv[1:]):
            print(kind + '\t' + json.dumps(doc, ensure_ascii=False))
        return 0
    print(__doc__.split('\n\n')[-1], file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
