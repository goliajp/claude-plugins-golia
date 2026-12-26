#!/usr/bin/env python3
"""What `hardev agent launch`, `hardev agent wait` and the recovery page share about marspot helpers: the calls to
marspot-peer, the events only those two commands write, and which helper dispatches are still to be collected.

A helper dispatch is an agent.dispatch with via=helper and an id `h-<16 hex>`. The agent.start that follows carries
agent.id `marspot-<helper id>` and agent.via=helper; the agent.end carries hook.event=HelperStop, the mark of an end the
kernel saw itself, as SubagentStop is for a Claude subagent."""
import hashlib
import json
import os
import re
import subprocess

from review_identity import fields
from tables_lib import marspot_peer

BIN = os.path.dirname(os.path.abspath(__file__))
KDIR = os.path.dirname(BIN)
STOP = {"event": "HelperStop"}
OUTSIDE = ""  # the round of an event that belongs to none: its rotationId is null, not the round in progress
VERDICT = re.compile(r"REVIEW (pass|changes) n=(\d+)\s*")
CAUSES = re.compile(r"causes:(.*)")
NO_FILE = "no result file"
TIMEOUT = 60  # seconds one marspot-peer call may take
WRITER = ('SCRIPT_DIR=$0; . "$SCRIPT_DIR/lib.sh"; . "$SCRIPT_DIR/review_effects.sh"; '
          'autorun_record_with_review_receipt "$@" || exit "$?"; autorun_arbitrate_review')


class MarspotError(Exception):
    def __init__(self, code, message, answer=None):
        super().__init__(message)
        self.code = code
        self.answer = answer  # the refusal as marspot sent it, when it sent one


def marspot(*args, text=None):
    """the `result` of one marspot-peer call, or MarspotError with the error code of its answer"""
    try:
        done = subprocess.run([marspot_peer() or "marspot-peer", *args], input=text, capture_output=True, text=True,
                              timeout=TIMEOUT)
    except FileNotFoundError:
        raise MarspotError("not_installed", "marspot-peer is neither where worker-backend says nor on PATH") from None
    except PermissionError:
        raise MarspotError("not_installed", f"{marspot_peer()} is not an executable marspot-peer") from None
    except subprocess.TimeoutExpired:
        raise MarspotError("timeout", f"marspot-peer {' '.join(args[:2])} did not answer within {TIMEOUT} s") from None
    try:
        answer = json.loads(done.stdout)
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        why = (done.stderr or done.stdout).strip() or f"marspot-peer exit {done.returncode}"
        # exit 0 with no JSON: the request was taken and its answer lost. exit 2 with none: a call it does not know
        raise MarspotError({0: "garbled", 2: "unsupported"}.get(done.returncode, "no_answer"), why)
    if answer.get("ok") is not True:
        code, message = answer.get("error") or "no_answer", answer.get("message") or done.stdout.strip()
        if code == "not_supported" or (code == "bad_request" and str(message).startswith("unknown op")):
            code = "unsupported"
        raise MarspotError(code, message, answer)
    return fields(answer.get("result"))


def all_rows():
    """marspot's helper list as it answers it, closed helpers too"""
    rows = marspot("helper", "list", "--all", "--json").get("helpers")
    if not isinstance(rows, list):
        raise MarspotError("no_answer", "the helper list has no `helpers`")
    return [row for row in rows if isinstance(row, dict)]


def split(rows):
    """(the helpers that are there, the closed ones). Since 0.26.0 marspot goes on listing a helper after it was closed,
    with the state `closed` and the result it kept; before that it left the list"""
    return [r for r in rows if r.get("state") != "closed"], [r for r in rows if r.get("state") == "closed"]


def helper_rows():
    return split(all_rows())


def by_id(rows):
    return {str(row["id"]): row for row in rows if "id" in row}


def listed():
    """the helpers that are there, by helper id; a closed one is gone"""
    return by_id(helper_rows()[0])


def labelled(rows, ident):
    """the row that carries the dispatch id as its label, of several closed ones the last closed, or None"""
    return max((r for r in rows if r.get("label") == ident), key=lambda r: r.get("stopped_ms") or 0, default=None)


def read_file(path):
    """(the bytes of a result, None), or (None, why there are none)"""
    try:
        with open(path or "", "rb") as f:
            return f.read(), None
    except FileNotFoundError:
        return None, NO_FILE
    except OSError as e:
        return None, f"its result cannot be read ({e.strerror}): {path}"


def kept_result(row):
    """(the bytes of the result marspot kept of a closed helper, None), or (None, why there is none to take)"""
    content, why = read_file(row.get("result_path"))
    if content is not None and hashlib.sha256(content).hexdigest() != row.get("result_sha"):
        return None, f"the result marspot kept differs from its result_sha: {row['result_path']}"
    return content, why


def record(kind, round_id=None, **body):
    """append one event through the kernel's writer; its exit code. Without round_id it gets the round in progress"""
    env = dict(os.environ)
    env.pop("ROTATION_REVIEW_ROUND", None)
    if round_id is not None:
        env["ROTATION_REVIEW_ROUND"] = round_id
    pairs = [f"{key}=raw:{json.dumps(value, ensure_ascii=False, separators=(',', ':'))}" for key, value in body.items()]
    return subprocess.run(["bash", "-c", WRITER, BIN, kind, *pairs], env=env).returncode


def hardev(*words):
    """a hardev call that reaches this project and lane from any directory"""
    lane = os.environ.get("ROTATION_LANE")
    return [os.path.join(BIN, "hardev"), "--project", os.environ["ROTATION_PROJECT_DIR"],
            *(["--lane", lane] if lane else []), *words]


def find_dispatch(events, ident):
    return next((e for e in events if e.get("kind") == "agent.dispatch" and fields(e.get("dispatch")).get("id") == ident
                 and e["dispatch"].get("via") == "helper"), None)


def round_of(event):
    """the round to record a dispatch's later events under"""
    return event.get("rotationId") or OUTSIDE


def find_start(events, ident):
    return next((e["agent"] for e in events if e.get("kind") == "agent.start" and fields(e.get("agent")).get("via") == "helper"
                 and fields(e.get("dispatch")).get("id") == ident), None)


def running_agent(events, ident):
    """whether an agent of this log is registered under `ident` and has not ended"""
    live = {}
    for e in events:
        agent = fields(e.get("agent"))
        if e.get("kind") == "agent.start" and agent.get("id") == ident:
            live = agent
        elif e.get("kind") == "agent.end" and live and ident == agent.get("id", ident) and agent.get("name") == live.get("name"):
            live = {}
    return bool(live)


def ending(events, ident):
    """how a helper dispatch ended, (status, reason): status ok | fail | abandoned, `late` when its round had closed
    before; None while open"""
    for e in events:
        if (e.get("kind") == "agent.end" and fields(e.get("hook")).get("event") == "HelperStop"
                and fields(e.get("dispatch")).get("id") == ident):
            return e["agent"].get("status"), e["agent"].get("reason")
        rejection = fields(e.get("reviewRejection"))
        if (e.get("kind") == "review.rejected" and rejection.get("class") == "late-end"
                and rejection.get("dispatch") == ident):
            return "late", None
    return None


def outcome(events, ident):
    return (ending(events, ident) or (None,))[0]


# the kinds only the kernel writes (writer=hook, or refused by event.sh): an event of any other kind is anybody's
CHECK_KINDS = ("agent.verified", "agent.deviation", "agent.unverified")


def vouched_copy(events, ident, saved):
    """the bytes of rotation-state/results/<id>.md when the kernel's own record of the dispatch carries their sha256,
    else None: anybody can put a file there"""
    shas = set()
    for e in events:
        check, rejection = fields(e.get("check")), fields(e.get("reviewRejection"))
        if e.get("kind") in CHECK_KINDS and check.get("via") == "helper" and check.get("dispatch") == ident:
            shas.add(check.get("resultSha"))
        elif e.get("kind") == "review.rejected" and rejection.get("class") == "late-end" and rejection.get("dispatch") == ident:
            shas.add(rejection.get("resultSha"))
    shas.discard(None)
    content = read_file(saved)[0] if shas else None
    return content if content is not None and hashlib.sha256(content).hexdigest() in shas else None


def result_of(events, helper, saved, ident, closed=None):
    """(the bytes of the helper's result, None): the copy an earlier `wait` took and recorded, else what marspot kept of
    it when its row is `closed`, else its own file; or (None, why there is none)"""
    content = vouched_copy(events, ident, saved)
    if content is not None:
        return content, None
    return kept_result(closed) if closed else read_file(helper["resultPath"])


def verdict_in(content):
    """(verdict, findings) from the first line of a review's result, None when it is not the fixed form"""
    lines = content.decode("utf-8", "replace").split("\n")
    first = next((line for line in lines if line.strip() and not line.startswith("```")), "")
    found = VERDICT.fullmatch(first)
    if not found or (found[1] == "pass") != (int(found[2]) == 0):
        return None
    return "pass" if found[1] == "pass" else "fail", int(found[2])


def causes_in(content):
    """{"causes": [words]} from the first `causes: <word>, <word>` line of a review's result, {} without one; the
    words are not checked"""
    for line in content.decode("utf-8", "replace").split("\n"):
        if found := CAUSES.fullmatch(line.strip()):
            words = [w.strip() for w in found[1].split(",") if w.strip()]
            return {"causes": words} if words else {}
    return {}


def uncollected(events):
    """the allowed helper dispatches with no end on record"""
    return [dict(e["dispatch"], ts=e.get("ts"), agent=find_start(events, e["dispatch"]["id"])) for e in events
            if e.get("kind") == "agent.dispatch" and fields(e.get("dispatch")).get("via") == "helper"
            and e["dispatch"].get("decision") == "allow" and outcome(events, e["dispatch"]["id"]) is None]


def forged(doc, log):
    """why a handwritten agent.start / stop / end is refused: it claims or names a helper dispatch"""
    from dispatch_audit import read_events

    agent, dispatch = fields(doc.get("agent")), fields(doc.get("dispatch"))
    claims = any({"via", "helper"} & part.keys() for part in (doc, agent, dispatch))
    named = {dispatch.get("id"), fields(agent.get("review")).get("dispatch")} - {None}
    if not claims:
        for e in read_events(log):
            known = fields(e.get("dispatch")) if e.get("kind") == "agent.dispatch" else fields(e.get("agent"))
            if known.get("via") == "helper" and known.get("id") in named | {agent.get("id")} - {None}:
                claims = True
                break
    return "the events of a helper dispatch are recorded only by hardev agent launch and hardev agent wait" if claims else None


def refused_settings(family, error):
    """the ways out when marspot refuses a claude helper's settings file, as it does under a manager pane that asks for
    permission; the file is never dropped to get the start through, which would bring the instructions and the rotation
    hooks back"""
    if family != "claude" or error.code != "bad_request" or "settings" not in str(error):
        return ""
    return ("\nThe settings file keeps the instructions and the rotation hooks out of the helper, so it is not left out. "
            "Run the manager pane in bypass permission mode, or launch with --family codex")
