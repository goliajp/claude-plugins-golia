"""Attribute bundle decisions to the lane's registered manager."""

from os import environ

from dispatch_lib import manager_session


def record_manager(record, events):
    claude = environ.get("CLAUDE_CODE_SESSION_ID")
    codex = environ.get("CODEX_THREAD_ID")
    family = environ.get("ROTATION_AGENT_FAMILY")
    session = claude if claude and family != "codex" else f"codex:{codex}" if codex else None
    if not session or session != manager_session(events) or environ.get("CLAUDE_CODE_AGENT_ID"):
        return "bundle decisions require the current manager session; register it with hardev manager start"
    record["managerSession"] = session
    return None
