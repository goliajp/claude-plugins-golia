#!/usr/bin/env python3
"""The commands the recovery page offers on a remote job's `collect:` lines. `kernel` is the directory the caller
names the kernel's scripts by (its own path as invoked, not this module's resolved one).

  ROTATION_REMOTE_COLLECT_CMD  `<cmd> <kind> <sha> <log> <host> <rotationId>` prints the commands that take a
                               finished job's results, one per line
  ROTATION_GATE_COLLECT_PARSE_CMD  registered: a gate job started through the kernel wrapper (its remote.start
                               has a run token and remote.wrapped) gets `adapter_run.sh gate --collect <sha>` first
"""
if __name__ == '__main__':
    # before the imports and the environment they read
    import sys
    sys.dont_write_bytecode = True
    from cli_help import show_help
    show_help(__doc__)

import os
import shlex
import subprocess

COLLECT_CMD = os.environ.get('ROTATION_REMOTE_COLLECT_CMD', '')
GATE_PARSE_CMD = os.environ.get('ROTATION_GATE_COLLECT_PARSE_CMD', '')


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
    if gate_collectable(job):
        out.insert(0, gate_collect_line(kernel, job['sha']))
    return out


def gate_collectable(job):
    """a gate job `gate --collect` may take: the parse command registered, the job started by the kernel wrapper in a
    run with a token"""
    return bool(job['kind'] == 'gate' and job['host'] and job['sha'] and GATE_PARSE_CMD and job.get('run') and job.get('wrapped') is True)
