#!/usr/bin/env python3
"""`hardev state rotation|bundle|plan`: the one control page of a layer, computed when it is read from the frozen
plan files and the events, nothing written by hand. Sections: design and acceptance (the accepted plan file
verbatim, its version on top), status (events and branches), issues, rulings and revisions (event texts in time
order, each with its event id).

usage: state_lib.py rotation [--bundle B --n N] | bundle [B] | plan   [--json | --md] [--write]
  default target: the rplan the lane's last rplan.start bound, and its bundle
  --write  also write the page to the bundle directory (r<n>.state.md, bundle.state.md, plan.state.md) with a
           header naming the last event it was computed to; doctor.sh recomputes it and reports a stale file
exit: 0 · 1 nothing to show (no such rplan / bundle) · 2 usage
Environment: as bundle_lib.py, plus ROTATION_EVENTS_LOG (this lane's log).
"""
import hashlib
import json
import os
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bundle_lib import LANE, ROOT, all_events  # noqa: E402
from round_state import RoundState  # noqa: E402

ISSUE_KINDS = ('step.fail', 'step.drop')


def obj(e, key):
    v = e.get(key)
    return v if isinstance(v, dict) else {}


def read(path):
    try:
        return open(path, encoding='utf-8').read()
    except OSError:
        return None


def entry(e, text, basis=None):
    return {'id': e.get('id'), 'at': e.get('at'), 'kind': e.get('kind'), 'text': text, 'basis': basis}


def branch_head(branch):
    if not branch:
        return None
    r = subprocess.run(['git', '-C', os.environ.get('ROTATION_REPO') or '.', 'rev-parse', '--short', branch],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def steps_of(events, rids):
    """the steps recorded in the rounds the rplan was bound to, in order, with the state step.sh shows for them
    (step_lib.steps); a step whose last try failed and is not final says so in `lastTry`"""
    import step_lib
    out = []
    for (rid, i), st in step_lib.steps(events).items():
        if rid not in rids:
            continue
        last = st['tries'][-1] if st['tries'] else {}
        out.append({'id': i, 'state': st['state'], 'class': st['class'], 'text': st['text'], 'branch': st['branch'],
                    'evidence': st['evidence'], 'note': st['note'], 'rotationId': rid, 'tries': len(st['tries']),
                    'lastTry': 'failed' if st['state'] == 'started' and (last.get('fail') or {}) else None,
                    'head': branch_head(st['branch'])})
    return out


def lane_of(events, b):
    """the lane whose log holds the bundle's events (all_events' `_lane`): its bundle.open's, else its first bundle.*
    event's, whichever lane asks. not the asking lane's: a bundle accepted before accept needed a bundle.open has
    none, and was shown in the lane of whoever ran the page"""
    mine = [e for e in events if (e.get('kind') or '').startswith('bundle.') and obj(e, 'bundle').get('id') == b]
    opens = [e for e in mine if e['kind'] == 'bundle.open']
    return (opens or mine)[0]['_lane'] if mine else LANE


def frozen_text(frozen, sha):
    """the frozen file's text when its sha256 is the one accepted; (None, why) when it is missing or changed since"""
    path = os.path.join(os.path.dirname(ROOT), '..', frozen)
    text = read(path)
    if text is None:
        return None, 'unreadable'
    if sha and hashlib.sha256(text.encode('utf-8')).hexdigest() != sha:
        return None, f'changed since it was accepted: its sha256 is not {sha[:8]}'
    return text, None


def workers_of(events, rids):
    out = {}
    for e in events:
        if e.get('rotationId') not in rids:
            continue
        if e.get('kind') == 'agent.dispatch':
            d = obj(e, 'dispatch')
            if d.get('step'):
                out.setdefault(str(d['step']), []).append(f"{d.get('subagentType') or '?'}#{d.get('attempt') or '-'}")
    return out


def remotes_of(events, rids):
    jobs = {}
    for e in events:
        if e.get('rotationId') not in rids or e.get('kind') not in ('remote.start', 'remote.end', 'remote.lost', 'remote.abandon'):
            continue
        r = obj(e, 'remote')
        key = r.get('log') or f"{r.get('kind')}@{r.get('sha')}"
        j = jobs.setdefault(key, {'kind': r.get('kind'), 'log': r.get('log'), 'host': r.get('host'), 'status': 'running'})
        if e['kind'] == 'remote.end':
            j['status'] = r.get('status') or 'ended'
        elif e['kind'] == 'remote.lost' and j['status'] == 'running':
            j['status'] = 'lost'
        elif e['kind'] == 'remote.abandon' and j['status'] == 'lost':
            j['status'] = 'abandoned'
    return list(jobs.values())


def rplan_view(events, b, n):
    acc = [e for e in events if e.get('kind') == 'rplan.accept' and obj(e, 'rplan').get('bundle') == b
           and str(obj(e, 'rplan').get('n')) == str(n)]
    starts = [e for e in events if e.get('kind') == 'rplan.start' and obj(e, 'rplan').get('bundle') == b
              and str(obj(e, 'rplan').get('n')) == str(n)]
    if not acc and not starts:
        return None
    last = obj(acc[-1], 'rplan') if acc else {}
    rids = {e.get('rotationId') for e in starts if e.get('rotationId')}
    revs = [e for e in events if e.get('kind') == 'rplan.revise' and obj(e, 'rplan').get('bundle') == b
            and str(obj(e, 'rplan').get('n')) == str(n)]
    steps = steps_of(events, rids)
    ids = {s['id'] for s in steps}
    workers = workers_of(events, rids)
    for s in steps:
        s['workers'] = workers.get(s['id'], [])
    issues = [entry(e, obj(e, 'step').get('evidence') or obj(e, 'step').get('reason'), obj(e, 'step').get('id'))
              for e in events if e.get('kind') in ISSUE_KINDS and e.get('rotationId') in rids]
    rulings = [entry(e, f"{obj(e, 'step').get('id')}: {obj(e, 'step').get('from')} → {obj(e, 'step').get('to')}"
                     + (f" — {obj(e, 'step').get('text')}" if obj(e, 'step').get('text') else ''))
               for e in events if e.get('kind') == 'step.replan' and str(obj(e, 'step').get('id')) in ids
               and e.get('rotationId') in rids]
    rulings += [entry(e, obj(e, 'rplan').get('text'), obj(e, 'rplan').get('basis')) for e in revs]
    rulings += [entry(e, f"accepted ({obj(e, 'rplan').get('stage')}) {str(obj(e, 'rplan').get('sha256'))[:8]}") for e in acc]
    rulings.sort(key=lambda x: x['at'] or '')
    frozen = last.get('file')
    text, why = frozen_text(frozen, last.get('sha256')) if frozen else (None, None)
    return {'layer': 'rotation', 'bundle': b, 'n': int(n), 'lane': lane_of(events, b),
            'version': (last.get('sha256') or '')[:8] or None, 'stage': last.get('stage'), 'revisions': len(revs),
            'rounds': [{'rotationId': e.get('rotationId'), 'at': e.get('at'), 'version': obj(e, 'rplan').get('version')} for e in starts],
            'plan': text, 'planFile': frozen, 'planProblem': why,
            'steps': steps, 'remotes': remotes_of(events, rids), 'issues': issues, 'rulings': rulings}


def bundle_view(events, b):
    evs = [e for e in events if (e.get('kind') or '').startswith('bundle.') and obj(e, 'bundle').get('id') == b]
    if not evs:
        return None
    lane = lane_of(events, b)
    mine = [e for e in events if e.get("_lane") == lane]
    evs = [e for e in evs if e.get("_lane") == lane]
    derived = RoundState(mine)
    derived.apply_returns(events, lane)
    bundle = derived.bundles.get(b)
    v2 = bundle is not None and bundle.protocol == 2
    acc = [e for e in evs if e["kind"] == "bundle.accept" or
           (v2 and e["kind"] == "bundle.revise" and obj(e, "bundle").get("sha256"))]
    close = [e for e in evs if e["kind"] == "bundle.close"]
    opened = [e for e in evs if e["kind"] == "bundle.open"]
    ns = sorted({int(obj(e, 'rplan').get('n')) for e in events if (e.get('kind') or '').startswith('rplan.')
                 and obj(e, 'rplan').get('bundle') == b and str(obj(e, 'rplan').get('n')).isdigit()})
    rplans = [rplan_view(events, b, n) for n in ns]
    rplans = [r for r in rplans if r]
    revs = [e for e in evs if e['kind'] == 'bundle.revise']
    rulings = [entry(e, obj(e, 'bundle').get('text'), obj(e, 'bundle').get('basis')) for e in revs]
    rulings += [dict(x, text=f"r{r['n']}: {x['text']}") for r in rplans for x in r['rulings'] if x['kind'] == 'rplan.revise']
    rulings.sort(key=lambda x: x['at'] or '')
    frozen = obj(acc[-1], 'bundle').get('file') if acc else None
    text, why = frozen_text(frozen, obj(acc[-1], 'bundle').get('sha256')) if frozen else (None, None)
    state = ('closed:' + obj(close[-1], 'bundle').get('result')) if close else 'accepted' if acc else 'open'
    starts = [e for e in events if e.get('kind') == 'rplan.start' and obj(e, 'rplan').get('bundle') == b]
    run = []
    for e in starts:
        if e.get('rotationId') and e['rotationId'] not in run:
            run.append(e['rotationId'])
    # stalled: the round the last rplan.start bound has ended, and neither a close nor a new round plan followed it
    if not close and starts:
        ended = [e.get('ts') or 0 for e in events if e.get('kind') == 'rotation.end'
                 and e.get('rotationId') == starts[-1].get('rotationId')]
        if ended and not any(e.get('kind') == 'rplan.accept' and obj(e, 'rplan').get('bundle') == b
                             and (e.get('ts') or 0) > max(ended) for e in events):
            state = 'stalled'
    planned = obj(acc[-1], 'bundle').get('rounds') if acc else None
    if v2:
        planned = bundle.rounds
        state = "returned" if bundle.returned else f"closed:{bundle.status}" if bundle.status in ("met", "unmet") else bundle.status
    readings = [dict(id=e.get("id"), head=e.get("head"), rotationId=e.get("rotationId"), **e["bundle"])
                for e in evs if e["kind"] == "bundle.reading"]
    attribution = [e["round"] for e in mine if e["kind"] == "round.attributed" and
                   (e.get("round") or {}).get("bundle") == b]
    return {'layer': 'bundle', 'bundle': b, 'lane': lane, 'state': state,
            'roundsPlanned': planned if isinstance(planned, int) else None, 'roundsRun': len(run),
            'goal': obj(opened[0], 'bundle').get('text') if opened else None,
            'version': (obj(acc[-1], 'bundle').get('sha256') or '')[:8] if acc else None, 'revisions': len(revs),
            'plan': text, 'planFile': frozen, 'planProblem': why,
            'reading': readings[-1]["reading"] if readings else obj(close[-1], 'bundle').get('reading') if close else None,
            'readings': readings, 'attributedRounds': attribution, 'returnedTag': bundle.returned if v2 else None,
            'rplans': [{'n': r['n'], 'version': r['version'], 'stage': r['stage'], 'revisions': r['revisions'],
                        'rounds': [x['rotationId'] for x in r['rounds']],
                        'steps': {s: sum(1 for x in r['steps'] if x['state'] == s) for s in ('done', 'started', 'planned', 'failed', 'dropped')}}
                       for r in rplans],
            'issues': sorted([dict(x, text=f"r{r['n']}: {x['text']}") for r in rplans for x in r['issues']], key=lambda x: x['at'] or ''),
            'rulings': rulings}


def plan_view(events):
    revs = [e for e in events if e.get('kind') == 'plan.revise']
    frozen = next((obj(e, 'plan').get('file') for e in reversed(revs) if obj(e, 'plan').get('file')), None)
    fr = next((obj(e, 'plan') for e in reversed(revs) if obj(e, 'plan').get('file')), {})
    text, why = frozen_text(frozen, fr.get('sha256')) if frozen else (None, None)
    ids = []
    for e in events:
        i = obj(e, 'bundle').get('id') if (e.get('kind') or '').startswith('bundle.') else None
        if i and i not in ids:
            ids.append(i)
    return {'layer': 'plan', 'version': (next((obj(e, 'plan').get('sha256') for e in reversed(revs) if obj(e, 'plan').get('sha256')), '') or '')[:8] or None,
            'revisions': len(revs), 'plan': text, 'planFile': frozen, 'planProblem': why,
            'bundles': [{k: v[k] for k in ('bundle', 'lane', 'state', 'goal', 'version', 'revisions', 'roundsPlanned',
                                           'roundsRun', 'reading')}
                        for v in (bundle_view(events, i) for i in ids)],
            'issues': [], 'rulings': [entry(e, obj(e, 'plan').get('text'), obj(e, 'plan').get('basis')) for e in revs]}


def log_lines(title, items):
    out = [f'## {title}', '']
    for x in items:
        out.append(f"- {x['at']} `{x['id'] or '-'}` {x['kind']}: {x['text'] or ''}" + (f" (basis: {x['basis']})" if x.get('basis') else ''))
    return out + (['- none'] if not items else []) + ['']


def plan_section(v):
    out = ['## Design and acceptance', '']
    if v.get('plan') is None:
        return out + [f"- no accepted plan file{' (' + v['planFile'] + ' ' + (v.get('planProblem') or 'unreadable') + ': its text is not shown)' if v.get('planFile') else ''}", '']
    return out + [f"version {v['version']} · {v['planFile']}", '', '````markdown', v['plan'].rstrip('\n'), '````', '']


def render(v):
    if v['layer'] == 'rotation':
        out = [f"# rotation {v['bundle']} r{v['n']} · lane {v['lane']} · version {v['version'] or '-'} ({v['stage'] or 'not accepted'}) · revisions {v['revisions']}", '']
        out += plan_section(v) + ['## Status', '']
        out += [f"- round {r['rotationId']} bound at {r['at']} (version {r['version']})" for r in v['rounds']] or ['- not started']
        out += ['', '| step | class | state | branch | head | workers | evidence / last note |', '|---|---|---|---|---|---|---|']
        out += [f"| {s['id']} | {s['class'] or '-'} | {s['state'] + (' (last try failed)' if s.get('lastTry') else '')} | {s['branch'] or '-'} | {s['head'] or '-'} | "
                f"{','.join(s['workers']) or '-'} | {(s['evidence'] or s['note'] or '-').replace('|', '/')} |" for s in v['steps']]
        out += [''] + ([f"- remote {j['kind']} {j['host'] or ''}:{j['log']} {j['status']}" for j in v['remotes']] or ['- no remote job']) + ['']
    elif v['layer'] == 'bundle':
        out = [f"# bundle {v['bundle']} · lane {v['lane']} · {v['state']} · version {v['version'] or '-'} · revisions {v['revisions']}"
               f" · rounds {v['roundsRun']}/{v['roundsPlanned'] if v['roundsPlanned'] is not None else '-'}", '',
               f"goal: {v['goal'] or '-'}" + (f" · reading at close: {v['reading']}" if v.get('reading') else ''), '']
        out += plan_section(v) + ['## Status', '', '| rplan | version | stage | revisions | rounds | steps |', '|---|---|---|---|---|---|']
        out += [f"| r{r['n']} | {r['version'] or '-'} | {r['stage'] or '-'} | {r['revisions']} | {','.join(str(x) for x in r['rounds']) or '-'} | "
                + ' '.join(f'{k}={c}' for k, c in r['steps'].items() if c) + ' |' for r in v['rplans']]
        out += ['']
    else:
        out = [f"# plan · version {v['version'] or '-'} · revisions {v['revisions']}", '']
        out += plan_section(v) + ['## Status', '', '| bundle | lane | state | version | revisions | rounds run / planned |',
                                  '|---|---|---|---|---|---|']
        out += [f"| {b['bundle']} | {b['lane']} | {b['state']} | {b['version'] or '-'} | {b['revisions']} | "
                f"{b['roundsRun']} / {b['roundsPlanned'] if b['roundsPlanned'] is not None else '-'} |" for b in v['bundles']] + ['']
    return '\n'.join(out + log_lines('Issues', v['issues']) + log_lines('Rulings and revisions', v['rulings'])).rstrip('\n') + '\n'


def target(argv, events):
    layer, opts = argv[0], argv[1:]
    get = lambda o: opts[opts.index(o) + 1] if o in opts and opts.index(o) + 1 < len(opts) else None  # noqa: E731
    starts = [e for e in events if e.get('kind') == 'rplan.start' and (e.get('lane') or 'main') == LANE]
    if layer == 'rotation':
        b, n = get('--bundle'), get('--n')
        if not b and starts:
            b, n = obj(starts[-1], 'rplan').get('bundle'), obj(starts[-1], 'rplan').get('n')
        return (rplan_view(events, b, n), os.path.join(ROOT, lane_of(events, b), b or '-', f'r{n}.state.md')) if b and n is not None else (None, None)
    if layer == 'bundle':
        b = next((o for o in opts if not o.startswith('--')), None) or (obj(starts[-1], 'rplan').get('bundle') if starts else None)
        return (bundle_view(events, b), os.path.join(ROOT, lane_of(events, b), b, 'bundle.state.md')) if b else (None, None)
    return plan_view(events), os.path.join(ROOT, 'plan.state.md')


def header(events):
    last = events[-1] if events else {}
    return f"<!-- generated by hardev state; computed to event {last.get('id') or '-'} ({last.get('at') or '-'}); do not edit: rerun the command -->\n"


def main(argv):
    if not argv or argv[0] not in ('rotation', 'bundle', 'plan'):
        print(__doc__.split('\n\n')[1], file=sys.stderr)
        return 2
    events = all_events()
    view, path = target(argv, events)
    if view is None:
        print(f'state: no {argv[0]} to show (no rplan.start in lane {LANE}, or no such bundle / rplan)', file=sys.stderr)
        return 1
    text = json.dumps(view, ensure_ascii=False, indent=1) + '\n' if '--json' in argv else render(view)
    sys.stdout.write(text)
    if '--write' in argv:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w', encoding='utf-8') as f:
            f.write(header(events) + render(view))
    return 0


def stale_pages():
    """the written pages under bundles/ whose body differs from a recomputation: [(path, why)]"""
    events = all_events()
    out = []
    for dirpath, _, names in os.walk(ROOT):
        for name in sorted(names):
            if not name.endswith('.state.md'):
                continue
            path = os.path.join(dirpath, name)
            relp = os.path.relpath(path, ROOT).split(os.sep)
            if name == 'plan.state.md' and len(relp) == 1:
                view = plan_view(events)
            elif name == 'bundle.state.md' and len(relp) == 3:
                view = bundle_view(events, relp[1])
            elif len(relp) == 3 and name[1:-len('.state.md')].isdigit():
                view = rplan_view(events, relp[1], name[1:-len('.state.md')])
            else:
                continue
            body = (read(path) or '').split('\n', 1)[-1]
            if view is None or render(view) != body:
                out.append((path, 'differs from the events' if view else 'no such layer in the events'))
    return out



def drift():
    """the round plan this lane is bound to (its last rplan.start) whose working file no longer has the sha256 it was
    started at, with no acceptance since: '<file> …' lines"""
    events = all_events()
    starts = [e for e in events if e.get('kind') == 'rplan.start' and (e.get('lane') or 'main') == LANE]
    if not starts:
        return []
    r = obj(starts[-1], 'rplan')
    b, n = r.get('bundle'), r.get('n')
    if any(e.get('kind') == 'rplan.accept' and obj(e, 'rplan').get('bundle') == b and str(obj(e, 'rplan').get('n')) == str(n)
           and (e.get('ts') or 0) > (starts[-1].get('ts') or 0) for e in events):
        return []
    path = os.path.join(ROOT, lane_of(events, b), b, f'r{n}.plan.md')
    text = read(path)
    if text is not None and hashlib.sha256(text.encode('utf-8')).hexdigest() == r.get('sha256'):
        return []
    return [f"{path} {'is gone' if text is None else 'changed'} since rplan.start {starts[-1].get('id') or starts[-1].get('at')} "
            f"bound version {str(r.get('sha256'))[:8]}; the round works from {r.get('file') or 'the frozen copy'}"]

if __name__ == '__main__':
    if sys.argv[1:] == ['drift']:
        print('\n'.join(drift()))
        sys.exit(0)
    if sys.argv[1:] == ['stale']:
        for p, why in stale_pages():
            print(f'{p}\t{why}')
        sys.exit(0)
    sys.exit(main(sys.argv[1:]))
