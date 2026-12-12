#!/usr/bin/env python3
"""One-time permits for the dispatch hook: an escalated model and effort for one dispatch of a round's step.

A permit is an unused `permit.issue` event of the round; the dispatch that takes it must be of its type, for its step
(and attempt when the permit names one) and pass `model` explicitly. It is spent by creating
<state dir>/permits/<id>.used exclusively, so of two dispatches racing for one only one gets it.
"""
import errno, os, re

ALIASES = ("fable", "opus", "sonnet", "haiku")
PERMIT_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*$")


def model_matches(given, expected):
    """an explicit model is an alias (opus) or a full name; it matches the full name it stands for"""
    if given == expected:
        return True
    return given in ALIASES and expected.startswith(f"claude-{given}-")


def free_permits(events, rotation_id):
    """the permits issued in this round and not used yet (by a permit.use on record)"""
    used = {((e.get("permit") or {}).get("id")) for e in events if e.get("kind") == "permit.use"}
    return [e["permit"] for e in events
            if e.get("kind") == "permit.issue" and isinstance(e.get("permit"), dict) and rotation_id
            and e.get("rotationId") == rotation_id and isinstance(e["permit"].get("id"), str)
            and PERMIT_ID_RE.match(e["permit"]["id"]) and e["permit"]["id"] not in used]


def permit_fits(p, ty, given_model, given_effort, step, attempt):
    if p.get("type") != ty or not p.get("model") or not p.get("effort") or not p.get("step"):
        return False
    if given_model is None or not model_matches(given_model, p["model"]) or given_effort not in (None, p["effort"]):
        return False
    if str(p["step"]) != step or (p.get("attempt") is not None and str(p["attempt"]) != str(attempt)):
        return False
    return True


def claim(log, permit_id):
    """True when this call created the permit's .used marker; False when another call already had"""
    d = os.path.join(os.path.dirname(os.path.abspath(log)), "permits")
    os.makedirs(d, exist_ok=True)
    try:
        os.close(os.open(os.path.join(d, f"{permit_id}.used"), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
    except OSError as e:
        if e.errno == errno.EEXIST:
            return False
        raise
    return True
