"""Resolve the active manager session consistently across runtime families."""

from os import environ


def caller_session():
    claude = environ.get("CLAUDE_CODE_SESSION_ID")
    codex = environ.get("CODEX_THREAD_ID")
    family = environ.get("ROTATION_AGENT_FAMILY")
    if family == "claude" or (not family and claude):
        return claude or None
    if family in (None, "", "codex") and codex:
        return f"codex:{codex}"
    return None
