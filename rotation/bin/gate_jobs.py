"""Pair runner starts and ends inside one run, in event order."""
import posixpath


def gate_kind(kind):
    return isinstance(kind, str) and (kind == 'gate' or kind.startswith('gate-'))


def log_path(path):
    return posixpath.normpath(path) if isinstance(path, str) and path else None


def matches_end(start, end):
    if any(end.get(key) is not None and end[key] != start.get(key) for key in ('kind', 'host', 'sha')):
        return False
    path = log_path(end.get('log'))
    if path:
        return log_path(start.get('log')) == path
    return bool(end.get('kind') and end.get('sha'))


def open_jobs(events):
    pending = []
    ambiguous_end = None
    for event in events:
        remote = event.get('remote')
        if not isinstance(remote, dict):
            continue
        if event.get('kind') == 'remote.start':
            pending.append(event)
        elif event.get('kind') == 'remote.end':
            matches = [i for i, start in enumerate(pending) if matches_end(start['remote'], remote)]
            if len(matches) == 1:
                pending.pop(matches[0])
            elif len(matches) > 1 and ambiguous_end is None:
                ambiguous_end = event
    return pending, ambiguous_end
