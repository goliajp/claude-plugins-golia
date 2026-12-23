"""Whether a job's terminal line is in its log.

A local log may be appended to by several runs of one job, and the line of an earlier run says nothing about the one
running now. So event.sh writes into a remote.start where that run begins (`remote.logFrom`: bytes, mtime in ns, and
the sha256 of the last bytes before it) when an earlier run of the same log has ended, and the marker is looked for
from there on. A log on another host is read by the project's grep command, which takes no position.
"""
import hashlib
import io
import os
import re
import subprocess

TAIL = 4096


def remote_target(root, log, host):
    """(host, path) of a recorded log: `host:path` with no host recorded is a log on that host, unless a local file
    of that name exists (a relative local log may hold a colon)"""
    scp = re.fullmatch(r'([A-Za-z0-9._@-]+):(.+)', log or '') if not host else None
    if scp and not os.path.exists(os.path.join(root, log)):
        return scp.group(1), scp.group(2)
    return host or None, log


def job_target(root, job):
    """(host, path) of the log a remote record names, the same for every way to write it"""
    host, log = remote_target(root, job.get('log'), job.get('host'))
    return host, log if host else os.path.normpath(os.path.join(root, log or ''))


def _job(e):
    job = e.get('gate') if e.get('kind') == 'gate.end' else e.get('remote')
    return job if isinstance(job, dict) else {}


def _tail(f, end):
    f.seek(max(0, end - TAIL))
    return hashlib.sha256(f.read(min(end, TAIL))).hexdigest()


def run_start(root, events, job):
    """remote.logFrom for the remote.start of `job` about to be recorded: where its local log ends now when an
    earlier run of that log has ended or was given up; the open run's own when it is registered again; None for a log's
    first run"""
    target = job_target(root, job)
    if target[0] or not job.get('log'):
        return None
    last, ended = None, False
    for e in events:
        k, r = e.get('kind'), _job(e)
        if k == 'remote.start' and r.get('log') and job_target(root, r) == target:
            last, ended = r, False
        elif last and k in ('remote.end', 'gate.end', 'remote.abandon'):
            if job_target(root, r) == target if r.get('log') else (r.get('kind'), r.get('sha')) == (last.get('kind'), last.get('sha')):
                ended = True
    if last and not ended:
        return last.get('logFrom')
    if not last or not os.path.isfile(target[1]):
        return None
    with open(target[1], 'rb') as f:
        st = os.fstat(f.fileno())
        return {'bytes': st.st_size, 'mtime': st.st_mtime_ns, 'tail': _tail(f, st.st_size)} if st.st_size else None


def last_start(root, events, job):
    """the remote.logFrom of the last remote.start of the log `job` names, or None"""
    target = job_target(root, job)
    for e in reversed(events):
        if e.get('kind') == 'remote.start' and _job(e).get('log') and job_target(root, _job(e)) == target:
            return _job(e).get('logFrom')
    return None


def _begin(f, since):
    """the byte the run begins at: `since`, or 0 when the log was written anew instead of appended to"""
    st = os.fstat(f.fileno())
    end = since['bytes']
    if st.st_size < end or (st.st_size == end and st.st_mtime_ns != since['mtime']) or _tail(f, end) != since['tail']:
        return 0
    return end


def marker_seen(root, grep_cmd, log, marker, host, since=None):
    """True / False / None (no probe configured, nothing to look for, or the probe itself failed); a job without
    a host is local, and its log is read here (no log file yet = not seen). a relative local log is the project
    root's, not the working directory's: the watchdog runs wherever the manager started it"""
    if not log or not marker:
        return None
    host, log = remote_target(root, log, host)
    if not host:
        try:
            with open(os.path.join(root, log), 'rb') as f:
                f.seek(_begin(f, since) if since else 0)
                return any(re.search(marker, line) for line in io.TextIOWrapper(f, errors='replace'))
        except OSError:
            return False
    if not grep_cmd:
        return None
    try:
        r = subprocess.run(['bash', '-c', grep_cmd + ' "$@"', 'remote-grep', log, marker, host or ''],
                           capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return None
    return True if r.returncode == 0 else False if r.returncode == 1 else None
