#!/usr/bin/env python3
"""The event kinds table (kinds.tsv beside bin/): who writes a kind, whether it counts as the executor's activity,
and which fields it must carry. event.sh checks the fields; recover_lib.py and watchdog.sh split the log by the
activity column. A kind with no row (exact, else the longest `<prefix>.*` row) never counts as activity; event.sh
warns about one, and refuses it in a project that sets ROTATION_EVENT_KINDS without naming it.

usage: kinds_lib.py check <kind> <json object>   exit 0 known · 3 no row (a line on stderr) · 2 a required field missing
       kinds_lib.py records                      the kinds with activity=no, one per line (exact rows only)
"""
if __name__ == '__main__':
    # before the imports and the environment they read
    import sys
    sys.dont_write_bytecode = True
    from cli_help import show_help
    show_help(__doc__)

import json
import os
import sys

TABLE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'kinds.tsv')
_rows = None


def rows():
    global _rows
    if _rows is None:
        _rows = {}
        with open(TABLE, encoding='utf-8') as f:
            lines = [l.rstrip('\n') for l in f if l.strip() and not l.startswith('#')]
        head = lines[0].split('\t')
        for l in lines[1:]:
            r = dict(zip(head, l.split('\t')))
            r['required'] = [] if r.get('required') in (None, '', '-') else r['required'].split()
            _rows[r['kind']] = r
    return _rows


def row(kind):
    """the row of a kind: its own, else the longest `<prefix>.*` row covering it, else None"""
    t = rows()
    if kind in t:
        return t[kind]
    parts = (kind or '').split('.')
    for n in range(len(parts) - 1, 0, -1):
        r = t.get('.'.join(parts[:n]) + '.*')
        if r:
            return r
    return None


def project_kind(kind):
    """whether ROTATION_EVENT_KINDS (rotation.conf, blank-separated) names the kind, exactly or by `<prefix>.*`"""
    return any(kind == k or k.endswith('.*') and kind.startswith(k[:-1]) for k in (os.environ.get('ROTATION_EVENT_KINDS') or '').split())


def is_activity(kind):
    r = row(kind)
    return bool(r) and r['activity'] == 'yes'


def missing(kind, doc):
    """the required dotted keys of the kind's row that the event lacks or leaves empty"""
    r = row(kind)
    out = []
    for key in (r['required'] if r else []):
        node = doc
        for p in key.split('.'):
            node = node.get(p) if isinstance(node, dict) else None
        if node is None or node == '' or node == []:
            out.append(key)
    return out


def main(argv):
    if argv[:1] == ['check'] and len(argv) == 3:
        kind, doc = argv[1], json.loads(argv[2])
        if row(kind) is None:
            print(f"event.sh: kind '{kind}' has no row in kinds.tsv: recorded, never counted as the executor's activity",
                  file=sys.stderr)
            return 3
        gone = missing(kind, doc)
        if gone:
            print(f"event.sh: {kind} needs " + ' '.join(f'{k}=' for k in gone), file=sys.stderr)
            return 2
        return 0
    if argv == ['records']:
        print('\n'.join(k for k, r in rows().items() if r['activity'] == 'no' and not k.endswith('.*')))
        return 0
    print(__doc__.split('\n\n')[1], file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
