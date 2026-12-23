"""How long the close of a round has run, for the watchdog."""


def gate_past(plan, events, git):
    """a gate started or ended after this close.plan on a commit past the head it was planned at: the round landed
    another batch (its trigger refused the close), so that close is no longer pending"""
    head = plan.get('head')
    after = events[events.index(plan) + 1:]
    for e in after:
        if e.get('kind') == 'gate.end':
            sha = (e.get('gate') or {}).get('sha') if isinstance(e.get('gate'), dict) else None
        elif e.get('kind') == 'remote.start' and isinstance(e.get('remote'), dict) and e['remote'].get('kind') == 'gate':
            sha = e['remote'].get('sha')
        else:
            continue
        if sha and head and not (sha.startswith(head) or head.startswith(sha)) \
                and git('merge-base', '--is-ancestor', head, sha) is not None:
            return True
    return False


def close_overdue(events, records, rnd, now, limit, git):
    """the round's close has run past ROTATION_CLOSE_LIMIT_SEC since its latest close.plan, and as long again since
    each close.overdue watchdog.sh recorded for it after that plan; None when not (or the limit is 0), and while a
    gate past the planned head followed that plan (gate_past) until the next close.plan"""
    rid = rnd.get('rotationId')
    if limit <= 0 or not rid:
        return None
    rid_of = lambda e, key: (e.get(key) or {}).get('rid') if isinstance(e.get(key), dict) else None  # noqa: E731
    plans = [e for e in events if e.get('kind') == 'close.plan' and (rid_of(e, 'plan') or e.get('rotationId')) == rid]
    if not plans or gate_past(plans[-1], events, git):
        return None
    plan_ts = plans[-1].get('ts') or 0
    reports = [e for e in records if e.get('kind') == 'close.overdue' and rid_of(e, 'close') == rid and (e.get('ts') or 0) >= plan_ts]
    if now - max([plan_ts] + [e.get('ts') or 0 for e in reports]) < limit:
        return None
    results = [e.get('result') for e in events if e.get('kind') == 'close.result' and rid_of(e, 'result') == rid]
    return {'rid': rid, 'planAt': plans[-1].get('at'), 'openSec': now - plan_ts,
            'report': len(reports) + 1, 'result': results[-1] if results else None}
