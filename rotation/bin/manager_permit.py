"""Issue and redeem Claude manager command receipts."""

import errno
import fcntl
import hashlib
import json
import os
import re
import shlex
import sys
import tempfile
import time
from pathlib import Path

TTL = 600
BARE_META = set(";&|<>(){}$\\*?[~#!`\n\r")
DOUBLE_META = set("$\\!`")


def literal_argv(command):
    quote = None
    for char in command:
        if quote:
            if char == quote:
                quote = None
            elif quote == '"' and char in DOUBLE_META:
                return None
        elif char in ("\"", "'"):
            quote = char
        elif char in BARE_META:
            return None
    if quote or not re.match(r"^[ \t]*hardev(?:[ \t]|$)", command):
        return None
    return shlex.split(command)


def digest(argv, cwd):
    parts = [*argv, os.path.realpath(cwd)]
    return hashlib.sha256(b"\0".join(map(os.fsencode, parts))).hexdigest()


def permit_path(session, key):
    if not (re.fullmatch(r"[A-Za-z0-9_-]+", session or "") and re.fullmatch(r"[a-f0-9]{64}", key or "")):
        return None
    base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    return base / "rotation-kernel" / "permits" / session / key


def read_permit(path):
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
        if (isinstance(record, dict) and isinstance(record.get("at"), (float, int))
                and 0 <= time.time() - record["at"] <= TTL
                and isinstance(record.get("toolUseId"), str) and record["toolUseId"]):
            return {"kind": "claude-permit", "toolUseId": record["toolUseId"]}
    except (OSError, ValueError):
        pass
    return None


def claim(session, key, consume=False):
    path = permit_path(session, key)
    if path is None:
        return None
    if not consume:
        return read_permit(path)
    try:
        with tempfile.TemporaryDirectory(prefix=".claimed-", dir=path.parent) as private:
            claimed = Path(private) / "permit"
            path.rename(claimed)
            return read_permit(claimed)
    except OSError:
        return None


def expire(directory, cutoff):
    for old in directory.iterdir():
        if re.fullmatch(r"[a-f0-9]{64}", old.name):
            try:
                if old.stat().st_mtime < cutoff:
                    old.unlink()
            except FileNotFoundError:
                pass


def expire_sessions(root, current):
    cutoff = time.time() - TTL
    for directory in root.iterdir():
        if directory.is_symlink() or not directory.is_dir() or not re.fullmatch(r"[A-Za-z0-9_-]+", directory.name):
            continue
        if directory == current or directory.stat().st_mtime < cutoff:
            expire(directory, cutoff)
            if directory != current:
                try:
                    directory.rmdir()
                except OSError as error:
                    if error.errno != errno.ENOTEMPTY:
                        raise


def issue(path, tool_use):
    root = path.parent.parent
    root.mkdir(parents=True, mode=0o700, exist_ok=True)
    with (root / ".issue.lock").open("a") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        path.parent.mkdir(mode=0o700, exist_ok=True)
        write_permit(path, tool_use)
        try:
            expire_sessions(root, path.parent)
        except OSError:
            pass


def write_permit(path, tool_use):
    with tempfile.TemporaryDirectory(prefix=".issue-", dir=path.parent) as private:
        temp = Path(private) / "permit"
        fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump({"toolUseId": tool_use, "at": time.time()}, stream)
        temp.replace(path)


def hook(payload):
    if (not isinstance(payload, dict) or payload.get("hook_event_name") != "PreToolUse"
            or payload.get("tool_name") != "Bash" or "agent_id" in payload):
        return
    args = payload.get("tool_input")
    command = args.get("command") if isinstance(args, dict) else None
    cwd, session, tool_use = (payload.get(key) for key in ("cwd", "session_id", "tool_use_id"))
    if not all(isinstance(value, str) and value and "\0" not in value
               for value in (command, cwd, session, tool_use)) or not os.path.isabs(cwd):
        return
    if argv := literal_argv(command):
        if path := permit_path(session, digest(argv[1:], cwd)):
            issue(path, tool_use)


if __name__ == "__main__":
    if sys.argv[1] == "digest":
        print(digest(sys.argv[2:], os.getcwd()))
    else:
        try:
            hook(json.load(sys.stdin))
        except (OSError, ValueError):
            pass
