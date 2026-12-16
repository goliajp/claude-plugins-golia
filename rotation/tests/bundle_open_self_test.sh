#!/usr/bin/env bash
set -eu
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
unset ROTATION_PROJECT_DIR ROTATION_LANE
cd "$scratch"
git init -q
bash "$BIN/init.sh" >/dev/null
printf '\nROTATION_PLAN_MODE=bundles\nROTATION_BUNDLE_MODE=observe\n' >> .claude/rotation/rotation.conf
mkdir -p .claude/bundles/main/{fix-tools,another}
cat > .claude/bundles/main/fix-tools/bundle.md <<'PAGE'
# Fix tools
goal: Update the fixture
kind: batch
predicate: printf '%s\n' 'same=2 of 2'
expect: same=2 of 2
baseline: same=1 of 2
rounds: 1
PAGE
cp .claude/bundles/main/fix-tools/bundle.md .claude/bundles/main/another/bundle.md
"$BIN/hardev" bundle open fix-tools >/dev/null
if "$BIN/hardev" bundle open another > refusal.log 2>&1; then
  echo 'FAIL a second active bundle was accepted' >&2
  exit 1
fi
grep -Fq 'close or park fix-tools first' refusal.log
[ "$("$BIN/hardev" round next)" = 'BIND fix-tools r1' ]
python3 - <<'PYTHON'
import hashlib
import json
from pathlib import Path

opened, accepted = map(json.loads, Path(".claude/rotation-state/events.jsonl").read_text().splitlines())
assert (opened["kind"], accepted["kind"]) == ("bundle.open", "bundle.accept")
assert opened["id"] != accepted["id"]
body = opened["bundle"]
assert body["id"] == "fix-tools" and body["lane"] == "main" and body["kind"] == "batch"
assert body["text"] == "Update the fixture" and body["predicate"].startswith("printf")
assert body["expect"] == "same=2 of 2" and body["baseline"] == "same=1 of 2"
frozen = Path(accepted["bundle"]["file"])
assert frozen.stat().st_mode & 0o222 == 0
assert hashlib.sha256(frozen.read_bytes()).hexdigest() == accepted["bundle"]["sha256"]
assert accepted["bundle"]["rounds"] == 1
PYTHON
echo 'bundle_open_self_test: frozen page and paired events passed'
