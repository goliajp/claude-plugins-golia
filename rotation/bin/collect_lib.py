#!/usr/bin/env python3
"""The commands the recovery page offers on a remote job's `collect:` lines. `kernel` is the directory the caller
names the kernel's scripts by (its own path as invoked, not this module's resolved one).

  ROTATION_REMOTE_COLLECT_CMD  `<cmd> <kind> <sha> <log> <host> <rotationId>` prints the commands that take a
                               finished job's results, one per line
  ROTATION_GATE_COLLECT_CMD    registered: a gate job's first collect command is `adapter_run.sh gate --collect <sha>`
"""
import os
import shlex
import subprocess

COLLECT_CMD = os.environ.get('ROTATION_REMOTE_COLLECT_CMD', '')
GATE_COLLECT_CMD = os.environ.get('ROTATION_GATE_COLLECT_CMD', '')


def gate_collect_line(kernel, sha):
    return f"bash {shlex.quote(os.path.join(kernel, 'adapter_run.sh'))} gate --collect {shlex.quote(sha)}"


def collect_commands(kernel, job):
    """the commands that take a finished job's results and record its end, for a job whose marker is in its log
    and whose remote.end was never written: the project's ROTATION_REMOTE_COLLECT_CMD prints them for the kinds it
    knows where the results of are; a kind it does not know (nothing printed), or no command configured, leaves
    the one thing the kernel can offer by itself — recording the end"""
    out = []
    if COLLECT_CMD:
        try:
            r = subprocess.run(['bash', '-c', COLLECT_CMD + ' "$@"', 'remote-collect', job['kind'] or '', job['sha'] or '',
                                job['log'] or '', job['host'] or '', job['rotationId'] or ''],
                               capture_output=True, text=True, timeout=30)
            if r.returncode == 0:
                out = [l for l in r.stdout.split('\n') if l]
        except subprocess.TimeoutExpired:
            out = []
    if not out:
        host = f" remote.host={shlex.quote(job['host'])}" if job['host'] else ''
        out = [f"bash {shlex.quote(os.path.join(kernel, 'event.sh'))} remote.end remote.kind={shlex.quote(job['kind'] or '')}"
               f" remote.sha={shlex.quote(job['sha'] or '')} remote.log={shlex.quote(job['log'] or '')}{host} remote.status=ok"]
    # a gate's counts: the kernel writes its gate.end (and remote.end) from the project's own parser, first
    if gate_job(job) and job['sha'] and GATE_COLLECT_CMD:
        out.insert(0, gate_collect_line(kernel, job['sha']))
    return out


def gate_job(job):
    """a gate's job: the gate itself, or one platform of a multi-platform gate (gate-<platform>)"""
    return job['kind'] == 'gate' or (job['kind'] or '').startswith('gate-')
