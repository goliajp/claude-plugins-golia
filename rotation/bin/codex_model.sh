#!/usr/bin/env bash
#
# rotation kernel — the spawn_agent model parameters for a Codex agent of one tier.
#
# usage: codex_model.sh best|main|lean|<type>   (fable = best and opus = main, the project role names used before
#        tiers; <type> is a roles.tsv type such as executor or worker, resolved to its tier there)
#
# Prints {"model":…,"reasoning_effort":…} from the codex row in force for the tier (tables_lib.py). Both are always
# given: a Codex model's own default effort is not the tier's.
#
# exit: 0 · 2 usage, no codex row for the tier, or a table error

set -u
. "$(dirname "$0")/help.sh" || exit 1
KDIR="$(cd "$(dirname "$0")/.." && pwd)"
case "$#/${1:-}" in
  1/best|1/fable) tier=best ;;
  1/main|1/opus) tier=main ;;
  1/lean) tier=lean ;;
  1/*)
    row=$(python3 -B "$KDIR/bin/tables_lib.py" resolve "$KDIR" "$1" codex 2>&1) || { echo "codex_model.sh: $1 is neither a tier nor a usable type: $row" >&2; exit 2; }
    IFS=$'\t' read -r _ _ tier _ <<<"$row" ;;
  *) echo "usage: hardev agent codex-model best|main|lean|<type> (fable = best, opus = main; <type> from roles.tsv)" >&2; exit 2 ;;
esac
row=$(python3 -B "$KDIR/bin/tables_lib.py" tier "$KDIR" "$tier" codex 2>&1) || { echo "codex_model.sh: $row" >&2; exit 2; }
IFS=$'\t' read -r model effort _ <<<"$row"
printf '{"model":"%s","reasoning_effort":"%s"}\n' "$model" "$effort"
