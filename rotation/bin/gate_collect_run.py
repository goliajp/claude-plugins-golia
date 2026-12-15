#!/usr/bin/env python3
"""The run `gate --collect <sha>` reads (gate_collect.sh): the sha the argument names, the most recent run of it on
record, and its jobs; or the reason it cannot be collected.

The argument is resolved against the shas of the gate rows on record and, when the project is a git repository,
against git's commits: a prefix that names more than one sha is refused. The run is the last remote.start of kind
gate of that sha and the gate-<platform> rows recorded after it, nothing earlier. A run is not collected when it is
incomplete or not unambiguous (11): a listed platform has no row, platform rows and no list, a host-less summary row
with no platform row after it while earlier runs of the sha have some, two rows of one platform, a job log an earlier
remote.start already registered (same log and host), or rows whose shas disagree. It is not collected when its result
is on record (12): the gate command's exit recorded for it (gate.exit) is 0, 1 or 2 (it finished, it was not lost),
or a remote.end of a row of the run says anything but ok.

Prints, tab-separated, `run <full sha> <summary log> <summary id> <summary has a remote.end 0|1> <single|multi>`, then
one line per job `job <platform or -> <kind> <log> <marker> <host or -> <remote.start id> <has a remote.end 0|1>`;
or the refusal on stdout with its exit code.

usage: gate_collect_run.py <events.jsonl> <sha> <project dir or ''>
exit: 0 · 2 usage, an ambiguous sha, an internal error · 4 · 5 · 6 · 11 · 12 (gate_collect.sh's codes)
"""
import json
import re
import subprocess
import sys

HEX = re.compile(r'[0-9a-f]{4,64}$')


def same(a, b):
    return bool(a and b) and (a.startswith(b) or b.startswith(a))


def full(s):
    return len(s) >= 40


def rem(e):
    return e.get('remote') if isinstance(e.get('remote'), dict) else {}


def gate_kind(k):
    return k == 'gate' or str(k or '').startswith('gate-')


class Refuse(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


def git_commits(proj, prefix):
    """the commits git knows by this prefix; None when git cannot answer (no repository, no git)"""
    if not proj or len(prefix) < 4:
        return None
    try:
        r = subprocess.run(['git', '-C', proj, 'rev-parse', f'--disambiguate={prefix}'], capture_output=True,
                           text=True, timeout=30)
        if r.returncode != 0:
            return None
        objs = r.stdout.split()
        if not objs:
            return []
        t = subprocess.run(['git', '-C', proj, 'cat-file', '--batch-check=%(objectname) %(objecttype)'],
                           input='\n'.join(objs) + '\n', capture_output=True, text=True, timeout=30)
        return [l.split()[0] for l in t.stdout.splitlines() if l.endswith(' commit')]
    except (OSError, subprocess.TimeoutExpired):
        return None


def resolve(events, want, proj, path):
    """the one sha the argument names, as long as the record or git knows it"""
    shas = {str(rem(e).get('sha')) for e in events if e.get('kind') == 'remote.start'
            and gate_kind(rem(e).get('kind')) and rem(e).get('sha')}
    cands = sorted(s for s in shas if same(s, want))
    if not any(rem(e).get('kind') == 'gate' and same(str(rem(e).get('sha') or ''), want)
               for e in events if e.get('kind') == 'remote.start'):
        raise Refuse(4, f"no remote.start with remote.kind=gate and remote.sha matching {want} in {path}: nothing on record to collect")
    fulls = sorted({c for c in cands if full(c)})
    top = fulls[0] if len(fulls) == 1 else (max(cands, key=len) if not fulls else None)
    if top is None or any(not top.startswith(c) for c in cands):
        raise Refuse(2, f"{want} names more than one sha on record ({', '.join(cands)}): give more of the sha")
    git = git_commits(proj, want)
    if git and len(git) > 1:
        raise Refuse(2, f"{want} names more than one commit in git ({', '.join(git)}): give more of the sha")
    if git:
        if not git[0].startswith(top):
            raise Refuse(2, f"{want} is {git[0]} in git but {top} on record: give the full sha")
        top = git[0]
    return top


def select(events, want, proj, path):
    if not HEX.match(want):
        raise Refuse(2, f"'{want}' is not a sha: 4 to 64 lowercase hex digits")
    sha = resolve(events, want, proj, path)
    idx = [i for i, e in enumerate(events) if e.get('kind') == 'remote.start' and rem(e).get('kind') == 'gate'
           and same(str(rem(e).get('sha') or ''), sha)]
    a = idx[-1]
    anchor = events[a]

    def platform_row(i):
        return (events[i].get('kind') == 'remote.start' and str(rem(events[i]).get('kind') or '').startswith('gate-')
                and same(str(rem(events[i]).get('sha') or ''), sha))

    # a run is its summary row and the platform rows after it; an earlier run's rows are never read as this one's
    rows = [i for i in range(a + 1, len(events)) if platform_row(i)]
    latest = {}
    for i in rows:
        k = rem(events[i])['kind']
        if k in latest:
            raise Refuse(11, f"the most recent run of {sha} has two rows of {k} ({events[latest[k]].get('at')} log "
                             f"{rem(events[latest[k]]).get('log')}, {events[i].get('at')} log {rem(events[i]).get('log')}): "
                             f"one result per platform is all a run can have, and which one counts is not on record")
        latest[k] = i
    jobs = sorted(latest.values()) if latest else [a]

    for e in events:
        g = e.get('gate')
        if e.get('kind') == 'gate.end' and isinstance(g, dict) and same(str(g.get('sha') or ''), sha):
            raise Refuse(6, f"{sha} already has gate.end ({e.get('at')}, {g.get('pass')} pass / {g.get('fail')} fail / {g.get('skip')} skip)")

    # the platforms the summary row expects: each must be in the run; a platform row not listed (a conditional one
    # the project added after the summary) is collected too. platform rows with no list: a platform that never
    # registered would be missing from the total, so nothing is collected
    expected = rem(anchor).get('platforms')  # event.sh writes it as a list
    if expected is not None and not (isinstance(expected, list) and all(isinstance(p, str) for p in expected)):
        raise Refuse(11, f"the summary remote.start of {sha} ({anchor.get('at')}) has remote.platforms={expected!r}, not a list of names")
    there = sorted(k[len('gate-'):] for k in latest)
    if expected:
        missing = [p for p in expected if 'gate-' + p not in latest]
        if missing:
            raise Refuse(11, f"the summary remote.start of {sha} ({anchor.get('at')}) expects platforms {','.join(expected)}; "
                             f"{','.join(missing)} recorded no remote.start in the most recent run (present: {','.join(there) or 'none'}): "
                             f"the job never registered, its result is not on record and the gate is incomplete; run the gate again")
    elif not latest and not rem(anchor).get('host') and any(platform_row(i) for i in range(a)):
        raise Refuse(11, f"the most recent run of {sha} (summary remote.start {anchor.get('at')}) has no gate-<platform> row after its "
                         f"summary row while earlier runs of the sha have some: nothing is registered for this run, and an earlier "
                         f"run's rows are not its result · a multi-platform gate records its summary row first, then its platform rows "
                         f"(docs/configuration.md#the-gate-collect-command); run the gate again")
    elif latest:
        raise Refuse(11, f"the run of {sha} has platform rows ({','.join('gate-' + p for p in there)}) but its summary remote.start "
                         f"({anchor.get('at')}) carries no remote.platforms: a platform that never registered cannot be told from one "
                         f"that does not exist · the gate command records the expected platforms on the summary row "
                         f"(remote.platforms=list:<platform>,<platform>; docs/configuration.md#the-gate-collect-command)")

    # the rows of the run name one commit: a full sha equal to the resolved one, a short one git confirms
    for i in [a] + jobs:
        s = str(rem(events[i]).get('sha'))
        ok = s == sha if full(s) else (sha.startswith(s) and (not full(sha) or git_commits(proj, s) == [sha]))
        if not ok:
            raise Refuse(11, f"the rows of the most recent run of {want} disagree on the commit: {rem(events[i]).get('kind')} "
                             f"({events[i].get('at')}) records sha {s}, the run is {sha}"
                             + ('' if full(s) else ' and git does not confirm the short one names it')
                             + " · a gate command records the full sha (ROTATION_GATE_SHA) on every row")

    # each job's log is this run's alone: a log an earlier remote.start registered may hold that run's end marker
    # and counts, or the two runs' lines mixed
    for i in jobs:
        r = rem(events[i])
        for j in range(i):
            q = rem(events[j])
            if (events[j].get('kind') == 'remote.start' and q.get('log') == r.get('log')
                    and (q.get('host') or None) == (r.get('host') or None)):
                raise Refuse(11, f"the log {r.get('log')} on {r.get('host') or 'this machine'} of {r.get('kind')} {sha} "
                                 f"({events[i].get('at')}) was registered before by {q.get('kind')} {q.get('sha')} "
                                 f"({events[j].get('at')}): its end marker and counts may be that run's · every gate run "
                                 f"writes each job's log to a path no earlier run used")

    def ends(i):
        r = rem(events[i])
        out = []
        for e in events[i + 1:]:
            q = rem(e)
            if e.get('kind') != 'remote.end':
                continue
            if q.get('log'):
                hit = q['log'] == r.get('log') and (not q.get('sha') or same(str(q['sha']), sha))
            else:
                hit = q.get('kind') == r.get('kind') and same(str(q.get('sha') or ''), sha)
            if hit:
                out.append(e)
        return out

    # a result on record is not replaced: a run the gate command finished (exit 0, 1, 2) was not lost, and a
    # remote.end that is not ok is that job's result
    for e in events[a + 1:]:
        x = e.get('exit') if isinstance(e.get('exit'), dict) else {}
        if e.get('kind') == 'gate.exit' and same(str(x.get('sha') or ''), sha) and x.get('rc') in (0, 1, 2):
            raise Refuse(12, f"the gate command of the most recent run of {sha} exited {x.get('rc')} ({e.get('at')}): it "
                             f"finished, its result is the command's, and only a run that did not finish (exit 3 or more, "
                             f"or a launcher that died) is collected")
    for i in sorted({a, *jobs}):
        for e in ends(i):
            st = rem(e).get('status')
            if st is not None and st != 'ok':
                raise Refuse(12, f"{rem(events[i]).get('kind')} {sha} has a remote.end with status {st} ({e.get('at')}, "
                                 f"log {rem(events[i]).get('log')}): its result is on record and is not replaced")

    sid = lambda e: str(e.get('id') or e.get('at'))  # noqa: E731
    out = ['\t'.join(['run', sha, str(rem(anchor).get('log')), sid(anchor), '1' if ends(a) else '0',
                      'multi' if latest else 'single'])]
    for i in jobs:
        r = rem(events[i])
        if not r.get('marker'):
            raise Refuse(5, f"the remote.start of {r.get('kind')} {sha} ({events[i].get('at')}, log {r.get('log')}) has no remote.marker: the kernel cannot tell whether the gate ended")
        plat = r['kind'][len('gate-'):] if latest else '-'
        out.append('\t'.join(['job', plat, r['kind'], str(r.get('log')), str(r['marker']), str(r.get('host') or '-'),
                              sid(events[i]), '1' if ends(i) else '0']))
    return '\n'.join(out)


def main(argv):
    if len(argv) != 3:
        print(__doc__.split('\n\n')[-2].strip())
        return 2
    path, want, proj = argv
    events = []
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            for line in f:
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                if isinstance(e, dict):
                    events.append(e)
    except OSError:
        pass
    try:
        print(select(events, want, proj, path))
    except Refuse as r:
        print(r)
        return r.code
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as e:  # an internal error is not "collected, F > 0" (exit 1): nothing recorded, exit 2
        print(f"internal error in the run selection: {type(e).__name__}: {e}")
        sys.exit(2)
