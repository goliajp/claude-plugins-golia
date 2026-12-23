#!/usr/bin/env python3
"""rotation kernel — the evidence the arbiter reads for a step's try: the check (gate, pre-flight or remote job) on
its commit or a descendant, the events of the try's window, and how its agents were launched."""
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from step_lib import git  # noqa: E402
from review_accounting import Reviews  # noqa: E402

CHECK_REMOTES = ('gate', 'preflight', 'close-segment')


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
            elif st in ('timeout', 'abandoned', 'no-result'):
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


def review_events_for_arbiter(events, rid):
    effective = Reviews(events, rid).effective
    expected = os.environ.get("ROTATION_ARBITER_EXPECTED_RESULT")
    if expected and (not any(e.get("id") == expected for e in effective)
                     or any(e.get("kind") == "rotation.end" and e.get("rotationId") == rid for e in events)):
        return None
    return effective


def review_try_matches(tr):
    expected = os.environ.get("ROTATION_ARBITER_EXPECTED_TRY")
    return not expected or expected == str(tr["try"])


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
