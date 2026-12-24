"""What the arbiter knows of a step's try: the check on its commit, its review and debug results, what is missing."""
from evidence_lib import check_of, covers, for_step, launch_of, window
from review_wording import wording_only

ENV_RC = (64, 75, 124, 255)


def signals(events, st, tr, ctx):
    """the try's facts: hard (reasons), env (reason, what), review, debug, launch, pending (what is missing)"""
    repo = ctx['repo']
    chk = check_of(events, tr, repo)
    if ctx.get('rc') in ENV_RC and covers(repo, (tr.get('done') or {}).get('sha'), ctx.get('sha')):
        chk = {'state': 'env', 'reason': f"{ctx['after']}:rc({ctx['rc']})", 'evidence': {'rc': ctx['rc']}, 'ts': 1 << 62}
    rv = for_step(ctx['review_events'], 'review.result', 'review', st['id'], tr)
    dbg = for_step(events, 'debug.result', 'debug', st['id'], tr)
    hard, env = [], None
    if chk and chk['state'] == 'fail':
        hard.append(chk['reason'])
    wording = bool(rv) and wording_only(rv)
    failed = ctx['code_fail'](rv.get('sha')) if wording else rv if rv and rv.get('verdict') == 'fail' else None
    if failed:
        hard.append(f"review:fail({failed.get('points')})")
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
    reworded = bool(ctx.get('reworded')) and (tr.get('done') or {}).get('sha') == ctx['reworded']
    pending = []
    if not hard and not env:
        if not tr.get('done'):
            pending.append('step not done')
        elif wording and not reworded:
            pending.append('wording changes not recorded')
        elif tr['done'].get('sha'):
            if not chk:
                pending.append('no check on its commit')
            row = ctx['classes'].get(st.get('class') or '')
            if row and row.get('review') == 'commit' and not (reworded or rv and rv.get('verdict') == 'pass'):
                pending.append('review pending')
    return {'check': chk, 'hard': hard, 'env': env, 'review': rv, 'debug': dbg, 'pending': pending,
            'launch': launch_of(events, st, tr)}
