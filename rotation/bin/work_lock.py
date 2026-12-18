"""The flock of rotation-state/results/, under which launch, cancel and wait read the log and record a dispatch's start
or end. A waiter says after SAY_AFTER seconds whom it waits for and gives up with exit 6 after GIVE_UP: the holder may
be in a marspot call of up to a minute for each open dispatch it stops, or stopped (SIGSTOP) for good."""
import contextlib
import fcntl
import os
import sys
import time

SAY_AFTER = 10  # seconds
GIVE_UP = 300   # seconds
HOLDER = ".lock-holder"


def holder(results):
    try:
        with open(os.path.join(results, HOLDER), encoding="utf-8", errors="replace") as f:
            return f.read().strip() or "a process that did not say"
    except OSError:
        return "a process that did not say"


@contextlib.contextmanager
def locked(state_dir):
    results = os.path.join(state_dir, "results")
    os.makedirs(results, exist_ok=True)
    fd = os.open(results, os.O_RDONLY)
    try:
        began, said = time.monotonic(), False
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                waited = time.monotonic() - began
                if waited >= GIVE_UP:
                    print(f"rotation: gave up after {GIVE_UP} s on the lock of {results}, held by {holder(results)}; "
                          "nothing was recorded: run the same command again", file=sys.stderr)
                    sys.exit(6)
                if waited >= SAY_AFTER and not said:
                    said = True
                    print(f"rotation: waiting for the lock of {results}, held by {holder(results)}", file=sys.stderr,
                          flush=True)
                time.sleep(0.2)
        try:  # only says whom a waiter waits for
            with open(os.path.join(results, HOLDER), "w", encoding="utf-8") as f:
                f.write(f"pid {os.getpid()} ({os.path.basename(sys.argv[0])})\n")
        except OSError:
            pass
        yield
    finally:
        os.close(fd)
