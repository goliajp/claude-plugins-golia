"""Release a real second stop after the first check's append lock has been released."""

import fcntl
import json
from pathlib import Path
import sys
import time


kernel, log, origin, release, barrier = sys.argv[1:]
sys.dont_write_bytecode = True
sys.path.insert(0, kernel)
from review_accounting import Reviews  # noqa: E402


def checks(rows):
    return [row for row in rows if row.get("check", {}).get("dispatch") == "shared-call"]


with Path(log).open("r+") as handle:
    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    primary = [json.loads(line) for line in handle]
    fcntl.flock(handle, fcntl.LOCK_UN)
    confirmed = checks(primary)
    if len(confirmed) != 1 or confirmed[0]["kind"] != "agent.verified" or confirmed[0]["check"]["agentId"] != "primary":
        sys.exit(0)
    effective, = Reviews(primary, origin).effective
    assert effective["review"]["dispatch"] == "shared-call"
    Path(release).touch()
    until = time.monotonic() + 15
    while time.monotonic() < until:
        fcntl.flock(handle, fcntl.LOCK_SH)
        handle.seek(0)
        observed = checks(json.loads(line) for line in handle)
        fcntl.flock(handle, fcntl.LOCK_UN)
        if len(observed) == 2:
            Path(barrier).write_text(json.dumps({"checks": [row["id"] for row in observed], "result": effective["id"]}))
            break
        time.sleep(0.02)
