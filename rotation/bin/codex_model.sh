#!/usr/bin/env bash
#
# rotation kernel — the spawn_agent model parameters for a Codex agent of one tier.
#
# usage: codex_model.sh best|main|lean|<type>   (fable = best and opus = main, the project role names used before
#        tiers; <type> is a roles.tsv type such as executor or worker, resolved to its tier there)
#
# Prints {"model":…,"reasoning_effort":…} from the tiers.tsv codex row in force for the tier (the last row of that
# tier and family codex whose status is active or canary). Both are always given: a Codex model's own default
# effort is not the tier's.
#
# exit: 0 · 2 usage or no codex row for the tier

set -u
KDIR="$(cd "$(dirname "$0")/.." && pwd)"
case "$#/${1:-}" in
  1/best|1/fable) tier=best ;;
  1/main|1/opus) tier=main ;;
  1/lean) tier=lean ;;
  1/*)
    tier=$(awk -F'\t' -v t="$1" '!/^#/ && $1 == t { print $3 }' "$KDIR/roles.tsv")
    [ -n "$tier" ] || { echo "codex_model.sh: $1 is neither a tier nor a type in roles.tsv" >&2; exit 2; } ;;
  *) echo "usage: hardev agent codex-model best|main|lean|<type> (fable = best, opus = main; <type> from roles.tsv)" >&2; exit 2 ;;
esac
row=$(awk -F'\t' -v t="$tier" '!/^#/ && $2 == t && $3 == "codex" && ($6 == "active" || $6 == "canary") { m = $4; e = $5 } END { if (m != "") print m "\t" e }' "$KDIR/tiers.tsv")
[ -n "$row" ] || { echo "codex_model.sh: no active or canary codex row for tier $tier in tiers.tsv" >&2; exit 2; }
printf '{"model":"%s","reasoning_effort":"%s"}\n' "${row%%$'\t'*}" "${row#*$'\t'}"
