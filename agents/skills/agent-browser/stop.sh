#!/usr/bin/env bash
# Usage: stop.sh --session <name> | --all
# Stop the Vivaldi instance of an agent-browser session and delete its clone directory.
# --all stops every instance and deletes all clone directories. The primary directory stays.
# Exit 0 when the instance does not run.
set -euo pipefail

source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/common.sh"

case "${1:-}" in
  --session)
    [[ $# -eq 2 ]] || { echo "usage: $0 --session <name> | --all" >&2; exit 1; }
    check_session "$2"
    take_lock
    rc=0
    if [[ "$(claim_of "$PRIMARY_DIR")" == "$2" ]]; then
      stop_copy "$PRIMARY_DIR" || rc=1
    fi
    d="$(clone_dir "$2")"
    if [[ -d "$d" ]]; then
      { stop_copy "$d" && delete_clone "$d"; } || rc=1
    fi
    exit "$rc"
    ;;
  --all)
    [[ $# -eq 1 ]] || { echo "usage: $0 --session <name> | --all" >&2; exit 1; }
    take_lock
    rc=0
    stop_copy "$PRIMARY_DIR" || rc=1
    for d in "$BASE/$CLONE_PREFIX"*; do
      [[ -d "$d" && ! -L "$d" ]] || continue
      { stop_copy "$d" && delete_clone "$d"; } || rc=1
    done
    exit "$rc"
    ;;
  *)
    echo "usage: $0 --session <name> | --all" >&2
    exit 1
    ;;
esac
