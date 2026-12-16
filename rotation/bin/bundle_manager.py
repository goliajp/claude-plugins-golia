"""Attribute bundle decisions to the lane's registered manager."""

from os import environ

from dispatch_lib import manager_session
from session_identity import caller_session


def record_manager(record, events):
    session = caller_session()
    if not session or session != manager_session(events) or environ.get("CLAUDE_CODE_AGENT_ID"):
        return "bundle decisions require the current manager session; register it with hardev manager start"
    record["managerSession"] = session
    return None
