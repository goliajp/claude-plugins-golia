"""Attribute manager decisions inside the event append lock."""

import fcntl
import json
import sys
from os import environ

from manager_permit import claim
from step_lib import read_events
from transcript_lib import find_transcript

TAKEOVER_REASON = "<why you are taking over>"
REASON_WRAPPERS = {"'": "'", '"': '"', "<": ">", "[": "]", "(": ")", "{": "}",
                   "「": "」", "‘": "’", "“": "”", "`": "`",
                   "（": "）", "【": "】", "《": "》", "『": "』"}
REASON_TRAILING_PUNCTUATION = ".。!,！，"

DECISIONS = {
    "bundle.open", "bundle.accept", "bundle.revise", "bundle.park", "bundle.close",
    "rplan.accept", "rplan.start", "rplan.revise", "plan.revise",
    "round.unbundled", "round.attributed", "step.ruling", "lane.accepted",
    "lane.return.withdrawn", "lane.return.moved", "lane.delivered",
    "manager.start", "manager.verify", "manager.spawn", "manager.resume", "manager.stop",
}


def valid_takeover(reason):
    if not isinstance(reason, str):
        return False
    value = " ".join(reason.casefold().split()).rstrip(REASON_TRAILING_PUNCTUATION).rstrip()
    while len(value) >= 2 and REASON_WRAPPERS.get(value[0]) == value[-1]:
        value = value[1:-1].strip().rstrip(REASON_TRAILING_PUNCTUATION).rstrip()
    return value not in ("", "reason", TAKEOVER_REASON[1:-1])


def caller_session(strict=False):
    claude = environ.get("CLAUDE_CODE_SESSION_ID")
    codex = environ.get("CODEX_THREAD_ID")
    family = environ.get("ROTATION_AGENT_FAMILY")
    if strict and not family and claude and codex:
        return None
    if family == "claude" or (not family and claude):
        return claude or None
    if not family or family == "codex":
        return f"codex:{codex}" if codex else None
    return None


def current_manager(events):
    for row in reversed(events):
        if not row.get("managerProof"):
            continue
        if row.get("kind") == "manager.stop":
            return {}
        if row.get("kind") == "manager.start":
            return row
    return {}


def manager_session(events):
    """the session the lane's manager runs in: the last manager.start / manager.spawn, unless a manager.stop followed"""
    if environ.get("ROTATION_BUNDLE_MODE") == "enforce":
        return current_manager(events).get("managerSession")
    session = None
    for e in events:
        k = e.get("kind")
        if k in ("manager.start", "manager.spawn"):
            session = e.get("managerSession")
        elif k == "manager.stop":
            session = None
    return session


def thread_kind(thread):
    try:
        path = find_transcript(thread, f"codex:{thread}")
        if not path:
            return "unknown"
        with open(path, encoding="utf-8") as stream:
            first = json.loads(stream.readline())
        body = first.get("payload")
        if first.get("type") != "session_meta" or not isinstance(body, dict) or body.get("id") != thread:
            return "unknown"
        source = body.get("source")
        if body.get("parent_thread_id") or (isinstance(source, dict) and source.get("subagent")):
            return "child"
        if source in ("cli", "exec", "vscode", "appServer"):
            return "root"
    except (OSError, ValueError, AttributeError):
        pass
    return "unknown"


def legacy_record_manager(record, events):
    session = caller_session()
    if not session or session != manager_session(events) or environ.get("CLAUDE_CODE_AGENT_ID"):
        return "bundle decisions require the current manager session; register it with hardev manager start"
    record["managerSession"] = session
    return None


def authorization(record, events):
    kind = record["kind"]
    lane = environ.get("ROTATION_LANE")
    start = f"hardev --lane {lane} manager start" if lane else "hardev manager start"
    takeover_command = f"{start} --takeover '{TAKEOVER_REASON}'"
    if kind not in environ.get("HARDEV_MANAGER_EVENTS", "").split():
        return f"use the corresponding hardev command directly (register with {start})", None
    if environ.get("ROTATION_AGENT_ID"):
        return "a call carrying ROTATION_AGENT_ID cannot act as manager", None
    if environ.get("CLAUDE_CODE_AGENT_ID"):
        return "a call carrying CLAUDE_CODE_AGENT_ID cannot act as manager", None
    session = caller_session(strict=True)
    if not session:
        return ("a Claude or Codex session is required; set ROTATION_AGENT_FAMILY if both session IDs are present", None)
    codex = session.startswith("codex:")
    ident = session[6:] if codex else session
    if any(e.get("kind") == "agent.start" and (e.get("agent") or {}).get("id") in (ident, session) for e in events):
        return "this session is registered as an agent in this lane", None
    current = current_manager(events)
    active = current.get("managerSession")
    if kind == "manager.start":
        manager = record.setdefault("manager", {})
        takeover = manager.get("takeover")
        if takeover is not None and not valid_takeover(takeover):
            return "a takeover needs a reason", None
        if active and active != session and not takeover:
            return (f"{active} has managed this lane since {current.get('at') or current.get('ts')}; "
                    f"use {takeover_command}", None)
        if codex:
            manager["threadKind"] = thread_kind(ident)
            if manager["threadKind"] == "child":
                return "a Codex child thread cannot register as manager", None
            if manager["threadKind"] == "unknown":
                manager["warning"] = "Codex rollout missing or unrecognized; thread kind is unknown"
        if active and active != session:
            manager.update(replaces=current.get("id"), reason=takeover)
    elif not active or active != session:
        since = f" since {current.get('at') or current.get('ts')}" if active else ""
        action = takeover_command if active else start
        return (f"requires the current manager session ({active or 'unregistered'}{since}); use {action}", None)
    proof = {"kind": "codex-thread"} if codex else claim(session, environ.get("HARDEV_MANAGER_DIGEST"))
    if not proof:
        return ("no permit for this call; run a single hardev command from the manager session "
                "with the current plugin loaded and single-quote literal arguments containing shell characters", None)
    record.update(managerSession=session, managerStart=record.get("id") if kind == "manager.start" else current.get("id"))
    if kind == "lane.accepted":
        record["acceptance"]["managerSession"] = session
    elif kind == "step.ruling":
        record["managerAgent"] = ident if codex else None
    return None, proof


def finish(record, proof):
    if proof["kind"] == "claude-permit":
        proof = claim(record["managerSession"], environ.get("HARDEV_MANAGER_DIGEST"), consume=True)
    if proof is None:
        return "no unused permit for this call; run the hardev command again"
    record["managerProof"] = proof
    manager = record.get("manager") or {}
    manager.pop("takeover", None)
    if warning := manager.get("warning"):
        print(f"manager: {warning}", file=sys.stderr)
    return None


def check(path):
    try:
        with open(path, encoding="utf-8") as log:
            fcntl.flock(log, fcntl.LOCK_EX)
            record = {"kind": "manager.check"}
            problem, proof = authorization(record, read_events(path))
            if not problem:
                problem = finish(record, proof)
    except FileNotFoundError:
        problem = "no registered manager; use hardev manager start"
    if problem:
        print(f"manager: {problem}", file=sys.stderr)
        return 2
    session = record["managerSession"]
    family, _, raw = session.partition(":") if session.startswith("codex:") else ("claude", "", session)
    print(f"MANAGER OK {family} {raw}")
    return 0


if __name__ == "__main__":
    sys.exit(check(sys.argv[1]))
