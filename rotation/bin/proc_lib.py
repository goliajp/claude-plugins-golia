"""Whether a registered pid still names the process that registered it."""

import os
import subprocess
import time


def started_text(pid):
    """`ps -o lstart=` of a local process with its blanks collapsed, or None when it is gone"""
    r = subprocess.run(['ps', '-o', 'lstart=', '-p', str(pid)], capture_output=True, text=True,
                       env={**os.environ, 'LC_ALL': 'C'})
    text = ' '.join(r.stdout.split())
    return text if r.returncode == 0 and text else None


def process_started(pid):
    """the epoch second a local process started, or None when it is gone or not ours to see"""
    text = started_text(pid)
    return None if text is None else int(time.mktime(time.strptime(text, '%a %b %d %H:%M:%S %Y')))


def session_started():
    """the epoch second the Claude Code process this runs under started, or None outside one: the ancestor Claude Code
    names in CLAUDE_PID, else the nearest one that runs as claude. ROTATION_SESSION_STARTED replaces the lookup (the
    self-tests pin it; 0 = not known)"""
    pinned = os.environ.get('ROTATION_SESSION_STARTED')
    if pinned:
        return int(pinned) or None
    named, nearest, pid = os.environ.get('CLAUDE_PID'), None, os.getppid()
    while pid > 1:
        if str(pid) == named:
            return process_started(pid)
        r = subprocess.run(['ps', '-o', 'ppid=,comm=', '-p', str(pid)], capture_output=True, text=True)
        parent, _, comm = r.stdout.strip().partition(' ')
        if not parent.isdigit():
            break
        # the native install runs as claude, or as its version number under .../claude/versions/. The whole name: on
        # Linux a script goes by its own, and a wrapper called my-claude.sh started just now
        if nearest is None and (os.path.basename(comm) == 'claude' or '/claude/versions/' in comm):
            nearest = pid
        pid = int(parent)
    return None if nearest is None else process_started(nearest)


def same_process(pid, registered_ts):
    """None when pid is gone; True when it started no later than its registration (the shell registers itself after
    it starts, with a second of slack for the clock's rounding); False when the system has since handed the pid to
    another process"""
    started = process_started(pid)
    if started is None:
        return None
    return started <= (registered_ts or 0) + 1
