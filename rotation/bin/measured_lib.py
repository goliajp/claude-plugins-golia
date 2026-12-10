#!/usr/bin/env python3
"""Whether this round is a measurement round its bound round plan completed: a round that lands no commit can still be
finished work when the plan it was bound to says so. The round counts as complete only when
  - its last rplan.start (in this lane) names the last final acceptance of that round plan,
  - the frozen copy that acceptance names still has the accepted sha256,
  - every `## step <id>` section of that frozen copy is a step of this round that is done or dropped, and
  - every done step's step.done carries a reading (evidence that is not only a commit sha).
usage: measured_lib.py <rotation id> <lane label>   (ROTATION_CLAUDE_DIR, ROTATION_WINDOW_LOGS as bundle.sh sets them)
prints `COMPLETE <bundle> <n> <version> <steps> <step.done event id>,…` or `NO <why>`; exit 0 either way
"""
import hashlib
import os
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import step_lib  # noqa: E402
from bundle_lib import all_events  # noqa: E402

SHA_ONLY = re.compile(r'[0-9a-f]{7,40}')


def obj(e, key):
    v = e.get(key)
    return v if isinstance(v, dict) else {}


def judge(events, rid, lane, root):
    """(facts, None) when the round's bound plan is complete, else (None, why)"""
    starts = [e for e in events if e.get('kind') == 'rplan.start' and e.get('rotationId') == rid
              and (e.get('lane') or 'main') == lane]
    if not starts:
        return None, 'no round plan bound to this round (rplan.start)'
    r = obj(starts[-1], 'rplan')
    b, n, sha = r.get('bundle'), str(r.get('n')), r.get('sha256')
    acc = [obj(e, 'rplan') for e in events if e.get('kind') == 'rplan.accept' and obj(e, 'rplan').get('bundle') == b
           and str(obj(e, 'rplan').get('n')) == n and obj(e, 'rplan').get('stage') == 'final'
           and (e.get('ts') or 0) <= (starts[-1].get('ts') or 0)]
    if not acc or acc[-1].get('sha256') != sha:
        return None, f'r{n} of {b} bound at a version that is not its last final acceptance'
    try:
        text = open(os.path.join(root, acc[-1].get('file') or ''), encoding='utf-8').read()
    except OSError:
        return None, f"the frozen copy {acc[-1].get('file')} cannot be read"
    if hashlib.sha256(text.encode('utf-8')).hexdigest() != sha:
        return None, f"the frozen copy {acc[-1].get('file')} no longer has the accepted sha256 {sha[:8]}"
    ids = re.findall(r'^## step (\S+)', text, re.M)
    steps = step_lib.steps(events, rid)
    done = []
    for i in ids:
        st = steps.get((rid, i))
        if not st or st['state'] not in ('done', 'dropped'):
            return None, f"step {i} is {st['state'] if st else 'not recorded'} in this round"
        if st['state'] == 'done':
            last = [e for e in events if e.get('kind') == 'step.done' and e.get('rotationId') == rid
                    and str(obj(e, 'step').get('id')) == i][-1]
            ev = (obj(last, 'step').get('evidence') or '').strip()
            if not ev or SHA_ONLY.fullmatch(ev):
                return None, f'step {i} is done with no reading recorded (step.done evidence)'
            done.append(last.get('id') or '')
    if not ids:
        return None, f'r{n} of {b} has no step section'
    return {'bundle': b, 'n': n, 'version': sha[:8], 'steps': len(ids), 'done': done}, None


def main(argv):
    if len(argv) != 2:
        print(__doc__.split('\n')[-3], file=sys.stderr)
        return 2
    root = os.path.dirname(os.path.abspath(os.environ.get('ROTATION_CLAUDE_DIR') or '.claude'))
    facts, why = judge(all_events(), argv[0], argv[1], root)
    print(f"COMPLETE {facts['bundle']} {facts['n']} {facts['version']} {facts['steps']} {','.join(facts['done']) or '-'}"
          if facts else f'NO {why}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
