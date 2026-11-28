#!/usr/bin/env bash
# Usage: stop.sh --session <name> | --all
# --session stops the agent-browser daemon of the session, closes the tabs that it opened with ab.sh newtab,
# and removes its claim. Vivaldi stops when no other session has a claim.
# --all stops Vivaldi and removes all claims. The profile directory stays.
# Exit 0 when Vivaldi does not run.
set -euo pipefail

source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/common.sh"

case "${1:-}" in
  --session)
    [[ $# -eq 2 ]] || { echo "usage: $0 --session <name> | --all" >&2; exit 1; }
    check_session "$2"
    take_lock
    rc=0
    # agent-browser close, SIGTERM, SIGINT, SIGHUP and the idle timeout all close the shared browser.
    # Only SIGKILL stops the daemon of one session. The pid file can name a process that is not the daemon.
    pid="$(cat -- "/run/user/$(id -u)/agent-browser/$2.pid" 2>/dev/null)" || pid=""
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && env_vars="$(tr '\0' '\n' 2>/dev/null <"/proc/$pid/environ")" \
        && grep -xF -- "AGENT_BROWSER_SESSION=$2" <<<"$env_vars" >/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    take_tab_lock
    if copy_pid "$PRIMARY_DIR"; then
      while read -r tid; do
        [[ "$tid" =~ ^[A-Za-z0-9]+$ ]] || continue
        curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PRIMARY_PORT/json/close/$tid" || true
      done 2>/dev/null <"$TABS_DIR/$2" || true
    fi
    rm -f -- "$TABS_DIR/$2" "$TABS_DIR/$2.index" "$CLAIM_DIR/$2"
    if [[ -z "$(other_claims "$2")" ]]; then
      stop_copy || rc=1
    fi
    exit "$rc"
    ;;
  --all)
    [[ $# -eq 1 ]] || { echo "usage: $0 --session <name> | --all" >&2; exit 1; }
    take_lock
    take_tab_lock
    rc=0
    stop_copy || rc=1
    rm -f -- "$CLAIM_DIR"/* "$TABS_DIR"/*
    exit "$rc"
    ;;
  *)
    echo "usage: $0 --session <name> | --all" >&2
    exit 1
    ;;
esac
