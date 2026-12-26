# shellcheck shell=bash
# What the work-id and quota self-tests add to best_helper_lib.sh, which is sourced first.

# helpers that actually started since `fresh`: a queued request counts once it leaves the queue
launched() { if [ -f "$STANDIN/launched" ]; then wc -l < "$STANDIN/launched" | tr -d ' '; else echo 0; fi; }
cancel() { run "$BIN/hardev" agent cancel "$@"; }
dequeue() { marspot-peer test dequeue "$1" >/dev/null; }
# the newest dispatch's id, whatever launch printed
newest() { ID=$(py 'last("agent.dispatch").get("dispatch", {}).get("id", "")'); }
# (status, reason) of every end of dispatch $1
ends_of() { local ID=$1; py '[(e["agent"]["status"], e["agent"].get("reason")) for e in of("agent.end") if (e.get("dispatch") or {}).get("id") == ID]'; }
starts_of() { local ID=$1; py 'len([e for e in of("agent.start") if (e.get("dispatch") or {}).get("id") == ID])'; }
# the dispatch $1 was recorded $2 seconds earlier than it was
aged() {
  python3 - "$EV" "$1" "$2" <<'PY'
import json, sys
log, ident, secs = sys.argv[1], sys.argv[2], float(sys.argv[3])
with open(log) as f:
    events = [json.loads(line) for line in f]
for e in events:
    if e["kind"] == "agent.dispatch" and e["dispatch"]["id"] == ident:
        e["ts"] -= secs
with open(log, "w") as f:
    f.write("".join(json.dumps(e) + "\n" for e in events))
PY
}
# the value of `field` wherever it sits in each event of `kind`, as a list: the nesting is the implementation's
found() {
  PYTHONDONTWRITEBYTECODE=1 python3 - "$EV" "$1" "$2" <<'PY'
import json, sys
log, kind, field = sys.argv[1:]
def find(o):
    if isinstance(o, dict):
        if field in o:
            return o[field]
        for v in o.values():
            if (r := find(v)) is not None:
                return r
    return None
with open(log) as f:
    print([find({k: v for k, v in e.items() if k not in ("id", "ts", "at", "kind")}) for e in map(json.loads, f) if e["kind"] == kind])
PY
}
# a copy of the kernel whose marspot calls give up after 1 s; QUICK is its bin
quick_kernel() {
  mkdir -p "$TMP/quick"
  cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$TMP/quick/"
  sed 's/^TIMEOUT = 60 /TIMEOUT = 1 /' "$BIN/helper_lib.py" > "$TMP/quick/bin/helper_lib.py"
  QUICK="$TMP/quick/bin"
}

# `wait` polls until the helper is done, and a missing implementation can leave it running for ever: every wait in
# these tests gives up after $LIMIT seconds with exit 124, and its process group goes with it
LIMIT=20
within() {
  python3 - "$@" <<'PY'
import os, signal, subprocess, sys
limit, *cmd = sys.argv[1:]
p = subprocess.Popen(cmd, start_new_session=True)
try:
    sys.exit(p.wait(timeout=float(limit)))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    print(f"(gave up after {limit} s)")
    sys.exit(124)
PY
}
bounded_wait() { within "$LIMIT" bash -c "$(declare -p MANAGER REPO STATE CONF THREAD BIN); $(declare -f run wait_for); wait_for $1"; }
collected() { out=$(bounded_wait "$ID" 2>&1); rc=$?; }
# a wait that is killed, with its process group, once it has recorded that it saw the helper in state $1; its first look
# comes at once and the next one after 5 s. Not 0 when that never came
killed_after_seeing() {
  local seat="$STATE/results/$ID.wait"
  python3 - "$seat" "$1" bash -c "$(declare -p MANAGER REPO STATE CONF THREAD BIN); $(declare -f run); run \"\$BIN/hardev\" agent wait $ID --interval 5" <<'KILLER'
import os, signal, subprocess, sys, time
seat, state, *cmd = sys.argv[1:]
p = subprocess.Popen(cmd, start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def seen():
    try:
        with open(seat) as f:
            return f.read().split()[2:3] == [state]
    except FileNotFoundError:
        return False
until, found = time.monotonic() + 60, False
while not (found := seen()) and time.monotonic() < until and p.poll() is None:
    time.sleep(0.02)
if p.poll() is None:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait()
if not found:
    print(f"(the wait never saw the helper {state})")
sys.exit(not found)
KILLER
}

# marspot brings up, on its own, the start of dispatch $1 that the client gave up on: the stand-in's client dies with
# the kernel's timeout, so the start is replayed here from its request
late_up() {
  python3 - "$STANDIN" "$1" <<'PY'
import json, os, sys
state, label = sys.argv[1:]
with open(os.path.join(state, "starts.jsonl")) as f:
    argv = next(a for a in (json.loads(line)["argv"] for line in f) if a[a.index("--name") + 1] == label)
path = os.path.join(state, "queue.json")
queue = json.load(open(path)) if os.path.exists(path) else {}
queue[label] = {"argv": argv, "state": "starting"}
with open(path, "w") as f:
    json.dump(queue, f)
PY
  dequeue "$1"
}
labels() { helpers | python3 -c 'import json,sys; print([r["label"] for r in json.load(sys.stdin)])'; }

# a copy of the kernel with pause points; PAUSE_KERNEL is its bin. $1 is a python list of (file, text, point): the
# point goes on its own line before the text, which must occur once. pause_at <point> <hardev agent words…> runs the
# words with that copy until the process reaches the point, then kills it with SIGKILL
pause_kernel() {
  mkdir -p "$TMP/pause"
  cp -R "$BIN" "$KDIR/roles" "$KDIR"/*.tsv "$TMP/pause/"
  PAUSE_KERNEL="$TMP/pause/bin"
  python3 - "$PAUSE_KERNEL" "$1" <<'PY' || exit 1
import ast, re, sys
bin_dir, edits = sys.argv[1], ast.literal_eval(sys.argv[2])
hook = ("def _pause(name):\n    import os, time\n    if os.environ.get('PAUSE_AT') == name:\n"
        "        open(os.environ['PAUSE_DIR'] + '/at.' + name, 'w').write(str(os.getpid()))\n        time.sleep(60)\n")
for name, text, point in edits:
    path = f"{bin_dir}/{name}"
    with open(path) as f:
        s = f.read()
    if s.count(text) != 1:
        sys.exit(f"pause_kernel: {name} has {s.count(text)} copies of {text!r}")
    indent = re.match(r"\s*", text).group(0)
    s = s.replace(text, f"{indent}__import__('pause_hook')._pause({point!r})\n{text}")
    with open(path, "w") as f:
        f.write(s)
with open(f"{bin_dir}/pause_hook.py", "w") as f:
    f.write(hook)
PY
}
pause_at() {
  local point=$1 job i=0
  shift
  rm -f "${TMP:?}/at.${point:?}"
  (BIN=$PAUSE_KERNEL PAUSE_AT=$point PAUSE_DIR=$TMP run "$PAUSE_KERNEL/hardev" agent "$@") > "$TMP/paused.out" 2>&1 &
  job=$!
  until [ -s "$TMP/at.$point" ] || [ $i -gt 300 ]; do sleep 0.1; i=$((i + 1)); done
  if [ ! -s "$TMP/at.$point" ]; then
    echo "(never reached $point)"; cat "$TMP/paused.out"; kill "$job" 2>/dev/null; return 1
  fi
  kill -9 "$(cat "$TMP/at.$point")"
  wait "$job" 2>/dev/null
  return 0
}

# a gate in front of the stand-in: while $STANDIN/gate_start exists, a start says $STANDIN/starting and is answered once
# $TMP/release is there
gated_marspot() {
  local real
  real=$(readlink "$TMP/path/marspot-peer")
  cat > "$TMP/gated" <<SH
#!/bin/sh
if [ "\$1 \$2" = "helper start" ] && [ -f "\$STANDIN/gate_start" ]; then
  touch "\$STANDIN/starting"; i=0
  while [ ! -f "$TMP/release" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
fi
exec "$real" "\$@"
SH
  chmod +x "$TMP/gated"
  mv -f "$TMP/gated" "$TMP/path/marspot-peer"
}
appears() { local i=0; until [ -e "$1" ] || [ $i -ge 300 ]; do sleep 0.1; i=$((i + 1)); done; [ -e "$1" ]; }
