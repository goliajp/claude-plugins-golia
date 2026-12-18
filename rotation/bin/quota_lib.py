"""What `hardev agent launch` does when marspot has no account for a model, or no room for another helper pane.

no_account: for a dispatch of a stable work id (--work, or --step), launch asks ROTATION_QUOTA_CMD whether to wait
for a reset or to try the other family. The rule is the command's; the kernel only counts the work's states from the
log, sends them as one JSON line on stdin, reads one JSON line back and records it as dispatch.quota. A command that
fails, times out or answers out of shape is recorded as decision cmd_failed and the other family is tried at once, as
without the command. limit_count, limit_rate: marspot's top-level pane is full, which is no failure of the work: exit 7
and no other family."""
import contextlib
import datetime
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile

from helper_lib import STOP, record
from review_identity import fields
from tables_lib import FAMILIES

DECISIONS = ("wait", "retry", "switch_family", "defer", "give_up")
WAITS = ("wait", "retry")
LEAVES = ("defer", "give_up")
PANE_FULL = ("limit_count", "limit_rate")
RETRY_S = 60      # a reset the readings show and marspot does not yet: try again after a minute
TIMEOUT_S = 60    # ROTATION_QUOTA_TIMEOUT_S overrides it
WAIT_MAX_S = 8 * 86400  # a weekly quota resets within 7 days: a longer wait is no reading of one
BREAKS = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]")


def states(events, work):
    """(retried, waited, tried) of a work since its last helper start: whether a retry or a wait was decided, and the
    families whose dispatches ended for no account"""
    family = {}
    since = 0
    for i, e in enumerate(events):
        d = fields(e.get("dispatch"))
        if e.get("kind") == "agent.dispatch" and d.get("via") == "helper" and d.get("work") == work:
            family[d.get("id")] = d.get("family")
        elif e.get("kind") == "agent.start" and fields(e.get("agent")).get("via") == "helper" and d.get("id") in family:
            since = i + 1
    retried = waited = False
    tried = []
    for e in events[since:]:
        q, agent = fields(e.get("quota")), fields(e.get("agent"))
        if e.get("kind") == "dispatch.quota" and q.get("work") == work:
            retried = retried or q.get("decision") == "retry"
            waited = waited or q.get("decision") == "wait"
        elif (e.get("kind") == "agent.end" and fields(e.get("hook")).get("event") == STOP["event"]
              and agent.get("reason") == "no_account" and fields(e.get("dispatch")).get("id") in family):
            f = family[e["dispatch"]["id"]]
            if f in FAMILIES and f not in tried:
                tried.append(f)
    return retried, waited, tried


def timeout_s():
    raw = os.environ.get("ROTATION_QUOTA_TIMEOUT_S") or str(TIMEOUT_S)
    try:
        value = float(raw)
    except ValueError:
        return None
    return value if value > 0 else None


def refuse_constant(name):
    raise ValueError(f"{name} is not JSON")


def shaped(text):
    """the answer's decision, waitS and why, or why the answer is out of shape"""
    lines = text.strip().split("\n")
    if len(lines) != 1 or not lines[0]:
        return None, f"{len(lines) if lines[0] else 0} lines on stdout, not one"
    try:
        answer = json.loads(lines[0], parse_constant=refuse_constant)
    except ValueError:
        return None, "stdout is not JSON"
    if not isinstance(answer, dict):
        return None, "stdout is not a JSON object"
    decision, wait_s, why = answer.get("decision"), answer.get("waitS"), answer.get("why")
    if decision not in DECISIONS:
        return None, f"decision {decision!r} is not one of {', '.join(DECISIONS)}"
    if wait_s is not None and (isinstance(wait_s, bool) or not isinstance(wait_s, (int, float))
                           or not 0 <= wait_s <= WAIT_MAX_S):
        return None, f"waitS {wait_s!r} is not a number of seconds from 0 to {WAIT_MAX_S}"
    if decision == "wait" and wait_s is None:
        return None, "decision wait without waitS"
    if why is not None and not isinstance(why, str):
        return None, "why is not a string"
    return {"decision": decision, "waitS": wait_s, "why": why}, None


def ask(command, request):
    """run the quota command once: (its decision, None) or (None, why it failed)"""
    limit = timeout_s()
    if limit is None:
        return None, f"ROTATION_QUOTA_TIMEOUT_S={os.environ.get('ROTATION_QUOTA_TIMEOUT_S')!r} is not a positive number"
    # files, not pipes: the answer is read once the command has exited, whatever a child it left holds open
    with tempfile.TemporaryFile() as stdin, tempfile.TemporaryFile() as answer, tempfile.TemporaryFile() as said:
        stdin.write((json.dumps(request) + "\n").encode())
        stdin.seek(0)
        try:
            p = subprocess.Popen(shlex.split(command), stdin=stdin, stdout=answer, stderr=said, start_new_session=True,
                                 cwd=os.environ.get("ROTATION_PROJECT_DIR"))
        except (OSError, ValueError) as e:
            return None, f"cannot run: {e}"
        try:
            p.wait(timeout=limit)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):  # it may have exited, its group with it, since the timeout
                os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            return None, f"no answer within {limit:g} s"
        answer.seek(0)
        said.seek(0)
        out, err = answer.read().decode(errors="replace"), said.read().decode(errors="replace")
    if p.returncode != 0:
        last = (err.strip().split("\n") or [""])[-1]
        return None, f"exit {p.returncode}" + (f": {last}" if last else "")
    return shaped(out)


def one_line(text):
    """the command's why as printed: a line break in it would print a line of its own"""
    return BREAKS.sub(" ", text)


def until(seconds):
    at = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=seconds)
    return at.strftime("%Y-%m-%dT%H:%M:%SZ")


def no_account(events, round_id, work, ident, family, model, task):
    """after a dispatch of a stable work ended for no account: returns to try the other family, else exits 7 (wait)
    or 4 (leave)"""
    command = os.environ.get("ROTATION_QUOTA_CMD")
    if not command:
        return
    retried, waited, tried = states(events, work)
    request = {"task": task, "family": family, "model": model, "work": work, "dispatch": ident,
               "retried": retried, "waited": waited, "tried": tried}
    if empty := [k for k in ("task", "family", "model", "work", "dispatch") if not request[k]]:
        decided, why = None, f"{', '.join(empty)} empty: the command was not run"
    else:
        decided, why = ask(command, request)
    quota = dict(decided or {"decision": "cmd_failed", "waitS": None, "why": why},
                 work=work, dispatch=ident, family=family, model=model, task=task,
                 asked={"retried": retried, "waited": waited, "tried": tried})
    if record("dispatch.quota", round_id, quota=quota) != 0:
        print("agent launch: the quota decision could not be recorded", file=sys.stderr)
    decision = quota["decision"]
    if decision in WAITS:
        wait_s = RETRY_S if decision == "retry" else quota["waitS"]
        print(f"QUOTA-WAIT until={until(wait_s)} work={work} family={family} model={model} decision={decision}"
              + (f" why={one_line(quota['why'])}" if quota["why"] else ""))
        print("run the same launch again then: the work is started once", file=sys.stderr)
        sys.exit(7)
    if decision in LEAVES:
        print(f"agent launch: no account for {family} {model}, and the quota rule says {decision}"
              + (f": {one_line(quota['why'])}" if quota["why"] else "") + "; nothing is running", file=sys.stderr)
        sys.exit(4)
    if decision == "cmd_failed":
        print(f"agent launch: ROTATION_QUOTA_CMD failed ({why}); trying the other family", file=sys.stderr)


def pane_full(ident, error):
    """marspot's top-level pane has no room: exit 7, PANE-FULL first, the other family not tried"""
    answer = getattr(error, "answer", None) or {}
    after = answer.get("retry_after")
    print(f"PANE-FULL dispatch={ident} reason={error.code}" + (f" retry_after={after}" if after is not None else ""))
    print(f"agent launch: {error}; nothing is running. Launch again once a helper of this pane has ended"
          + (f", or after {after} s" if after is not None else ""), file=sys.stderr)
    sys.exit(7)
