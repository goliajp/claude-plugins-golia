"""A throwaway project with hand-written events, a stand-in marspot and a pinned clock, for the cases of `hardev next`
and `hardev watch`."""
import concurrent.futures
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
HARDEV = str(ROOT / "bin/hardev")
SESSION = "11111111-aaaa-4bbb-8ccc-000000000001"
OTHER = "11111111-aaaa-4bbb-8ccc-000000000002"
HANDOFF_TEXT = "PUSH TO ORIGIN NOW"


class Lab:
    def __init__(self, name="proj"):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = pathlib.Path(self.temp.name).resolve()
        self.t0 = self.now = int(time.time())
        self.project, self.standin, self.home = self.dir / name, self.dir / "standin", self.dir / "home"
        for d in (self.project, self.standin, self.home / ".config/rotation", self.dir / "cfg/sessions"):
            d.mkdir(parents=True)
        (self.home / ".config/rotation/worker-backend").write_text(
            f"printf 'helper\\t%s\\n' '{ROOT}/tests/fixtures/watch-marspot-peer'\n")
        for t in ("tiers.tsv", "tasks.tsv"):
            (self.home / ".config/rotation" / t).write_text((ROOT / t).read_text())
        self.git("init", "-q", "-b", "develop")
        (self.project / ".gitignore").write_text(".claude/\n")
        self.git("add", "-A")
        self.commit("first", self.t0 - 90000)
        self.wire("")
        self.live = []
        self.helpers, self.panes, self.words = [], [], {"proj#1": "idle"}

    def close(self):
        for p in self.live:
            p.kill()
            p.wait()
        self.temp.cleanup()

    def git(self, *args, at=None):
        env = {**os.environ, "HOME": str(self.home)}
        if at:
            env["GIT_COMMITTER_DATE"] = f"{at} +0000"
        subprocess.run(["git", "-C", str(self.project), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True, env=env, stdout=subprocess.DEVNULL)

    def commit(self, text, at=None):
        self.git("commit", "-q", "--allow-empty", "-m", text, at=at or self.now)

    def wire(self, lane, conf=""):
        base = self.project / ".claude"
        d = base / "rotation-lanes" / lane if lane else base / "rotation"
        d.mkdir(parents=True)
        (d / "rotation.conf").write_text("ROTATION_CONF_KERNEL=1\n" + conf)
        (d / "handoff.md").write_text(HANDOFF_TEXT)
        state = self.state_dir(lane)
        state.mkdir(parents=True, exist_ok=True)
        (state / "rotations.jsonl").write_text(json.dumps({"rotationId": "r-1", "ts": self.t0 - 80000, "project": self.project.name,
                                                           "trigger": "self", "prevHead": None}) + "\n")
        (state / "events.jsonl").write_text("")

    def state_dir(self, lane=""):
        base = self.project / ".claude/rotation-state"
        return base / "lanes" / lane if lane else base

    def ev(self, ago, kind, lane="", **body):
        ts = self.now - ago
        with open(self.state_dir(lane) / "events.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts)), "ts": ts, "id": f"{ts}-{kind}", "kind": kind, "rotationId": "r-1", **body}) + "\n")

    def executor(self, ago, name="ex", lane="", **more):
        self.ev(ago, "agent.start", lane, agent={"name": name, "role": "rotation", "model": "m", "id": "a" + name}, managerSession=SESSION, **more)

    def executor_end(self, ago, name="ex", lane=""):
        self.ev(ago, "agent.end", lane, agent={"name": name, "role": "rotation", "model": "m", "id": "a" + name, "status": "ok"})

    def helper(self, name, label="proj-hardev-manager", idle=0, launched=7200, **more):
        row = {"name": name, "id": int(name.split("#")[1]), "label": label, "parent": "proj#1", "agent": "claude", "state": "running", "task": "t",
               "liveness": "idle", "agent_alive": True, "thread_id": None, "transcript_written_ms": (self.now - idle) * 1000,
               "launched": {"at_ms": (self.now - launched) * 1000}, **more}
        self.helpers.append(row)
        return row

    def session(self, ident, started, status="idle", cwd=None, codex=False, since=None, name="a title"):
        """a registry entry of a process that runs: this test starts it"""
        p = subprocess.Popen(["sleep", "600"])
        self.live.append(p)
        entry = {"pid": p.pid, "sessionId": ident, "cwd": str(cwd or self.project), "startedAt": started * 1000, "version": "2.1.357", "name": name, "status": status,
                 "statusUpdatedAt": (since or started) * 1000, **({"marspotAgent": "codex"} if codex else {})}
        (self.dir / f"cfg/sessions/{p.pid}.json").write_text(json.dumps(entry))
        return p

    def env(self, **more):
        for name, value in (("helpers.json", self.helpers), ("panes.json", self.panes or [{"name": n} for n in self.words]), ("words", self.words)):
            (self.standin / name).write_text(json.dumps(value))
        keep = {k: v for k, v in os.environ.items() if not k.startswith(("ROTATION_", "HARDEV_", "CLAUDE", "CODEX"))}
        return {**keep, "HOME": str(self.home), "STANDIN": str(self.standin), "ROTATION_NOW": str(self.now), "ROTATION_WATCH_DIR": str(self.dir / "watch"),
                "ROTATION_CLAUDE_CONFIG_DIRS": str(self.dir / "cfg"), **more}

    def hardev(self, *args, lane="", cwd=None, **env):
        return subprocess.run([HARDEV, "--project", str(self.project), *(["--lane", lane] if lane else []), *args], env=self.env(**env),
                              cwd=cwd or self.dir, capture_output=True, text=True)

    def next(self, *args, lane="", owner="proj#1", **env):
        done = self.hardev("next", "--json", *(["--owner", owner] if owner else []), *args, lane=lane, **env)
        assert done.returncode == 0, done.stderr
        return json.loads(done.stdout)

    # ── the watch ──
    def mode(self, mode):
        (self.standin / "mode").write_text(json.dumps(mode))

    def watch(self, *args, lane=""):
        done = self.hardev("watch", *args, lane=lane)
        assert done.returncode == 0, done.stderr
        return done.stdout

    def tick(self, seconds=0, *args, code=0):
        """moves the clock, runs one pass and returns the messages it sent"""
        self.now += seconds
        before = len(self.sends())
        done = self.hardev("watch", "pass", *args)
        assert done.returncode == code and "Traceback" not in done.stderr, done.stdout + done.stderr
        return self.sends()[before:]

    def sends(self):
        p = self.standin / "sends.jsonl"
        return [json.loads(l) for l in p.read_text().splitlines()] if p.exists() else []

    def log(self):
        p = self.dir / "watch/log.jsonl"
        return [json.loads(l) for l in p.read_text().splitlines()] if p.exists() else []


def attempt(case):
    lab = Lab()
    try:
        case(lab)
        return f"ok   {case.__name__}"
    except Exception as e:  # noqa: BLE001
        return f"FAIL {case.__name__}: {type(e).__name__} {str(e)[:900]}"
    finally:
        lab.close()


def run(cases):
    """runs every case in a lab of its own, a few at a time; one line each"""
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        lines = list(pool.map(attempt, cases))
    failed = sum(line.startswith("FAIL") for line in lines)
    print("\n".join([*lines, f"{len(cases) - failed} passed, {failed} failed"]))
    sys.exit(1 if failed or not cases else 0)
