#!/usr/bin/env bash
# Usage: ab.sh --session <name> <agent-browser arguments...>
#        ab.sh --session <name> newtab <url>
# Run agent-browser against the Vivaldi instance that the session claims.
# newtab opens <url> in a new tab of that instance through the CDP HTTP endpoint and prints its id and url.
# The agent-browser daemon reconnects to any browser on its --cdp port when its connection is dead. After the
# instance of a session stops, another session can get that port. So find the port of a running instance
# that has the claim of this session for each command, and refuse when there is none.
# Exit 2: usage error. Exit 3: no running instance has the claim, or the instance is still starting.
set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/common.sh"

usage() {
  echo "usage: $0 --session <name> <agent-browser arguments...> | newtab <url>" >&2
  echo "Do not pass --session, --cdp, --auto-connect, -p or --provider in the agent-browser arguments." >&2
  exit 2
}

if [[ "${1:-}" != --session || $# -lt 3 ]]; then usage; fi
SESSION="$2"
shift 2
check_session "$SESSION"

# agent-browser reads these flags at any position and the last one wins, so they could select another
# browser than the instance of this session.
for a in "$@"; do
  case "$a" in
    --session | --session=* | --cdp | --cdp=* | --auto-connect | --auto-connect=* | -p | -p=* | --provider | --provider=*)
      usage ;;
  esac
done

if [[ "$1" == newtab ]]; then
  [[ $# -eq 2 && -n "$2" ]] || usage
fi

rc=0
session_port "$SESSION" || rc=$?
if [[ "$rc" -eq 2 ]]; then
  echo "error: the Vivaldi instance of session '$SESSION' is still starting (no ready file). Wait for start.sh to finish, or run: bash $SCRIPT_DIR/start.sh --session $SESSION" >&2
  exit 3
elif [[ "$rc" -ne 0 ]]; then
  echo "error: no running Vivaldi instance has the claim of session '$SESSION'. Run: bash $SCRIPT_DIR/start.sh --session $SESSION" >&2
  exit 3
fi

if [[ "$1" == newtab ]]; then
  # The url in the answer can still be about:blank or empty. The id identifies the tab.
  if ! answer="$(curl -sS --fail --max-time 10 -X PUT \
      "http://127.0.0.1:$SESSION_PORT/json/new?$(jq -rn --arg u "$2" '$u|@uri')")"; then
    echo "error: CDP /json/new request on port $SESSION_PORT failed" >&2
    exit 1
  fi
  if ! out="$(jq -er 'select(.id | type == "string" and length > 0) | "id: \(.id)\nurl: \(.url // "")"' \
      <<<"$answer" 2>/dev/null)"; then
    echo "error: CDP /json/new on port $SESSION_PORT gave no tab id" >&2
    exit 1
  fi
  printf '%s\n' "$out"
  exit 0
fi

exec agent-browser --session "$SESSION" --cdp "$SESSION_PORT" "$@"
