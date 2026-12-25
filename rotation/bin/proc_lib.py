"""Whether a registered pid still names the process that registered it."""

import calendar
import os
import subprocess
import time


def started_text(pid, **env):
    """`ps -o lstart=` of a local process with its blanks collapsed, or None when it is gone"""
    r = subprocess.run(['ps', '-o', 'lstart=', '-p', str(pid)], capture_output=True, text=True,
                       env={**os.environ, 'LC_ALL': 'C', **env})
    text = ' '.join(r.stdout.split())
    return text if r.returncode == 0 and text else None


def process_started(pid):
    """the epoch second a local process started, or None when it is gone or not ours to see"""
    text = started_text(pid, TZ='UTC0')  # local time is ambiguous in the hour a clock change repeats
    return None if text is None else int(calendar.timegm(time.strptime(text, '%a %b %d %H:%M:%S %Y')))


def session_process():
    """the pid of the Claude Code process this runs under, or None outside one: the ancestor Claude Code names in
    CLAUDE_PID, else the nearest one that runs as claude"""
    named, nearest, pid = os.environ.get('CLAUDE_PID'), None, os.getppid()
    while pid > 1:
        if str(pid) == named:
            return pid
        r = subprocess.run(['ps', '-o', 'ppid=,comm=', '-p', str(pid)], capture_output=True, text=True)
        parent, _, comm = r.stdout.strip().partition(' ')
        if not parent.isdigit():
            break
        # the native install runs as claude, or as its version number under .../claude/versions/. The whole name: on
        # Linux a script goes by its own, and a wrapper called my-claude.sh started just now
        if nearest is None and (os.path.basename(comm) == 'claude' or '/claude/versions/' in comm):
            nearest = pid
        pid = int(parent)
    return nearest


def starters():
    """the pids from the parent up to the nearest Claude Code or Codex process; the parent alone when none is above or ps
    cannot be run (a sandbox), and nothing under pid 1"""
    named, chain, pid = os.environ.get('CLAUDE_PID'), [], os.getppid()
    while pid > 1:
        chain.append(pid)
        try:
            r = subprocess.run(['ps', '-o', 'ppid=,comm=', '-p', str(pid)], capture_output=True, text=True)
        except OSError:
            break
        parent, _, comm = r.stdout.strip().partition(' ')
        if str(pid) == named or os.path.basename(comm) in ('claude', 'codex') or '/claude/versions/' in comm:
            return chain
        if not parent.isdigit():
            break
        pid = int(parent)
    return chain[:1]


def same_process(pid, registered_ts):
    """None when pid is gone; True when it started no later than its registration (the shell registers itself after
    it starts, with a second of slack for the clock's rounding); False when the system has since handed the pid to
    another process"""
    started = process_started(pid)
    if started is None:
        return None
    return started <= (registered_ts or 0) + 1
