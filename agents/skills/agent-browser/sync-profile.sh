#!/usr/bin/env bash
# Usage: sync-profile.sh
# Copy the local Vivaldi profile to the primary instance directory of agent-browser.
set -euo pipefail

source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/common.sh"
SRC="$HOME/.config/vivaldi"
DIR="$PRIMARY_DIR"
take_lock

# rsync under a running Vivaldi corrupts its profile.
# Running clones use their own directories, so they do not block the copy.
if copy_pid "$DIR"; then
  owner="$(claim_of "$DIR")"
  echo "error: Vivaldi PID $COPY_PID uses $DIR. Stop it first: bash $(dirname "$(realpath "${BASH_SOURCE[0]}")")/stop.sh --session ${owner:-<name>}" >&2
  exit 1
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
rm -f "$SYNC_MARKER"

# Caches are large and not needed. Restored tabs open next to the agent-browser tabs.
# Exit code 24: files vanished during the copy. A running Vivaldi deletes temporary files all the time.
rsync -a --delete \
  --exclude='Cache/' --exclude='Code Cache/' --exclude='GPUCache/' \
  --exclude='DawnCache/' --exclude='DawnGraphiteCache/' --exclude='DawnWebGPUCache/' \
  --exclude='GrShaderCache/' --exclude='ShaderCache/' --exclude='GraphiteDawnCache/' \
  --exclude='Service Worker/CacheStorage/' --exclude='Service Worker/ScriptCache/' \
  --exclude='Media Cache/' \
  --exclude='Sessions/' --exclude='Sessions_Encrypted/' --exclude='Current Session' --exclude='Current Tabs' \
  --exclude='Last Session' --exclude='Last Tabs' \
  "$SRC/Local State" "$SRC/Default" "$DIR/" || {
  rc=$?
  [[ $rc -eq 24 ]] || exit "$rc"
  echo "note: some source files vanished during the copy (rsync exit 24); continuing"
}
touch "$SYNC_MARKER"
echo "synced: $DIR"
