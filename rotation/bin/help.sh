# Sourced by every command of this directory before it does anything else, with the command's own arguments: -h or
# --help anywhere before a `--` prints the comment the script begins with and exits 0.
# HARDEV_LITERAL_ARGS=1 (bin/hardev) says the arguments came after a `--` already.

if [ "${HARDEV_LITERAL_ARGS:-}" != 1 ]; then
  for _rotation_arg in "$@"; do
    case "$_rotation_arg" in
      --) break ;;
      -h|--help)
        awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); if (n++ || $0 != "") print }' "$0"
        exit ;;
    esac
  done
  unset _rotation_arg
fi
unset HARDEV_LITERAL_ARGS

# refuse_options ARG...: exit 2 on an argument that is an option; one with a blank in it is text
refuse_options() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      *[[:space:]]*) ;;
      -[A-Za-z]*|--[A-Za-z]*)
        echo "${0##*/}: unknown option '$arg', nothing done (--help prints the usage)" >&2
        exit 2 ;;
    esac
  done
}

# at_most N ARG...: exit 2 on more than N arguments, or on an option among them
at_most() {
  local max=$1
  shift
  refuse_options "$@"
  [ "$#" -le "$max" ] || {
    shift "$max"
    echo "${0##*/}: unexpected argument '$1', nothing done (--help prints the usage)" >&2
    exit 2
  }
}
