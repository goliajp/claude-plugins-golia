"""Run the manager identity matrix in an isolated project with real kernel entry points."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


BIN = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(BIN))
from manager_auth import DECISIONS, TAKEOVER_REASON
from manager_permit import digest

CLAUDE = "fixture-claude"
CODEX = "674f7aac-31f1-4871-a037-6009c4567237"
CHILD = "fd86c87b-a0aa-49eb-be09-33f3d6afe66b"
OTHER = "6b762570-b29e-46a1-96e7-821e686a221c"


class Fixture:
    def __init__(self, root):
        self.root = root
        self.repo = root / "project with space"
        self.repo.mkdir()
        self.state = root / "receipt state"
        self.codex_home = root / "codex"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith((
            "HARDEV_", "AUTORUN_", "ROTATION_", "CLAUDE_CODE_", "CODEX_", "GIT_",
        ))}
        self.env.update(PATH=f"{BIN}:{self.env['PATH']}", HOME=str(root),
                        XDG_STATE_HOME=str(self.state), CODEX_HOME=str(self.codex_home),
                        GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.com",
                        GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.com")
        self.run("git", "init", "-q")
        self.run("git", "commit", "-q", "--allow-empty", "-m", "fixture")
        self.run("hardev", "init")
        self.log = self.repo / ".claude/rotation-state/events.jsonl"
        self.conf = self.repo / ".claude/rotation/rotation.conf"
        self.base_conf = self.conf.read_text()
        self.claude = dict(CLAUDE_CODE_SESSION_ID=CLAUDE)
        self.codex = dict(CODEX_THREAD_ID=CODEX)

    def run(self, *command, rc=0, identity=None, cwd=None, input=None):
        result = subprocess.run(command, text=True, input=input, capture_output=True,
                                cwd=cwd or self.repo, env={**self.env, **(identity or {})}, timeout=20)
        if rc is not None:
            assert result.returncode == rc, (command, rc, result)
        return result

    def call(self, *args, **kwargs):
        return self.run("hardev", *args, **kwargs)

    def hook(self, args, *, raw=None, cwd=None, session=CLAUDE, subagent=False, use_id="tool-test",
             event="PreToolUse"):
        invocation = raw if raw is not None else shlex.join(("hardev", *args))
        payload = {"hook_event_name": event, "tool_name": "Bash",
                   "tool_input": {"command": invocation}, "session_id": session,
                   "cwd": str(cwd or self.repo), "tool_use_id": use_id}
        if subagent:
            payload["agent_id"] = "fixture-child"
        result = self.run(BIN / "manager_permit_hook.sh", input=json.dumps(payload))
        assert result.stdout == result.stderr == "", result

    def row(self):
        return json.loads(self.log.read_text().splitlines()[-1])

    def mode(self, mode):
        settings = f"ROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE={mode}\n" if mode else ""
        self.conf.write_text(self.base_conf + "\n" + settings)

    def receipt(self, args):
        return (self.state / "rotation-kernel" / "permits" / CLAUDE
                / digest(args, self.repo))

    def rollout(self, identity, **details):
        directory = self.codex_home / "sessions/2026/12/16"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / f"rollout-2026-12-16T00-00-00-{identity}.jsonl").write_text(json.dumps(
            {"type": "session_meta", "payload": {"id": identity, **details}}) + "\n")


def permits(f):
    opts = ("manager", "start")
    f.mode("enforce")
    f.hook(opts, subagent=True)
    before = f.log.read_bytes() if f.log.exists() else b""
    assert "no permit" in f.call(*opts, rc=2, identity=f.claude).stderr
    assert f.log.read_bytes() == before
    f.hook(opts, use_id="tool-T1-top")
    receipt = f.receipt(opts)
    assert receipt.stat().st_mode & 0o777 == 0o600
    assert receipt.parent.stat().st_mode & 0o777 == 0o700
    f.call(*opts, identity=f.claude)
    assert f.row()["managerProof"] == {"kind": "claude-permit", "toolUseId": "tool-T1-top"}
    assert f.row()["managerStart"] == f.row()["id"]
    check = ("manager", "check")
    f.hook(check)
    snapshot = f.log.read_bytes()
    child = {**f.claude, "CLAUDE_CODE_AGENT_ID": "fixture-child"}
    assert "carrying CLAUDE_CODE_AGENT_ID" in f.call(*check, rc=2, identity=child).stderr
    assert f.receipt(check).is_file() and f.log.read_bytes() == snapshot
    with ThreadPoolExecutor(max_workers=10) as pool:
        results = list(pool.map(lambda _: f.call(*check, rc=None, identity=f.claude), range(20)))
    assert sorted(res.returncode for res in results) == [0] + [2] * 19, results
    assert next(res.stdout for res in results if res.returncode == 0) == f"MANAGER OK claude {CLAUDE}\n"
    assert f.log.read_bytes() == snapshot
    f.hook(check)
    expired = f.receipt(check)
    stale = json.loads(expired.read_text())
    expired.write_text(json.dumps(dict(stale, at=stale["at"] - 121)))
    f.call(*check, rc=2, identity=f.claude)
    f.hook(check)
    f.call(*check, rc=2, identity={"CLAUDE_CODE_SESSION_ID": "other"})
    f.call(*check, rc=2, cwd=f.root, identity={**f.claude, "ROTATION_PROJECT_DIR": str(f.repo)})
    for raw in ("hardev manager $V", "hardev manager check; true", "eval 'hardev manager check'",
                "git commit -m 'fix: bundle close keeps the reading'", "cargo test bundle close",
                "echo 'hardev bundle open b'", 'hardev manager stop "$HOME"', "bash x.sh",
                "make manager-check", "python3 -c 'import subprocess'"):
        f.hook((), raw=raw)
    stop = ("manager", "stop", "$literal\n理由")
    assert not f.receipt(stop).exists()
    f.hook(stop)
    assert f.receipt(stop).is_file()
    assert "single-quote literal arguments" in f.call("manager", "stop", "$HOME", rc=2, identity=f.claude).stderr
    f.call("manager", "stop", "$different", rc=2, identity=f.claude)
    assert f.log.read_bytes() == snapshot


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


def decisions(f):
    desired = {
        "bundle.open", "bundle.accept", "bundle.revise", "bundle.park", "bundle.close",
        "rplan.accept", "rplan.start", "rplan.revise", "plan.revise", "round.unbundled", "round.attributed",
        "step.ruling", "lane.accepted", "manager.start", "manager.verify", "manager.spawn", "manager.resume",
        "manager.stop",
    }
    assert DECISIONS == desired
    snapshot = f.log.read_bytes()
    for kind in sorted(desired):
        out = f.run("python3", "-B", BIN / "event_json.py", "kind=" + kind, rc=2,
                    identity={**f.claude, "AUTORUN_APPEND_TO": str(f.log), "ROTATION_BUNDLE_MODE": "enforce"})
        assert "hardev command directly" in out.stderr, (kind, out)
    f.run("bash", BIN / "manager_log.sh", "stop", rc=2, identity=f.claude)
    f.call("event", "add", "manager.stop", f"managerSession={CLAUDE}", rc=2, identity=f.claude)
    f.call("event", "add", "manager.stop", f"managerSession={CLAUDE}", "managerProof=raw:{}", rc=2)
    assert f.log.read_bytes() == snapshot
    page = f.repo / ".claude/bundles/main/fixture/bundle.md"
    page.parent.mkdir(parents=True)
    page.write_text("goal: Fixture\nkind: goal\npredicate: echo done\nexpect: done\nbaseline: pending\nrounds: 1\n")
    open_args = ("bundle", "open", "fixture")
    f.call(*open_args, rc=2, identity=f.claude)
    f.hook(open_args)
    f.call(*open_args, identity=f.claude)
    rows = [json.loads(line) for line in f.log.read_text().splitlines()]
    assert [row["kind"] for row in rows[-2:]] == ["bundle.open", "bundle.accept"]
    assert rows[-2]["managerProof"] == rows[-1]["managerProof"]
    plan = page.with_name("r1.plan.md")
    bind = ("round", "bind", "fixture")
    plan.write_text("# Not a round plan\n")
    f.hook(bind)
    f.call(*bind, rc=1, identity=f.claude)
    assert f.receipt(bind).is_file()
    plan.write_text("# Round 1\n- goal: Fixture\n- expect: done\n- budget: 1 round\n"
                    "## step tool\n- intent: Check\n- claim: test/\n- accept: `echo done`\n"
                    "- expect: done\n- baseline: pending\n")
    f.call(*bind, identity=f.claude)
    assert f.row()["kind"] == "rplan.start" and f.row()["managerProof"]["kind"] == "claude-permit"
    f.call("bundle", "check", "fixture", identity={"CODEX_THREAD_ID": CHILD})
    auto = f.row()
    assert auto["kind"] == "bundle.close" and auto["bundle"]["auto"] is True and "managerProof" not in auto


def takeover(f):
    f.rollout(CODEX, source="exec")
    f.rollout(CHILD, source={"subagent": {"thread_spawn": {"parent_thread_id": CODEX}}})
    assert "takeover" in f.call("manager", "start", rc=2, identity=f.codex).stderr
    assert "child thread" in f.call("manager", "start", "--takeover", "replacement",
                                   rc=2, identity={"CODEX_THREAD_ID": CHILD}).stderr
    before = next(row["id"] for row in map(json.loads, f.log.read_text().splitlines())
                  if row["kind"] == "manager.start")
    f.call("manager", "start", "--takeover", "quota", identity=f.codex)
    row = f.row()
    assert row["manager"]["replaces"] == before and row["manager"]["reason"] == "quota"
    assert row["manager"]["threadKind"] == "root" and row["managerProof"]["kind"] == "codex-thread"
    f.hook(("manager", "verify", "1=pass"))
    old_manager = f.call("manager", "verify", "1=pass", rc=2, identity=f.claude)
    assert f"since {row['at']}" in old_manager.stderr and f"--takeover '{TAKEOVER_REASON}'" in old_manager.stderr
    snapshot = f.log.read_bytes()
    for reason in ("", "reason", "Reason", "'<REASON>'", '"reason"', TAKEOVER_REASON,
                   "< Why  You Are Taking Over >"):
        assert "needs a reason" in f.call("manager", "start", "--takeover", reason, rc=2, identity=f.claude).stderr
    assert f.log.read_bytes() == snapshot
    ambiguous = {**f.claude, **f.codex}
    f.call("manager", "verify", "1=pass", rc=2, identity=ambiguous)
    f.call("manager", "verify", "1=pass", identity={**ambiguous, "ROTATION_AGENT_FAMILY": "codex"})
    inherited = {**ambiguous, "ROTATION_AGENT_FAMILY": "codex", "ROTATION_AGENT_ID": OTHER}
    snapshot = f.log.read_bytes()
    for command in (("manager", "verify", "1=pass"), ("manager", "start", "--takeover", "invalid")):
        assert "carrying ROTATION_AGENT_ID" in f.call(*command, rc=2, identity=inherited).stderr
    assert f.log.read_bytes() == snapshot
    f.call("agent", "start", "reserved", "research", "opus",
           identity={"ROTATION_AGENT_ID": OTHER, **f.codex})
    f.call("manager", "start", "--takeover", "reserved", rc=2, identity={"CODEX_THREAD_ID": OTHER})
    f.call("manager", "spawn", "rotation-agent", identity=f.codex)
    f.call("manager", "check", identity=f.codex)
    restore = ("manager", "start", "--takeover", "resume")
    f.hook(restore)
    f.call(*restore, identity=f.claude)
    assert f.row()["manager"]["replaces"] == row["id"]
    f.call("manager", "check", rc=2, identity=f.codex)


def compatibility(f):
    check = ("manager", "check")
    pin = f.root / "pinned kernel"
    shutil.copytree(BIN.parent, pin)
    (f.repo / ".claude/rotation/kernel.path").write_text(str(pin) + "\n")
    link = f.root / "linked project"
    link.symlink_to(f.repo, target_is_directory=True)
    f.hook(check, cwd=link)
    assert f.call(*check, cwd=link, identity=f.claude).stdout == f"MANAGER OK claude {CLAUDE}\n"
    out = f.call("watch", "--once", rc=20, identity=f.codex)
    assert f"MANAGER-CHANGED session={CLAUDE}" in out.stdout
    f.mode("observe")
    watch = ("watch", "--once", "--stale", "99999999")
    out = f.call(*watch, identity=f.codex)
    assert "MANAGER OBSERVE: MANAGER-CHANGED" in out.stderr and out.stdout.startswith("OK ")
    replacement = {"CLAUDE_CODE_SESSION_ID": "new-manager"}
    f.call("manager", "start", identity=replacement)
    assert "MANAGER OBSERVE: MANAGER-CHANGED" in f.call(*watch, identity=replacement).stderr
    with subprocess.Popen(["hardev", "watch", "--interval", "1", "--stale", "99999999"], cwd=f.repo,
                          env={**f.env, **replacement}, text=True, stderr=subprocess.PIPE,
                          stdout=subprocess.DEVNULL, start_new_session=True) as loop:
        try:
            loop.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(loop.pid, signal.SIGTERM)
            _, warnings = loop.communicate(timeout=5)
        else:
            raise AssertionError("observe watchdog exited before the timeout")
    assert warnings.count("MANAGER OBSERVE: MANAGER-CHANGED") == 1, warnings
    out = f.call("manager", "verify", "2=pass", identity=f.claude)
    assert "MANAGER OBSERVE" in out.stderr and f.row()["managerProof"] is None, (out, f.row())
    f.mode("")
    f.run("bash", BIN / "manager_log.sh", "stop", identity=f.claude)
    assert not ({"managerProof", "managerStart", "managerProofProblem"} & f.row().keys())
    f.mode("enforce")
    unknown = {"CODEX_THREAD_ID": "missing-rollout"}
    out = f.call("manager", "start", "--takeover", "upgrade", identity=unknown)
    assert "thread kind is unknown" in out.stderr
    assert f.row()["manager"]["threadKind"] == "unknown" and f.row()["manager"]["warning"]


def concurrent_takeovers(f):
    start = ("manager", "start", "--takeover")
    identities = ("concurrent-one", "concurrent-two")
    previous = f.row()["id"]
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda name: f.call(*start, name, identity={"CODEX_THREAD_ID": name}), identities))
    assert all("thread kind is unknown" in result.stderr for result in results)
    first, second = [json.loads(line) for line in f.log.read_text().splitlines()[-2:]]
    assert first["manager"]["replaces"] == previous
    assert second["manager"]["replaces"] == first["id"]
    assert {first["manager"]["reason"], second["manager"]["reason"]} == set(identities)
    old = {"CODEX_THREAD_ID": first["manager"]["reason"]}
    active = {"CODEX_THREAD_ID": second["manager"]["reason"]}
    f.call("manager", "check", rc=2, identity=old)
    f.call("manager", "stop", identity=active)
    assert f.row()["kind"] == "manager.stop" and f.row()["managerStart"] == second["id"]
    f.call("manager", "check", rc=2, identity=active)
    f.call("manager", "start", identity=old)
    assert (f.row()["managerSession"], f.row()["kind"]) == ("codex:" + old["CODEX_THREAD_ID"], "manager.start")


with tempfile.TemporaryDirectory(prefix="hardev-manager-", dir="/tmp") as temp:
    fixture = Fixture(Path(temp))
    for group in (permits, receipt_lifecycle, cleanup_receipts, decisions, takeover, compatibility, concurrent_takeovers):
        group(fixture)
        print(f"manager identity: {group.__name__} passed")
