# shellcheck shell=bash
# worker_backend <subagent|helper> [<marspot-peer path>]: fixes the worker implementation a self-test runs under, so the
# result never depends on whether this machine has marspot-peer or a published ~/.config/rotation/worker-backend.
#
# Writes $HOME/.config/rotation/worker-backend in the shape of the published one (run as `sh <path>`, one line:
# `helper<TAB><marspot-peer path>` or `subagent<TAB><reason>`); helper without a path names the stand-in in this
# directory. The kernel reads its tables from that directory once it exists, so the kernel's own tiers.tsv and
# tasks.tsv are copied in when missing. Calling it again switches the implementation and leaves the tables alone.
# The tables copied are the source tree's (this directory's ../..), not those of a kernel copy a test runs: a test
# that edits a copy's tiers.tsv or tasks.tsv calls worker_backend_none first, or the copied tables win over its edit.
# Refuses (exit 1, nothing written) while $HOME is empty or the login user's real home.
WORKER_BACKEND_FIXTURES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

worker_backend_home() {
  if python3 -c 'import os, pwd, sys
real = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
home = os.environ.get("HOME", "")
sys.exit(0 if not home or os.path.realpath(home) == real else 1)'; then
    echo "$1: HOME is empty or the real home (${HOME:-}); set HOME to a throwaway directory first" >&2
    exit 1
  fi
}

# worker_backend_none: removes $HOME/.config/rotation, for a case that needs the kernel's own tables read (a table
# directory there wins over them); call worker_backend again after the case. Same refusal as worker_backend.
worker_backend_none() {
  worker_backend_home worker_backend_none
  rm -rf "${HOME:?}/.config/rotation"
}

worker_backend() {
  local kind=${1:-} peer=${2:-} kdir dir line
  case "$kind" in
    subagent) line="subagent	set by the self-test" ;;
    helper) line="helper	${peer:-$WORKER_BACKEND_FIXTURES/marspot-peer}" ;;
    *) echo "worker_backend: usage: worker_backend <subagent|helper> [<marspot-peer path>]" >&2; exit 1 ;;
  esac
  worker_backend_home worker_backend
  kdir="$(cd "$WORKER_BACKEND_FIXTURES/../.." && pwd)"
  dir="$HOME/.config/rotation"
  mkdir -p "$dir"
  [ -e "$dir/tiers.tsv" ] || cp "$kdir/tiers.tsv" "$dir/tiers.tsv"
  [ -e "$dir/tasks.tsv" ] || cp "$kdir/tasks.tsv" "$dir/tasks.tsv"
  printf "#!/bin/sh\nprintf '%%s\\\\n' '%s'\n" "$(printf '%s' "$line" | sed "s/'/'\\\\''/g")" > "$dir/worker-backend"
}
