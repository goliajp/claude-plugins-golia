#!/usr/bin/env bash
# Print the model-specific arguments to spawn_agent.
case "$#/${1:-}" in
  1/fable) echo '{"model":"gpt-6.2-astra","reasoning_effort":"medium"}' ;;
  1/opus)  echo '{"model":"gpt-6.2-sol"}' ;;
  *) echo "usage: hardev agent codex-model fable|opus" >&2; exit 2 ;;
esac
