"""Exercise receipt lifetime and concurrency through the installed hook and kernel."""

from concurrent.futures import ThreadPoolExecutor
import errno
import fcntl
import json
import os
from pathlib import Path
import time


def receipt_lifecycle(f):
    decision = ("manager", "verify", "1=pass")
    control = ("status",)
    snapshot = f.log.read_bytes()
    f.hook(decision, use_id="manager-pending")
    f.hook(control, use_id="manager-control")
    f.hook(decision, subagent=True, use_id=None)
    assert not f.receipt(decision).exists() and f.receipt(control).is_file()
    assert "no permit" in f.call(*decision, identity=f.claude, rc=2).stderr
    assert f.log.read_bytes() == snapshot
    f.hook(decision, use_id="manager-older")
    f.hook(decision, use_id="manager-newer")
    f.hook(decision, event="PostToolUseFailure", use_id="manager-older")
    assert f.receipt(decision).is_file()
    f.call(*decision, identity=f.claude)
    assert f.row()["managerProof"]["toolUseId"] == "manager-newer"
    for event in ("PostToolUse", "PostToolUseFailure"):
        f.hook(control, use_id=event)
        f.hook(control, event=event, use_id=event, session="other", cwd=f.root)
        assert f.receipt(control).is_file()
        f.hook(control, event=event, use_id=event, cwd=f.root)
        assert not f.receipt(control).exists()


def cleanup_receipts(f):
    argv = ("status",)
    f.hook(argv, session="ended")
    f.hook(argv, session="live")
    root = f.receipt(argv).parent.parent
    ended = root / "ended"
    old = time.time() - 121
    os.utime(next(ended.iterdir()), (old, old))
    os.utime(ended, (old, old))
    f.hook(argv)
    assert not ended.exists()
    assert f.receipt(argv).is_file() and len(list((root / "live").iterdir())) == 1
    for name in ("expired-first", "expired-second"):
        (root / name).mkdir()
    blocked, removable = [path for path in root.iterdir() if path.name.startswith("expired-")]
    obstacle = blocked / ("a" * 64)
    obstacle.mkdir()
    os.utime(obstacle, (old, old))
    stale_receipt = removable / ("b" * 64)
    stale_receipt.write_text("{}")
    for path in (blocked, stale_receipt, removable):
        os.utime(path, (old, old))
    f.hook(("help",))
    assert f.receipt(("help",)).is_file() and obstacle.is_dir()
    assert not removable.exists()


def revocation_and_errors(f):
    decision = ("manager", "verify", "1=pass")
    assert "CLAUDE_CODE_AGENT_ID" not in f.env and "CLAUDE_CODE_AGENT_ID" not in f.claude
    with ThreadPoolExecutor(max_workers=3) as pool:
        for _ in range(6):
            f.hook(decision)
            before = f.log.read_bytes()
            revoked = pool.submit(f.hook, decision, subagent=True)
            calls = [pool.submit(f.call, *decision, rc=None, identity=f.claude) for _ in range(2)]
            revoked.result()
            codes = sorted(call.result().returncode for call in calls)
            assert codes in ([0, 2], [2, 2]), codes
            after = f.log.read_bytes()
            assert after.startswith(before) and len(after[len(before):].splitlines()) == codes.count(0)

    receipt = f.receipt(decision)
    guard_path = receipt.parent.parent / ".issue.lock"
    f.hook(decision)
    with guard_path.open() as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        f.hook(decision, subagent=True)
        assert not receipt.exists()

    receipt.mkdir()
    try:
        receipt.unlink()
    except OSError as error:
        f.hook(decision, subagent=True, error=f"rotation: receipt removal failed ({errno.errorcode[error.errno]})\n")
    assert receipt.is_dir()
    receipt.rmdir()

    f.hook(decision, use_id="missing-lock")
    guard_path.unlink()
    f.hook(decision, event="PostToolUse", use_id="missing-lock",
           error="rotation: receipt removal failed (ENOENT)\n")
    assert receipt.is_file() and not guard_path.exists()

    f.hook(decision, use_id="busy-lock")
    with guard_path.open() as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        f.hook(decision, event="PostToolUseFailure", use_id="busy-lock",
               error=f"rotation: receipt removal failed ({errno.errorcode[errno.EWOULDBLOCK]})\n")
        assert receipt.is_file()
    f.hook(decision, event="PostToolUseFailure", use_id="busy-lock")
    assert not receipt.exists()

    if os.geteuid() != 0:
        f.hook(decision, use_id="read-only-directory")
        receipt.parent.chmod(0o500)
        try:
            f.hook(decision, event="PostToolUseFailure", use_id="read-only-directory",
                   error="rotation: receipt removal failed (EACCES)\n")
            assert receipt.is_file()
        finally:
            receipt.parent.chmod(0o700)
        f.hook(decision, event="PostToolUseFailure", use_id="read-only-directory")
        assert not receipt.exists()


def completion_races(f):
    check = ("manager", "check")
    with ThreadPoolExecutor(max_workers=2) as pool:
        for _ in range(12):
            f.hook(check, use_id="older")
            completion = pool.submit(f.hook, check, event="PostToolUse", use_id="older")
            reissue = pool.submit(f.hook, check, use_id="newer")
            completion.result()
            reissue.result()
            assert json.loads(f.receipt(check).read_text())["toolUseId"] == "newer"
            f.call(*check, identity=f.claude)


def failed_issuance(f):
    decision = ("manager", "verify", "3=pass")
    receipt = f.receipt(decision)
    guard = receipt.parent.parent / ".issue.lock"
    saved = guard.with_name(".saved-lock")
    for existing in (False, True):
        if existing:
            f.hook(decision, use_id="earlier")
        guard.rename(saved)
        guard.mkdir()
        try:
            before = f.log.read_bytes()
            f.hook(decision, use_id="failed-issue")
            if existing:
                f.call(*decision, identity=f.claude)
                assert f.row()["managerProof"]["toolUseId"] == "earlier"
            else:
                assert "no permit" in f.call(*decision, rc=2, identity=f.claude).stderr
                assert f.log.read_bytes() == before
        finally:
            guard.rmdir()
            saved.rename(guard)


def indirect_expiry(f):
    check = ("manager", "check")
    receipt = f.receipt(check)
    indirect = "cd . && hardev manager check"
    before = f.log.read_bytes()
    f.hook(check)
    f.hook(check, raw=indirect, subagent=True)
    f.run("/bin/bash", "-c", indirect, identity=f.claude)
    f.hook(check)
    stale = json.loads(receipt.read_text())
    receipt.write_text(json.dumps(dict(stale, at=stale["at"] - 121)))
    f.hook(check, raw=indirect, subagent=True)
    assert "no permit" in f.run("/bin/bash", "-c", indirect, rc=2, identity=f.claude).stderr
    assert receipt.is_file() and f.log.read_bytes() == before


def receipt_hook_registration(f):
    receipt_hook = '"${CLAUDE_PLUGIN_ROOT}/bin/manager_permit_hook.sh"'
    root = f.env["PATH"].split(os.pathsep, 1)[0]
    hooks = json.loads((Path(root).parent / "hooks/hooks.json").read_text())["hooks"]
    for event in ("PreToolUse", "PostToolUse", "PostToolUseFailure"):
        matches = [hook for group in hooks[event] if group.get("matcher") == "Bash"
                   for hook in group["hooks"] if hook.get("command") == receipt_hook]
        assert len(matches) == 1 and matches[0]["type"] == "command", event
