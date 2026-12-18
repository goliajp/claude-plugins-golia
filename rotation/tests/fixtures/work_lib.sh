# shellcheck shell=bash
# What the work-id and quota self-tests add to best_helper_lib.sh, which is sourced first.

# helpers that actually started since `fresh`: a queued request counts once it leaves the queue
launched() { if [ -f "$STANDIN/launched" ]; then wc -l < "$STANDIN/launched" | tr -d ' '; else echo 0; fi; }
helpers() { cat "$STANDIN/helpers.json" 2>/dev/null || echo '[]'; }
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
