"""Render a rotation, bundle or project plan state as Markdown."""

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
