#!/usr/bin/env python3
"""The mechanical check of a round plan (rplan) file: no model, every finding a line. See docs/bundles.md for the
format. A plan passes when nothing is printed.

usage: plan_check.py <plan file> [--base <sha>] [--repo <dir>]
  --base   the sha the references are resolved at (default: the plan's own `base:` line)
exit: 0 pass · 1 findings (one `FAIL <step|plan> <what>` line each) · 2 usage
"""
if __name__ == '__main__':
    # before the imports and the environment they read
    import sys
    sys.dont_write_bytecode = True
    from cli_help import show_help
    show_help(__doc__)

import fnmatch
import os
import re
import subprocess
import sys

VCS_BIN = os.environ.get('ROTATION_VCS_BIN') or 'git'
FIELDS = ('class', 'intent', 'change', 'affected', 'claim', 'how', 'accept', 'expect', 'baseline', 'deps', 'return')
# return is optional; a mech step's change may list files only and its how may be one list or command
REQUIRED = ('class', 'intent', 'change', 'how', 'accept', 'expect', 'baseline', 'deps')
OUTSIDE = re.compile(r'见\s*bundle|同上|同步骤|见步骤|see the bundle|same as above|as in step|see step', re.I)
VAGUE = re.compile(r'视情况|必要时|适当|待定|as needed|if necessary|where appropriate|\bTBD\b', re.I)
FILE_LINE = re.compile(r'`?([A-Za-z0-9_./-]+\.[A-Za-z0-9]+):(\d+)')
KERNEL = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def parse(text):
    """(header fields, [(step id, {field: text})]) — a step is a `## step <id>` section, a field a `- name: value`
    line with the lines indented under it"""
    head, steps, cur, field = {}, [], None, None
    for line in text.split('\n'):
        m = re.match(r'^##\s+step\s+(\S+)\s*$', line)
        if m:
            cur, field = {}, None
            steps.append((m.group(1), cur))
            continue
        if line.startswith('#'):
            field = None
            continue
        m = re.match(r'^-\s+([a-z]+):\s*(.*)$', line)
        target = cur if cur is not None else head
        if m:
            field = m.group(1)
            target[field] = m.group(2).strip()
        elif field and line.startswith((' ', '\t')) and line.strip():
            target[field] = (target[field] + '\n' + line.strip()).strip()
        elif not line.strip():
            field = None
    return head, steps


def bounds(cls):
    """(max files, max crates) of the class's row in force in classes.tsv, None for no bound or no table"""
    path = os.path.join(KERNEL, 'classes.tsv')
    if not os.path.isfile(path):
        return None, None
    rows = [l.rstrip('\n').split('\t') for l in open(path, encoding='utf-8') if l.strip() and not l.startswith('#')]
    head, found = rows[0], None
    for r in rows[1:]:
        d = dict(zip(head, r))
        if d.get('class') == cls and d.get('status') in ('active', 'canary'):
            found = d
    if not found:
        return None, None
    num = lambda v: None if v in (None, '', '-') else int(v)  # noqa: E731
    return num(found.get('max_files')), num(found.get('max_crates'))


def at_base(repo, base, path):
    """the file's text at the base sha, else None"""
    r = subprocess.run([VCS_BIN, '-C', repo, 'show', f'{base}:{path}'], capture_output=True)
    return r.stdout.decode('utf-8', 'replace') if r.returncode == 0 else None


def crate_of(repo, base, path):
    d = os.path.dirname(path)
    while True:
        for marker in ('Cargo.toml', 'package.json'):
            if at_base(repo, base, os.path.join(d, marker) if d else marker) is not None:
                return d or '.'
        parent = os.path.dirname(d)
        if not d or parent == d:
            return '.'
        d = parent


def change_files(change):
    """the paths the change field names: backquoted, or the first word of each list item; `(new)` after a path marks
    a file the step creates"""
    out = []
    for item in re.split(r'\n|;', change):
        for m in re.finditer(r'`([^`\s]+)`(\s*\(new\))?', item):
            if '/' in m.group(1) or '.' in m.group(1):
                out.append((m.group(1), bool(m.group(2))))
    return out


def affected_problems(sid, affected, cls):
    if not affected:
        return [f'FAIL {sid} field affected is empty or missing'] if cls in ('general', 'hard') else []
    header, *rows = affected.splitlines()
    match = re.fullmatch(r'`[^`]+`\s+hits=(\d+)(?:\s+(?:—|--)\s+(\S.*))?', header)
    if not match:
        return [f'FAIL {sid} affected needs a command in backquotes followed by hits=<number>']
    hits, reason = int(match.group(1)), match.group(2)
    if hits == 0:
        if (reason and not rows) or (not reason and len(rows) == 1
                                    and re.fullmatch(r'-\s+none\s+(?:—|--)\s+\S.*', rows[0])):
            return []
        return [f'FAIL {sid} affected hits=0 needs a reason on the header or a single none entry']
    if reason:
        return [f'FAIL {sid} affected header reason is only for hits=0']
    count = 0
    for row in rows:
        item = re.fullmatch(r'-\s+\S+(?:\s+x([1-9]\d*))?\s+(?:—|--)\s+(?:change|keep):\s+\S.*', row)
        if not item:
            return [f'FAIL {sid} affected entry needs a path and a change or keep decision with a reason']
        count += int(item.group(1) or 1)
    if count != hits:
        return [f'FAIL {sid} affected lists {count} matches, expected hits={match.group(1)}']
    return []


def check_step(sid, f, repo, base, bundle_v2=False):
    out = []
    cls = f.get('class', '').split()[0] if f.get('class') else ''
    required = ('intent', 'claim', 'accept', 'expect', 'baseline') if bundle_v2 else REQUIRED
    for k in required:
        if not f.get(k):
            out.append(f'FAIL {sid} field {k} is empty or missing')
    if cls and cls not in ('mech', 'general', 'hard'):
        out.append(f"FAIL {sid} class '{cls}' is not mech | general | hard")
    if bundle_v2 or f.get('affected'):
        out += affected_problems(sid, f.get('affected'), cls)
    files = change_files(f.get('change', ''))
    if f.get('change') and not files:
        out.append(f'FAIL {sid} change names no file (write each path in backquotes)')
    for path, _ in files:
        if path.startswith('/'):
            out.append(f'FAIL {sid} change: {path} is an absolute path; write it relative to the repository root')
    files = [(path, new) for path, new in files if not path.startswith('/')]
    for path, new in files:
        if not new and at_base(repo, base, path) is None:
            out.append(f'FAIL {sid} change: {path} does not exist at {base[:12]} (mark a file the step creates with (new))')
    for m in FILE_LINE.finditer(f.get('how', '')):
        text = at_base(repo, base, m.group(1))
        if text is None or text.count('\n') + 1 < int(m.group(2)):
            out.append(f'FAIL {sid} how: {m.group(1)}:{m.group(2)} does not resolve at {base[:12]}')
    claims = (f.get('claim') or '').replace('`', '').split()
    if claims:
        for path, _ in files:
            if not any(fnmatch.fnmatch(path, g) or path.startswith(g.rstrip('*').rstrip('/') + '/') for g in claims):
                out.append(f'FAIL {sid} claim does not cover {path}')
    elif cls != 'mech' and not bundle_v2:
        out.append(f'FAIL {sid} field claim is empty or missing')
    max_files, max_crates = bounds(cls) if cls else (None, None)
    if max_files is not None and len(files) > max_files:
        out.append(f'FAIL {sid} {len(files)} files over the {cls} bound {max_files}')
    if max_crates is not None and files:
        crates = {crate_of(repo, base, p) for p, _ in files}
        if len(crates) > max_crates:
            out.append(f'FAIL {sid} {len(crates)} crates over the {cls} bound {max_crates}')
    if f.get('expect') and f.get('baseline') and f['expect'].strip().strip('`') == f['baseline'].strip().strip('`'):
        out.append(f'FAIL {sid} baseline reading equals the expected output: the acceptance cannot fail')
    if f.get('accept') and '`' not in f['accept']:
        out.append(f'FAIL {sid} accept has no command (write it in backquotes)')
    whole = '\n'.join(f.get(k, '') for k in FIELDS)
    for rx, what in ((OUTSIDE, 'points outside the step'), (VAGUE, 'leaves a decision to the executor')):
        m = rx.search(whole)
        if m:
            out.append(f"FAIL {sid} text {what}: '{m.group(0)}'")
    return out


def check(text, repo, base=None, bundle_v2=False):
    head, steps = parse(text)
    out = []
    base = base or head.get('base', '').strip('`')
    if not base or base.startswith('-') or subprocess.run([VCS_BIN, '-C', repo, 'cat-file', '-e', f'{base}^{{commit}}'], capture_output=True).returncode:
        return [f"FAIL plan base '{base}' is not a commit"]
    for k in ('goal', 'expect', 'budget'):
        if not head.get(k):
            out.append(f'FAIL plan header {k} is empty or missing')
    if not steps:
        out.append('FAIL plan has no `## step <id>` section')
    seen = set()
    for sid, f in steps:
        if sid in seen:
            out.append(f'FAIL {sid} step id repeated')
        seen.add(sid)
        out += check_step(sid, f, repo, base, bundle_v2=bundle_v2)
    return out


def main(argv):
    if not argv or argv[0].startswith('-'):
        print(__doc__.split('\n\n')[1], file=sys.stderr)
        return 2
    path, base, repo = argv[0], None, os.environ.get('ROTATION_REPO') or '.'
    rest = argv[1:]
    bundle_v2 = False
    while rest:
        if rest[0] == '--bundle-v2':
            bundle_v2, rest = True, rest[1:]
        elif rest[0] == '--base' and len(rest) > 1:
            base, rest = rest[1], rest[2:]
        elif rest[0] == '--repo' and len(rest) > 1:
            repo, rest = rest[1], rest[2:]
        else:
            print(__doc__.split('\n\n')[1], file=sys.stderr)
            return 2
    out = check(open(path, encoding='utf-8').read(), repo, base, bundle_v2=bundle_v2)
    for line in out:
        print(line)
    return 1 if out else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
