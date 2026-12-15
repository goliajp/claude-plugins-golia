# shellcheck shell=bash

setup readonly
chmod 555 "$STAMPS" || exit 1
permission_rc=0
python3 - "$STAMPS" <<'PYTHON' || permission_rc=$?
from pathlib import Path
import sys

probe = Path(sys.argv[1]) / '.permission-probe'
try:
    with probe.open('x'):
        pass
except PermissionError:
    sys.exit(3)
probe.unlink()
PYTHON
out=$(doctor); rc=$?
chmod 755 "$STAMPS" || exit 1
case "$permission_rc" in
  0)
    expect_eq "12 only effective root can write the mode 0555 fixture" "$EUID" 0
    expect_eq "12 effective root can really write mode 0555: doctor exits 0" "$rc" 0
    expect_has "12 effective root: stamp.dir passes" "$out" '^PASS stamp.dir ' ;;
  3)
    expect_eq "12 mode 0555 denies a real write: doctor exits 1" "$rc" 1
    expect_has "12 denied write: stamp.dir fails" "$out" '^FAIL stamp.dir not a writable directory' ;;
  *) exit "$permission_rc" ;;
esac

setup stamp-file
mv "$STAMPS" "$STAMPS.saved" || exit 1
: > "$STAMPS" || exit 1
out=$(doctor); rc=$?
expect_eq "12b the stamp path is a file: doctor exits 1" "$rc" 1
expect_has "12b an invalid stamp directory fails under any account" "$out" '^FAIL stamp.dir not a writable directory'
