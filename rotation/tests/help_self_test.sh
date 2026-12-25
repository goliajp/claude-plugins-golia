#!/usr/bin/env bash
# --help runs nothing: every file of bin/ that can be run, every row of commands.tsv through hardev and every shim is
# called with -h and --help, first and after other arguments, in a wired project with a round in progress and a
# registered process alive, under a stand-in for the CLI process the reaper looks for. Each call exits 0, prints
# something, leaves every file of the project, of HOME and of the kernel as it was, and ends no process. Then an
# option no command knows: refused, and again nothing changed.
set -u
unset HARDEV_KERNEL HARDEV_HANDOFF_DEPTH HARDEV_DRY_RUN ROTATION_LANE ROTATION_PROJECT_DIR ROTATION_STATE_DIR
unset CLAUDE_PLUGIN_ROOT CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID HARDEV_EVENTS_LOG ROTATION_EVENTS_LOG
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/.." && pwd)"
T=$(mktemp -d /tmp/rotation-help.XXXXXXXX) || exit 1
T=$(cd "$T" && pwd -P)
trap 'rm -rf "${T:?}"' EXIT
export HOME="$T/home" PYTHONDONTWRITEBYTECODE=1
mkdir -p "$HOME" "$T/path"
. "$HERE/fixtures/worker_backend.sh"; worker_backend subagent
# a copy: a command that writes into its own kernel is seen, and does not touch this one
mkdir "$T/kernel"
for part in bin agents roles templates docs; do cp -R "$ROOT/$part" "$T/kernel/$part"; done
cp "$ROOT"/*.tsv "$T/kernel/"
rm -rf "${T:?}/kernel/bin/__pycache__"
for name in ssh marspot-peer; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/home/called"\nexit 1\n' "$name" "$T" > "$T/path/$name"
  chmod +x "$T/path/$name"
done
export PATH="$T/path:$PATH"

P="$T/project"
git init -q -b develop "$P" || exit 1
printf '.claude/\n' > "$P/.gitignore"
git -C "$P" add .gitignore
git -C "$P" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm one
(cd "$P" && bash "$T/kernel/bin/init.sh" && bash "$T/kernel/bin/init.sh" --lane shims --shims hardev) >/dev/null 2>&1 \
  || { echo "FAIL the fixture project cannot be wired"; exit 1; }
S="$P/.claude/rotation-state"
mkdir -p "$S"
printf '{"rotationId":"r-1","at":"x","ts":%s,"project":"p","trigger":"self","prevHead":"x"}\n' "$(date +%s)" > "$S/rotations.jsonl"
printf 'r-1\n' > "$P/.claude/autorun-intent"
printf '# handoff\n' > "$P/.claude/handoff.md"
# the watch list's directory, made before its commands read their arguments
"$T/kernel/bin/hardev" watch report-to nobody >/dev/null || exit 1

cat > "$T/drive.py" <<'PY'
import hashlib, json, os, signal, subprocess, sys, time

top = sys.argv[1]
bin_dir, project, home = (os.path.join(top, d) for d in ("kernel/bin", "project", "home"))
events = os.path.join(project, ".claude/rotation-state/events.jsonl")
passed = failed = 0
victims = []


def report(name, problems):
    global passed, failed
    if problems:
        failed += 1
        print(f"FAIL {name}: " + "; ".join(problems))
    else:
        passed += 1


def snapshot():
    seen = {}
    for base in (os.path.join(top, "kernel"), project, home):
        for folder, dirs, files in os.walk(base):
            for name in dirs + files:
                path = os.path.join(folder, name)
                if os.path.islink(path):
                    seen[path] = os.readlink(path)
                elif os.path.isdir(path):
                    seen[path] = "dir"
                else:
                    with open(path, "rb") as f:
                        seen[path] = (os.stat(path).st_mode, hashlib.sha256(f.read()).hexdigest())
    return seen


def start_victim():
    # its own descriptors: one that outlived a failed test would hold the caller's pipe open
    child = subprocess.Popen(["sleep", "600"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    victims.append(child)
    subprocess.run(["bash", bin_dir + "/event.sh", "process.start", f"process.pid=int:{child.pid}", "process.what=victim"],
                   cwd=project, check=True, stdout=subprocess.DEVNULL)
    return child


def call(command):
    """(exit code or None when it did not end, stdout)"""
    # called alone the reaper looks for the events beside its own kernel: point it at the round's
    env = {**os.environ, "ROTATION_STATE_DIR": os.path.dirname(events)} if {"reap", "kill_stray_shells.sh"} & {
        os.path.basename(w) for w in command} else None
    try:
        child = subprocess.Popen(command, cwd=project, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError as e:  # executable by its mode, with no line that says by what
        return e.errno, b""
    try:
        out = child.communicate(timeout=15)[0]
        return child.returncode, out
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.communicate()
        return None, b""


def check(name, command, helped):
    global victim, before
    rc, out = call(command)
    problems = []
    if rc is None:
        problems.append("did not end")
    elif helped and rc != 0:
        problems.append(f"exit {rc}")
    elif not helped and rc == 0:
        problems.append("exit 0")
    if helped and not out.strip():
        problems.append("printed nothing")
    after = snapshot()
    if after != before:
        changed = sorted(p for p in {**before, **after} if before.get(p) != after.get(p))
        problems.append("changed " + ", ".join(os.path.relpath(p, top) for p in changed[:4]))
    if victim.poll() is not None:
        problems.append("ended the registered process")
        victim = start_victim()
        after = snapshot()
    before = after
    report(name, problems)


victim = start_victim()
before = snapshot()
try:
    # the reaper does end this process when it is run: the check above can fail
    rc, _ = call(["bash", bin_dir + "/kill_stray_shells.sh"])
    time.sleep(0.2)
    report("the reaper ends the registered process", [] if victim.poll() is not None else [f"still alive, exit {rc}"])
    victim = start_victim()
    before = snapshot()

    runnable = sorted(n for n in os.listdir(bin_dir) if os.access(f"{bin_dir}/{n}", os.X_OK) and os.path.isfile(f"{bin_dir}/{n}"))
    rows = [line.split("\t") for line in open(bin_dir + "/commands.tsv", encoding="utf-8")
            if line.strip() and not line.startswith("#")]
    named = sorted({r[2] for r in rows if r[2] != "-"})
    report("every script of commands.tsv can be run", [n for n in named if n not in runnable])
    report("there is something to check", [] if len(runnable) > 50 and len(rows) > 80 else [f"{len(runnable)} {len(rows)}"])

    for name in runnable:
        path = f"{bin_dir}/{name}"
        first = {"trigger.sh": "self", "gen_agents.sh": "--check"}.get(name, "x")
        for args in (["--help"], ["-h"], [first, "--help"], [first, "y", "z", "-h"]):
            check(" ".join([name, *args]), [path, *args], True)
    for row in rows:
        words = row[:1] + [w for w in row[1:2] if w != "-"]
        for args in (["--help"], ["x", "-h"], ["--lane", "shims", "--help"], ["--", "--help"]):
            if args[0] == "--" and row[2] == "-":
                continue
            check(" ".join(["hardev", *words, *args]), [bin_dir + "/hardev", *words, *args], True)
    for noun in sorted({r[0] for r in rows}):
        check(f"hardev {noun} --help", [bin_dir + "/hardev", noun, "--help"], True)
    for folder in ("rotation", "rotation-lanes/shims"):
        for name in sorted(os.listdir(f"{project}/.claude/{folder}")):
            if name.endswith(".sh") and name not in ("lib.sh", "project.sh"):
                check(f"{folder}/{name} --help", ["bash", f"{project}/.claude/{folder}/{name}", "--help"], True)
    check("rotation/trigger.sh self --help", ["bash", f"{project}/.claude/rotation/trigger.sh", "self", "--help"], True)

    # the pinned kernel is not asked for help: an older one would run the command
    pin = f"{project}/.claude/rotation/kernel.path"
    kept = open(pin).read()
    os.makedirs(top + "/old/bin")
    with open(top + "/old/bin/hardev", "w") as f:
        f.write(f"#!/bin/sh\necho ran >> '{home}/old-kernel-ran'\n")
    os.chmod(top + "/old/bin/hardev", 0o755)
    with open(pin, "w") as f:
        f.write(top + "/old\n")
    before = snapshot()
    check("hardev trigger self --help over an older pinned kernel", [bin_dir + "/hardev", "trigger", "self", "--help"], True)
    with open(pin, "w") as f:
        f.write(kept)
    before = snapshot()

    for name in runnable:
        if name != "collect_lib.py":  # a library: running it does nothing
            check(f"{name} --no-such-option", [f"{bin_dir}/{name}", "--no-such-option"], False)
    for row in rows:
        words = row[:1] + [w for w in row[1:2] if w != "-"]
        check(" ".join(["hardev", *words, "--no-such-option"]), [bin_dir + "/hardev", *words, "--no-such-option"], False)
    for args in ("trigger.sh self --no-such-option", "check.sh r-1 --no-such-option", "step.sh list --no-such-option",
                 "step.sh next --no-such-option", "state.sh plan --no-such-option", "manager_log.sh stop --no-such-option",
                 "agent_log.sh end w worker opus --no-such-option", "bundle.sh open b --no-such-option",
                 "bundle.sh rplan accept b 1 --no-such-option", "remote_run.sh host true --no-such-option",
                 "round.sh bind --none merge --no-such-option"):
        name, *rest = args.split()
        check(args, [f"{bin_dir}/{name}", *rest], False)

    # after `--` the two words are text
    subprocess.run([bin_dir + "/step.sh", "add", "s1", "a", "step"], cwd=project, check=True, stdout=subprocess.DEVNULL)
    subprocess.run([bin_dir + "/step.sh", "start", "s1"], cwd=project, check=True, stdout=subprocess.DEVNULL)
    for name, command in (("step.sh note s1 --", [bin_dir + "/step.sh", "note", "s1", "--"]),
                          ("hardev step note s1 --", [bin_dir + "/hardev", "step", "note", "s1", "--"])):
        rc, _ = call([*command, "added", "--help", "to", name.split()[0]])
        last = json.loads(open(events, encoding="utf-8").read().splitlines()[-1])
        want = f"added --help to {name.split()[0]}"
        report(f"{name} … --help … is recorded", [] if rc == 0 and want in json.dumps(last) else [f"exit {rc}, {last}"])
finally:
    for child in victims:
        child.kill()
print(f"help self-test: {passed} pass / {failed} fail")
sys.exit(1 if failed else 0)
PY
# the reaper ends only descendants of the CLI process it finds by name
ln -s "$(command -v bash)" "$T/claude"
"$T/claude" -c 'python3 "$1" "$2"; exit $?' _ "$T/drive.py" "$T"
