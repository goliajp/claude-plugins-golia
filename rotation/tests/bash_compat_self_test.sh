#!/usr/bin/env bash
# Quoted array expansions must also work when Bash 3.2 treats empty arrays as unset.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
export HOME="$TMP/home"  # the kernel's own tables, not ones published on this machine
mkdir -p "$HOME"
. "$SCRIPT_DIR/fixtures/worker_backend.sh"; worker_backend subagent
python3 - "$SCRIPT_DIR/.." <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
guarded = re.compile(rb'\$\{([A-Za-z_][A-Za-z0-9_]*)\[@\]\+"\$\{\1\[@\]\}"\}')
unguarded = re.compile(rb'"\$\{[A-Za-z_][A-Za-z0-9_]*\[@\]\}"')
violations = 0
for path in sorted(root.rglob("*")):
    if not path.is_file():
        continue
    for number, line in enumerate(path.read_bytes().splitlines(), 1):
        if unguarded.search(guarded.sub(b" ", line)):
            print(f"FAIL {path.relative_to(root)}:{number}: unguarded quoted array expansion")
            violations += 1
if violations:
    raise SystemExit(1)
print("bash_compat_self_test: quoted array expansions are guarded")
PY
