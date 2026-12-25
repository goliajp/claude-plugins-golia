#!/usr/bin/env python3
"""bundle.sh's work: the plan / bundle / rplan events, each written through event.sh, and the plan files frozen by
their sha256 when they are accepted. Files live under <project>/.claude/bundles/:
  plan.md                                the project plan; frozen as plan.<sha8>.md by `plan revise`
  <lane>/<bundle>/bundle.md              the bundle page; frozen as bundle.<sha8>.md by `accept`, which needs it
                                         to say how many rounds it plans (`rounds: <n>`, or `| r<n> |` table rows)
  <lane>/<bundle>/r<n>.plan.md           a round plan; frozen as r<n>.plan.<sha8>.md by `rplan accept`
Environment (bundle.sh sets it): ROTATION_CLAUDE_DIR, ROTATION_LANE_LABEL, ROTATION_EVENT_SH, ROTATION_WINDOW_LOGS
(every lane's log), ROTATION_REPO.
"""
TEXT_ARGS = 0  # how many of the last arguments came after a `--` that is no longer among them
if __name__ == '__main__':
    # before the imports and the environment they read
    import sys
    sys.dont_write_bytecode = True
    from cli_help import show_help
    TEXT_ARGS = show_help(__doc__)

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import plan_check  # noqa: E402

CLAUDE = os.environ.get('ROTATION_CLAUDE_DIR', '')
LANE = os.environ.get('ROTATION_LANE_LABEL') or 'main'
ROOT = os.path.join(CLAUDE, 'bundles')
NAME = re.compile(r'[a-z0-9][a-z0-9._-]*')


def die(msg, code=2):
    print(f'bundle.sh: {msg}', file=sys.stderr)
    raise SystemExit(code)


def all_events():
    """every lane's events in time order, each tagged `_lane`: the lane whose log it was read from (the first log is
    this lane's; .../lanes/<lane>/events.jsonl is <lane>'s; the first lane's log names it on its events, else main)"""
    out, seen = [], set()
    for i, p in enumerate([p for p in (os.environ.get('ROTATION_WINDOW_LOGS') or '').split(':') if p]):
        if os.path.realpath(p) in seen:
            continue
        seen.add(os.path.realpath(p))
        m = re.search(r'/lanes/([a-z0-9-]+)/events\.jsonl$', p)
        try:
            with open(p, encoding='utf-8', errors='replace') as f:
                for line in f:
                    try:
                        e = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(e, dict):
                        e['_lane'] = LANE if i == 0 else m.group(1) if m else e.get('lane') or 'main'
                        out.append(e)
        except OSError:
            pass
    return sorted(out, key=lambda e: e.get('ts') or 0)


def sha256(path):
    with open(path, 'rb') as f:
        return hashlib.sha256(f.read()).hexdigest()


def freeze(path):
    """(sha256, the frozen copy's path): <stem>.<sha8>.md beside it, written once and never changed"""
    if not os.path.isfile(path):
        die(f'{path} does not exist')
    sha = sha256(path)
    stem = path[:-3] if path.endswith('.md') else path
    frozen = f'{stem}.{sha[:8]}.md'
    if not os.path.exists(frozen):
        shutil.copyfile(path, frozen)
        os.chmod(frozen, 0o444)
    return sha, frozen


def record(kind, **fields):
    args = [f'{k}={v}' for k, v in fields.items() if v is not None]
    env = {**os.environ, 'ROTATION_BUNDLE_WRITER': '1'}
    if fields.get("bundleProtocol") == "int:2":
        env["AUTORUN_EVENT_HEAD_MODE"] = "full"
    r = subprocess.run(['bash', os.environ['ROTATION_EVENT_SH'], kind] + args, capture_output=True, text=True, env=env)
    sys.stderr.write(r.stderr)
    if r.returncode:
        raise SystemExit(r.returncode)
    print(r.stdout.strip())


def bundle_dir(b, lane=None):
    if not NAME.fullmatch(b):
        die(f"bundle '{b}' must be [a-z0-9._-]")
    return os.path.join(ROOT, lane or LANE, b)


def rel(path):
    return os.path.relpath(path, os.path.dirname(CLAUDE))


def kind_of(e, prefix, key, value):
    return (e.get('kind') or '').startswith(prefix) and isinstance(e.get(prefix[:-1]), dict) and e[prefix[:-1]].get(key) == value


def opened_here(events, b):
    """refused unless this lane's log holds the bundle's bundle.open: a bundle is accepted and run in the lane that
    opened it, and its page lives under that lane"""
    if not any(e.get('kind') == 'bundle.open' and (e.get('bundle') or {}).get('id') == b and e.get('_lane') == LANE
               for e in events):
        die(f"bundle '{b}' was never opened in lane {LANE}: bundle.sh open {b} <goal text…> (hardev bundle open) first")


def last_unmet_close(events):
    """the last bundle.close with result unmet that no plan.revise followed, else None"""
    hit = None
    for e in events:
        if e.get('kind') == 'bundle.close' and (e.get('bundle') or {}).get('result') == 'unmet':
            hit = e
        elif e.get('kind') == 'plan.revise':
            hit = None
    return hit


def read_text(path):
    if not os.path.isfile(path):
        die(f'{path} does not exist')
    with open(path, encoding='utf-8') as f:
        return f.read()


def planned_rounds(text):
    """the rounds a bundle page plans: its `rounds: <n>` line, else the highest r<n> of its `| r<n> |` table rows;
    None when it says neither"""
    m = re.search(r'^rounds:\s*(\d+)\s*$', text, re.M)
    if m:
        return int(m.group(1))
    rows = [int(x) for x in re.findall(r'^\|\s*r(\d+)\s*\|', text, re.M)]
    return max(rows) if rows else None


def cmd_bundle(verb, args, events):
    if not args:
        die(f'usage: bundle.sh {verb} <bundle> …')
    b, rest = args[0], args[1:]
    d = bundle_dir(b)
    if verb == 'open':
        if not rest:
            die('open needs the bundle goal text')
        if any(e.get('kind') == 'bundle.open' and (e.get('bundle') or {}).get('id') == b for e in events):
            die(f"bundle '{b}' is already open")
        un = last_unmet_close(events)
        if un:
            die(f"bundle {un['bundle']['id']} closed unmet at {un.get('at')}: record a plan revise first (bundle.sh plan revise)")
        text = words(rest)
        os.makedirs(d, exist_ok=True)
        record('bundle.open', **{'bundle.id': b, 'bundle.lane': LANE, 'bundle.text': text})
    elif verb == 'accept':
        if rest:
            die('usage: bundle.sh accept <bundle>')
        opened_here(events, b)
        page = os.path.join(d, 'bundle.md')
        n = planned_rounds(read_text(page))
        if n is None:
            print(f"bundle.sh: {rel(page)} does not say how many rounds it plans: a line `rounds: <n>`, or a table "
                  "with one `| r<n> |` row per round; not accepted", file=sys.stderr)
            raise SystemExit(1)
        sha, frozen = freeze(page)
        record('bundle.accept', **{'bundle.id': b, 'bundle.sha256': sha, 'bundle.file': rel(frozen),
                                   'bundle.rounds': f'int:{n}'})
    elif verb == 'revise':
        basis, text = take_basis(rest)
        record('bundle.revise', **{'bundle.id': b, 'bundle.basis': basis, 'bundle.text': text})
    elif verb == 'close':
        if len(rest) < 2 or rest[0] not in ('met', 'unmet'):
            die('usage: bundle.sh close <bundle> met|unmet <reading…>')
        record('bundle.close', **{'bundle.id': b, 'bundle.result': rest[0], 'bundle.reading': words(rest[1:])})


def words(args):
    """the text of a call: its first word is no option; `--` before it lets any word through"""
    if args[:1] == ['--'] and len(args) > TEXT_ARGS:
        args = args[1:]
    elif len(args) > TEXT_ARGS and re.fullmatch(r'--?[A-Za-z]\S*', args[0]):
        die(f"unknown option '{args[0]}', nothing recorded (text that begins with one goes after --)")
    if not args:
        die('the text is missing')
    return ' '.join(args)


def take_basis(rest):
    if len(rest) < 3 or rest[0] != '--basis':
        die('needs --basis <the evidence or reason> <text…>')
    return rest[1], words(rest[2:])


def accepts(events, b, n):
    return [e for e in events if e.get('kind') == 'rplan.accept' and (e.get('rplan') or {}).get('bundle') == b
            and str((e.get('rplan') or {}).get('n')) == str(n)]


def cmd_rplan(args, events, bundle_v2=False):
    if len(args) < 3 or not args[2].isdigit():
        die('usage: bundle.sh rplan accept|start|revise|check <bundle> <n> …')
    verb, b, n, rest = args[0], args[1], args[2], args[3:]
    plan = os.path.join(bundle_dir(b), f'r{n}.plan.md')
    allowed = {'check': not rest or (len(rest) == 2 and rest[0] == '--base'), 'accept': rest in ([], ['--pre']),
               'start': not rest}
    if not allowed.get(verb, True):
        die(f"usage: bundle.sh rplan {verb} <bundle> <n>{ {'check': ' [--base <sha>]', 'accept': ' [--pre]', 'start': ''}[verb] }")
    if verb == 'check':
        base = rest[1] if rest[:1] == ['--base'] and len(rest) > 1 else os.environ.get('ROTATION_HEAD') if bundle_v2 else None
        out = plan_check.check(open(plan, encoding='utf-8').read(), os.environ.get('ROTATION_REPO') or '.', base, bundle_v2=bundle_v2)
        print('\n'.join(out) if out else f'PLAN-CHECK PASS {rel(plan)}')
        raise SystemExit(1 if out else 0)
    if verb in ('accept', 'start'):
        opened_here(events, b)
    if verb == 'accept':
        stage = 'pre' if '--pre' in rest else 'final'
        if not os.path.isfile(plan):
            die(f'{plan} does not exist')
        # final acceptance re-resolves the references at today's HEAD (the round before it has landed); pre at the
        # plan's own base
        head = os.environ.get('ROTATION_HEAD') or 'HEAD'
        base = None if stage == 'pre' else head
        out = plan_check.check(open(plan, encoding='utf-8').read(), os.environ.get('ROTATION_REPO') or '.', base)
        if out:
            print('\n'.join(out))
            die(f'r{n} of {b} fails the mechanical check: not accepted', 1)
        sha, frozen = freeze(plan)
        record('rplan.accept', **{'rplan.bundle': b, 'rplan.n': f'int:{n}', 'rplan.stage': stage, 'rplan.sha256': sha,
                                  'rplan.file': rel(frozen), 'rplan.head': None if stage == 'pre' else head})
    elif verb == 'start':
        acc = accepts(events, b, n)
        if not acc:
            die(f'r{n} of {b} was never accepted (bundle.sh rplan accept {b} {n})')
        last = acc[-1]['rplan']
        if last.get('stage') != 'final':
            die(f'r{n} of {b} is only pre-accepted: run bundle.sh rplan accept {b} {n} on the current HEAD first')
        if not os.path.isfile(plan) or sha256(plan) != last.get('sha256'):
            die(f"r{n}.plan.md is not the accepted version {str(last.get('sha256'))[:8]}: accept it again or restore it")
        # the head moved since the final acceptance (a round landed after it): the references are checked again there
        head = os.environ.get('ROTATION_HEAD') or 'HEAD'
        if last.get('head') and last['head'] != head:
            out = plan_check.check(open(plan, encoding='utf-8').read(), os.environ.get('ROTATION_REPO') or '.', head)
            if out:
                print('\n'.join(out))
                die(f"r{n} of {b} was accepted at {last['head'][:9]} and fails the check at {head[:9]}: accept it again")
        record('rplan.start', **{'rplan.bundle': b, 'rplan.n': f'int:{n}', 'rplan.version': last['sha256'][:8],
                                 'rplan.sha256': last['sha256'], 'rplan.file': last.get('file')})
    elif verb == 'revise':
        basis, text = take_basis(rest)
        record('rplan.revise', **{'rplan.bundle': b, 'rplan.n': f'int:{n}', 'rplan.basis': basis, 'rplan.text': text})
    else:
        die(f"unknown rplan verb '{verb}'")


def open_v2(args):
    from bundle_page import frozen_page

    if len(args) != 1:
        die("usage: hardev bundle open BUNDLE")
    bundle = args[0]
    try:
        frozen = frozen_page(os.path.join(bundle_dir(bundle), "bundle.md"))
    except (OSError, ValueError) as exc:
        die(str(exc), 1)
    payload = {**frozen, "id": bundle, "lane": LANE, "text": frozen["goal"], "file": rel(frozen["file"])}
    del payload["goal"]
    record("bundle.open", bundle="raw:" + json.dumps(payload, ensure_ascii=False), bundleProtocol="int:2")


def bind_v2(args, events):
    from pathlib import Path

    from bundle_page import freeze_bytes
    from round_state import RoundState

    if len(args) not in (1, 3) or (len(args) == 3 and args[1] != "--n"):
        die("usage: hardev round bind BUNDLE [--n N]")
    bundle = args[0]
    directory = Path(bundle_dir(bundle))
    state = RoundState(e for e in events if e["_lane"] == LANE)
    state.apply_returns(events, LANE)
    from round_state import unavailable

    if problem := unavailable(state, bundle):
        die(problem)
    current = state.bundles[bundle]
    number = current.next_number()
    if len(args) == 3 and args[2] != str(number):
        die(f"the next plan for {bundle} is r{number}")
    page = directory / f"r{number}.plan.md"
    head = os.environ["ROTATION_HEAD"]
    try:
        data = page.read_bytes()
        problems = plan_check.check(data.decode("utf-8"), os.environ["ROTATION_REPO"], head, bundle_v2=True)
        if problems:
            die("\n".join(problems), 1)
        digest, frozen = freeze_bytes(page, data)
    except (OSError, ValueError) as exc:
        die(str(exc), 1)
    plan = dict(bundle=bundle, n=number, sha256=digest, version=digest[:8], file=rel(frozen),
                stage="final", head=head, bundleVersion=current.version)
    record("rplan.start", rplan="raw:" + json.dumps(plan, ensure_ascii=False), bundleProtocol="int:2")


def main(argv):
    if not argv:
        die('usage: bundle.sh open|accept|revise|close <bundle> … | rplan … | plan revise … | account switch …')
    events = all_events()
    verb, rest = argv[0], argv[1:]
    v2 = os.environ.get("ROTATION_PLAN_MODE") == "bundles" and os.environ.get("ROTATION_BUNDLE_MODE") in ("observe", "enforce")
    if v2 and verb == "open":
        open_v2(rest)
    elif v2 and verb in ("check", "close", "revise", "park"):
        from bundle_actions import dispatch
        from round_state import RoundState

        if not rest:
            die(f"bundle {verb} requires a bundle id")
        state = RoundState(e for e in events if e["_lane"] == LANE)
        current = state.bundles.get(rest[0])
        if not current:
            die(f"{rest[0]} is not a bundle in this lane")
        dispatch(verb, rest, bundle_dir(rest[0]), current, os.environ["ROTATION_HEAD"], rel, record)
    elif v2 and verb == "bind":
        bind_v2(rest, events)
    elif v2 and (verb in ("accept", "plan") or (verb == "rplan" and rest[:1] != ["check"])):
        die("use hardev bundle open, hardev round bind, or hardev step for changes within a bundle round")
    elif verb in ('open', 'accept', 'revise', 'close'):
        cmd_bundle(verb, rest, events)
    elif verb == 'rplan':
        cmd_rplan(rest, events, bundle_v2=v2)
    elif verb == 'plan' and rest[:1] == ['revise']:
        basis, text = take_basis(rest[1:])
        path = os.path.join(ROOT, 'plan.md')
        sha, frozen = freeze(path) if os.path.isfile(path) else (None, None)
        record('plan.revise', **{'plan.basis': basis, 'plan.text': text, 'plan.sha256': sha,
                                 'plan.file': rel(frozen) if frozen else None})
    elif verb == 'account' and rest[:1] == ['switch'] and rest[1:]:
        record('account.switch', **{'account.text': words(rest[1:])})
    else:
        die(f"unknown command '{' '.join(argv)}'")
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
