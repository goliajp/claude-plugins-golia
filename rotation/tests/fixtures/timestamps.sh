# shellcheck shell=bash

fixture_utc_at() {
  python3 -c '
from datetime import datetime, timezone
import sys

print(datetime.fromtimestamp(int(sys.argv[1]), timezone.utc).strftime(sys.argv[2]))
' "$1" "${2:-%Y-%m-%dT%H:%M:%SZ}"
}

set_fixture_mtime() {
  python3 -c '
import os
import sys

epoch = int(sys.argv[2])
os.utime(sys.argv[1], (epoch, epoch))
' "$1" "$2" || exit 1
}

# ev <seconds ago> <kind> [<json members>]
ev() {
  local ts=$((NOW - $1)) at
  at=$(fixture_utc_at "$ts") || exit 1
  printf '{"at":"%s","ts":%s,"kind":"%s","rotationId":"r-test","head":"x"%s}\n' \
    "$at" "$ts" "$2" "${3:+,$3}" >> "$EV"
}
