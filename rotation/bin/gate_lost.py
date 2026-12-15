#!/usr/bin/env python3
"""The runner jobs of a gate run whose end was not obtained: adapter_run.sh calls this after the project's gate
command exited 3 or more (did not finish: the ssh dropped, a sync failed, the end marker was not read).

A run is the events appended while the command ran, from its last remote.start of kind gate on (a multi-platform
gate records its summary row first; platform rows before it are not this run's). When it wrote no gate.end, every
gate remote.start of the run (remote.kind gate, or gate-<platform> for one platform of several) with no remote.end
of the same log (or kind and sha) is lost: its job may still be running, or may have ended clean, and only its log
can tell. One printed JSON object per such job is the `remote` of a remote.lost event. The host-less remote.start of
kind gate a multi-platform gate records before its platform rows is the local summary, not a runner job, and gets
none.

A platform the summary row lists (remote.platforms) with no remote.start in the run never registered its job: it
gets no remote.lost (there is no remote.start to copy), and a line on stderr names it.

When the run did write a gate.end with failures, the counts came from a job whose end was not obtained: a WARN line
on stderr names the contract (the gate command must not write gate.end then), and nothing is printed.

usage: gate_lost.py <events.jsonl> <lines before the run> <rc>
exit: 0 · 2 usage
"""
import json
import sys


def gate_kind(k):
    return k == 'gate' or (isinstance(k, str) and k.startswith('gate-'))


def lost(events, rc):
    """(the remote objects of the remote.lost events to record, a line for stderr or None)"""
    ends = [e for e in events if e.get('kind') == 'gate.end' and isinstance(e.get('gate'), dict)]
    if ends:
        failing = [e['gate'] for e in ends if (e['gate'].get('fail') or 0) > 0]
        if not failing:
            return [], None
        g = failing[-1]
        return [], (f"WARN gate.contract the gate command exited {rc} (its result was not obtained) and wrote gate.end "
                    f"sha={g.get('sha')} with {g.get('fail')} fail: those failures may be the lost connection's, and "
                    f"`gate --collect` refuses a sha that has a gate.end · a gate command whose end marker was not "
                    f"obtained writes no gate.end and exits 255 or its own code >= 3, then the job is collected "
                    f"(docs/configuration.md#a-lost-connection)")
    # the run is the last summary row and the gate rows after it (the gate records its summary row first): rows
    # recorded before it are an earlier attempt's, never this run's jobs
    summaries = [i for i, e in enumerate(events) if e.get('kind') == 'remote.start'
                 and isinstance(e.get('remote'), dict) and e['remote'].get('kind') == 'gate']
    events = events[summaries[-1]:] if summaries else events
    starts = []
    for e in events:
        r = e.get('remote') if isinstance(e.get('remote'), dict) else {}
        if e.get('kind') == 'remote.start' and gate_kind(r.get('kind')):
            starts.append(r)
        elif e.get('kind') == 'remote.end':
            if r.get('log'):
                starts = [s for s in starts if s.get('log') != r['log']]
            else:
                starts = [s for s in starts if (s.get('kind'), s.get('sha')) != (r.get('kind'), r.get('sha'))]
    rows = [e['remote'] for e in events if e.get('kind') == 'remote.start' and isinstance(e.get('remote'), dict)
            and gate_kind(e['remote'].get('kind'))]
    # the summary row lists the platforms it expects: a listed platform with no row never registered its job, so it
    # has no remote.start to mark lost; the collect refuses the run for it (11)
    expected = []
    for r in rows:
        if r['kind'] == 'gate' and r.get('platforms'):
            expected = r['platforms']
    multi = bool(expected) or any(r['kind'] != 'gate' for r in rows)
    present = {r['kind'][len('gate-'):] for r in rows if r['kind'] != 'gate'}
    never = [p for p in expected if p not in present]
    note = None
    if never:
        note = (f"adapter_run: gate exited {rc}: platform(s) {','.join(never)} listed on the summary row "
                f"(remote.platforms) recorded no remote.start: the job never registered, so no remote.lost is recorded "
                f"for it and `gate --collect` refuses this run (11) · run the gate again")
    out = []
    for s in starts:
        if multi and s.get('kind') == 'gate':
            continue
        r = {k: s[k] for k in ('kind', 'sha', 'log', 'marker', 'host', 'pid') if s.get(k) not in (None, '')}
        if s['kind'] != 'gate':
            r['platform'] = s['kind'][len('gate-'):]
        r['reason'] = 'ssh-255' if rc == 255 else 'no-marker'
        r['rc'] = rc
        out.append(r)
    return out, note


def main(argv):
    if len(argv) != 3:
        print(__doc__.split('\n\n')[-1].strip(), file=sys.stderr)
        return 2
    path, before, rc = argv[0], int(argv[1]), int(argv[2])
    events = []
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            for n, line in enumerate(f, 1):
                if n <= before:
                    continue
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                if isinstance(e, dict):
                    events.append(e)
    except OSError:
        pass
    out, warn = lost(events, rc)
    if warn:
        print(warn, file=sys.stderr)
    for r in out:
        print(json.dumps(r, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
