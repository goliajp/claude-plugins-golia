# shellcheck shell=bash

# register_session <config dir> <pid> <session id> [<epoch seconds of startedAt> [<pid domain>]]
# Claude Code's entry for a running session
register_session() {
  mkdir -p "$1/sessions"
  printf '{"pid":%s,"sessionId":"%s","startedAt":%s000,"pidDomain":"%s"}\n' "$2" "$3" "${4:-$(date +%s)}" "${5:-here}" \
    > "$1/sessions/$2.json"
}

# session_caller <file> <config dir> <session id>: a script that runs its arguments as a session process of its own
session_caller() {
  { echo ". '$(dirname "${BASH_SOURCE[0]}")/sessions.sh'"
    echo "export CLAUDE_PID=\$\$; register_session '$2' \$\$ '$3'"
    # shellcheck disable=SC2016
    echo '"$@"; rc=$?'
    echo "rm -f '$2/sessions/'\$\$.json; exit \$rc"; } > "$1"
}
