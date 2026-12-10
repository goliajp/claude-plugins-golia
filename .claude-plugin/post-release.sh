#!/usr/bin/env bash
# Consumer hook for plugin-author Step 10b §9 (after tag pushed).
# plugin-author calls: .claude-plugin/post-release.sh <plugin> <version>
#
# goliajp's implementation: refresh installs on every local profile (whatever
# .dev/helpers/profiles.sh finds) so the new release is usable everywhere at once.
# Only the marketplace maintainer runs this; consumers don't.
set -euo pipefail

PLUGIN="${1:?usage: $0 <plugin> [<version>]}"
VERSION="${2:-}"

REPO_ROOT="$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)"

echo "=== post-release: reinstall of $PLUGIN${VERSION:+ @v$VERSION} on every profile ==="
"$REPO_ROOT/.dev/helpers/dev-cycle.sh" "$PLUGIN"

# projects whose kernel.path names the release pointer change only here: extract the tag to its own
# read-only directory and switch the pointer in one rename
if [ "$PLUGIN" = rotation ] && [ -n "$VERSION" ]; then
  echo
  echo "=== rotation kernel release $VERSION ==="
  bash "$REPO_ROOT/rotation/bin/kernel_release.sh" install "$VERSION" --repo "$REPO_ROOT"
fi

echo
echo "=== consumer-visible version check ==="
CLAUDE_CONFIG_DIR="$("$REPO_ROOT/.dev/helpers/profiles.sh" | head -1)" claude plugin details "$PLUGIN" 2>&1 | head -10
