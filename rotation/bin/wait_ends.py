"""What ends a `hardev agent wait` besides its helper: the end somebody else put on record, and the end of the process
that started the wait."""
import json
import os
import signal

from helper_lib import outcome
from proc_lib import starters


class OwnEvents:
    """the events that name one dispatch, read on from where the last look stopped: a log has tens of megabytes"""

    def __init__(self, log, ident):
        self.log, self.ident = log, ident
        self.at, self.file, self.events = 0, None, []

    def read(self):
        try:
            with open(self.log, "rb") as f:
                now = os.fstat(f.fileno())
                if now.st_ino != self.file or now.st_size < self.at:
                    self.at, self.file, self.events = 0, now.st_ino, []
                f.seek(self.at)
                new = f.read()
        except OSError:
            return self.events
        whole = new[:new.rfind(b"\n") + 1]  # a line still being written is read with the next look
        self.at += len(whole)
        for raw in whole.split(b"\n"):
            if self.ident.encode() in raw:
                try:
                    self.events.append(json.loads(raw))
                except ValueError:
                    pass
        return self.events

    def ended(self):
        return outcome(self.read(), self.ident) is not None


class Caller:
    """the process that started this wait and those above it up to the Claude or Codex session; without such a session
    only the first. Nothing is watched when that one was gone before the wait came up: under pid 1 it cannot be told
    from a wait that pid 1 started"""

    def __init__(self):
        self.parent, self.pids = os.getppid(), starters()
        signal.signal(signal.SIGHUP, signal.SIG_IGN)  # a closed terminal is a caller gone: `gone` sees it

    def gone(self):
        return bool(self.pids) and (os.getppid() != self.parent or not all(map(alive, self.pids)))


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True
