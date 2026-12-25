# Sourced by every command of this directory before it does anything else, with the command's own arguments: -h or
# --help anywhere before a `--` prints the comment the script begins with and exits 0.
# HARDEV_LITERAL_ARGS=<n> (bin/hardev) says the last n arguments came after a `--` that is no longer among them: they are
# text. It is kept in LITERAL_ARGS and taken out of the environment; a script that passes its arguments on to another
# command that looks for --help passes the number too.

LITERAL_ARGS=${HARDEV_LITERAL_ARGS:-0}
unset HARDEV_LITERAL_ARGS
_rotation_options=$(($# - LITERAL_ARGS))
_rotation_text=("${@:$((_rotation_options + 1))}")
for _rotation_arg in "$@"; do
  [ "$_rotation_options" -gt 0 ] || break
  _rotation_options=$((_rotation_options - 1))
  case "$_rotation_arg" in
    --) break ;;
    -h|--help)
      awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); if (n++ || $0 != "") print }' "$0"
      exit ;;
  esac
done
unset _rotation_arg _rotation_options

# refuse_options ARG...: exit 2 on an argument that is an option; one with a blank in it, or from after the `--`, is text
refuse_options() {
  local arg text
  for arg in "$@"; do
    for text in ${_rotation_text[@]+"${_rotation_text[@]}"}; do
      [ "$arg" != "$text" ] || continue 2
    done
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
