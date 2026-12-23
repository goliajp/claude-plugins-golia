#!/usr/bin/env python3
"""Whether this round is a measurement round its bound round plan completed: a round that lands no commit can still be
finished work when the plan it was bound to says so. The round counts as complete only when
  - its last rplan.start (in this lane) names the last final acceptance of that round plan,
  - the frozen copy that acceptance names still has the accepted sha256,
  - the round plan was not accepted again after that start,
  - every `## step <id>` section of that frozen copy is a step of this round that is done or dropped, at least one done,
  - every done step's step.done carries an explicit reading or a legacy value with a unit.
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

NUMBER = r'[+-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?'
TOKEN_START = r'(?:^|[\s(;,])'
BARE_END = r'(?=$|[\s,;)]|\.(?:$|[\s,;)]))'
TOKEN_END = rf'(?:{BARE_END}|(?=/))'
UNIT = r'(?:ns|[uµμ]s|ms|s|min|h|[kKMGT]i?B|bytes?|x)'
EXPLICIT_LABEL = r'(?i:reading)\s*[:=]\s*'
EXPLICIT_END = rf'(?:(?:[ \t]*(?:%|{UNIT})|[ \t]+B){TOKEN_END}|{BARE_END})'
# match the full number before checking its boundary so a malformed number cannot be truncated
READING = re.compile(rf'{TOKEN_START}(?:{EXPLICIT_LABEL}|(?i:reading)\s+)'
                     rf'(?=(?P<number>{NUMBER}))(?P=number){EXPLICIT_END}')
LEADING_LABEL = re.compile(rf'^\s*{EXPLICIT_LABEL}')
METRIC_LABEL = r'(?:(?:[A-Za-z][A-Za-z0-9_-]*)?[:=][ \t]*)?'
LEGACY_READING = re.compile(rf'{TOKEN_START}{METRIC_LABEL}{NUMBER}(?:%|[ \t]*{UNIT}|[ \t]+B){TOKEN_END}')


def obj(e, key):
    v = e.get(key)
    return v if isinstance(v, dict) else {}


def has_reading(step):
    evidence = step.get('evidence')
    if not isinstance(evidence, str):
        return False
    if step.get('sha') and not LEADING_LABEL.match(evidence):
        # step.sh resolved the first token as the commit reference
        rest = evidence.split(maxsplit=1)[1:]
        evidence = rest[0] if rest else ''
    return bool(READING.search(evidence) or LEGACY_READING.search(evidence))


def judge(events, rid, lane, root):
    """(facts, None) when the round's bound plan is complete, else (None, why)"""
    starts = [e for e in events if e.get('kind') == 'rplan.start' and e.get('rotationId') == rid
              and (e.get('lane') or 'main') == lane]
    if not starts:
        return None, 'no round plan bound to this round (rplan.start)'
    r = obj(starts[-1], 'rplan')
    b, n, sha = r.get('bundle'), str(r.get('n')), r.get('sha256')
    acc = [obj(e, 'rplan') for e in events if e.get('kind') == 'rplan.accept' and obj(e, 'rplan').get('bundle') == b
           and str(obj(e, 'rplan').get('n')) == n and obj(e, 'rplan').get('stage') == 'final']
    if not acc:
        return None, f'r{n} of {b} has no final acceptance'
    if starts[-1].get('bundleProtocol') == 2:
        sha = acc[-1].get('sha256')  # only a change-plan ruling accepts again after the binding
    if acc[-1].get('sha256') != sha:
        if os.environ.get('ROTATION_PLAN_REVIEW') == 'enforce' and any(
                e.get('kind') == 'rotation.start' and e.get('rotationId') == rid for e in events):
            # rplan start is refused here (plan_review.late_binding), so it is not the way out; the judgement reads the
            # last acceptance, so the bound version has to be accepted again
            return None, (f'r{n} of {b} was accepted again since the start; with ROTATION_PLAN_REVIEW=enforce a round its '
                          f'executor opened keeps the plan version it was bound to: copy r{n}.plan.{sha[:8]}.md back over '
                          f'r{n}.plan.md, run hardev rplan accept {b} {n}, finish this round on version {sha[:8]} and bind '
                          f'the new version to the next round')
        return None, f'r{n} of {b} was accepted again since the start: run rplan start'
    try:
        text = open(os.path.join(root, acc[-1].get('file') or ''), encoding='utf-8').read()
    except OSError:
        return None, f"the frozen copy {acc[-1].get('file')} cannot be read"
    if hashlib.sha256(text.encode('utf-8')).hexdigest() != sha:
        return None, f"the frozen copy {acc[-1].get('file')} no longer has the accepted sha256 {sha[:8]}"
    ids = re.findall(r'^## step (\S+)', text, re.M)
    if starts[-1].get('bundleProtocol') == 2:
        extra = [obj(e, 'step').get('id') for e in events if e.get('kind') == 'step.add'
                 and e.get('rotationId') == rid and (e.get('lane') or 'main') == lane]
        ids = list(dict.fromkeys(ids + [name for name in extra if name]))
    steps = step_lib.steps(events, rid)
    done = []
    for i in ids:
        st = steps.get((rid, i))
        if not st or st['state'] not in ('done', 'dropped'):
            return None, f"step {i} is {st['state'] if st else 'not recorded'} in this round"
        if st['state'] == 'done':
            last = [e for e in events if e.get('kind') == 'step.done' and e.get('rotationId') == rid
                    and str(obj(e, 'step').get('id')) == i][-1]
            if not has_reading(obj(last, 'step')):
                return None, f'step {i} is done with no reading recorded (use reading: <number>)'
            done.append(last.get('id') or '')
    if not ids:
        return None, f'r{n} of {b} has no step section'
    if not done:
        return None, f'every step of r{n} of {b} was dropped: nothing was measured'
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
