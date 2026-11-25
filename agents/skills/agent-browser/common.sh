BASE="$HOME/.local/share/agent-browser"
PRIMARY_DIR="$BASE/vivaldi"
PRIMARY_PORT=9223
CLONE_PREFIX="vivaldi-clone-"
# sync-profile.sh creates this file only after a complete copy. It is outside Default/, so rsync --delete keeps it.
SYNC_MARKER="$PRIMARY_DIR/sync-complete"

# Usage: take_lock. Holds an exclusive lock until the script exits. Sets LOCK_FD.
# One lock for all instances: parallel runs must not give one instance or one port to two sessions,
# make a clone from a primary that rsync changes, or delete a clone that another run makes.
# A child that lives longer than the script (the browser) must close LOCK_FD, or it keeps the lock.
LOCK_FILE="$BASE/vivaldi.lock"
take_lock() {
  mkdir -p "$BASE"
  exec {LOCK_FD}>"$LOCK_FILE"
  if ! flock -w 200 "$LOCK_FD"; then
    echo "error: another start.sh, stop.sh or sync-profile.sh holds $LOCK_FILE for more than 200 s" >&2
    exit 1
  fi
}

# Usage: check_session <name>. Exits when the name is not safe in a directory name.
check_session() {
  if ! [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "error: the session name must match ^[A-Za-z0-9_-]+\$: $1" >&2
    exit 1
  fi
}

clone_dir() {
  printf '%s\n' "$BASE/$CLONE_PREFIX$1"
}

# Usage: claim_of <dir>. Prints the session name that claims the instance. The claim is in force only
# while the Vivaldi of the instance runs.
claim_of() {
  cat -- "$1/claim" 2>/dev/null || true
}

# Usage: copy_pid <dir>. Returns 0 when a live Vivaldi started with --user-data-dir=<dir> holds <dir>/SingletonLock.
# Sets COPY_PID and COPY_HEADLESS (1 or 0) on success.
# Chromium keeps SingletonLock as a symlink to "<host>-<pid>" while it runs. After an exit the PID can go to
# another Vivaldi (for example the daily one), so also check the --user-data-dir token.
# The main process cmdline is one space-joined string, so split on spaces and NULs to get the tokens.
copy_pid() {
  local dir="$1" target pid tokens
  COPY_PID="" COPY_HEADLESS=0
  target="$(readlink -- "$dir/SingletonLock" 2>/dev/null)" || return 1
  pid="${target##*-}"
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" -gt 1 ]] || return 1
  [[ "$(readlink -- "/proc/$pid/exe" 2>/dev/null)" == *vivaldi-bin* ]] || return 1
  # 2>/dev/null before the input redirection: bash applies redirections from left to right.
  tokens="$(tr ' \0' '\n\n' 2>/dev/null <"/proc/$pid/cmdline")" || return 1
  grep -xF -- "--user-data-dir=$dir" <<<"$tokens" >/dev/null || return 1
  if grep -x -- "--headless.*" <<<"$tokens" >/dev/null; then COPY_HEADLESS=1; fi
  COPY_PID="$pid"
}

# Usage: instance_port <dir>. Prints the CDP port of the instance.
instance_port() {
  if [[ "$1" == "$PRIMARY_DIR" ]]; then
    printf '%s\n' "$PRIMARY_PORT"
  else
    cat -- "$1/port" 2>/dev/null
  fi
}

# Usage: wait_exit <dir> <pid> <seconds>. Returns 0 when the process has exited within the time.
wait_exit() {
  local i
  for (( i = 0; i < $3 * 2; i++ )); do
    copy_pid "$1" && [[ "$COPY_PID" == "$2" ]] || return 0
    sleep 0.5
  done
  return 1
}

# Usage: stop_copy <dir>. Stops the Vivaldi of the instance and waits for its exit (bound: 30 s).
# Returns 0 when it does not run at the end.
# Vivaldi writes cookies to disk about every 30 s and exits on SIGTERM without a last write, so a login made
# just before the stop is lost. Browser.close through CDP writes them. SIGTERM is only the fallback.
# Browser.close goes only to the port of this instance, and only when ss shows this Vivaldi as its listener.
# No SIGKILL: it loses even more of the session.
stop_copy() {
  local dir="$1" pid port ss_out
  copy_pid "$dir" || return 0
  pid="$COPY_PID"
  port="$(instance_port "$dir")" || port=""
  ss_out=""
  if [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
    ss_out="$(ss -ltnpH "sport = :$port" 2>/dev/null)" || ss_out=""
  fi
  if [[ "$ss_out" == *"pid=$pid,"* ]] && timeout 4 node - "$port" >/dev/null 2>&1 <<'JS'; then
;(async () => {
  const v = await (await fetch(`http://127.0.0.1:${process.argv[2]}/json/version`, { signal: AbortSignal.timeout(2000) })).json()
  const ws = new WebSocket(v.webSocketDebuggerUrl)
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j })
  ws.send(JSON.stringify({ id: 1, method: 'Browser.close' }))
  await new Promise(r => { ws.onmessage = r; ws.onclose = r; setTimeout(r, 1000) })
  process.exit(0)
})().catch(() => process.exit(1))
JS
    wait_exit "$dir" "$pid" 11 && return 0
  fi
  # The copy can exit between copy_pid and kill.
  kill -TERM "$pid" 2>/dev/null || true
  wait_exit "$dir" "$pid" 15 && return 0
  echo "error: Vivaldi PID $pid did not exit in 30 s" >&2
  return 1
}

# Usage: delete_clone <dir>. Deletes a clone directory whose Vivaldi does not run.
# A wrong or empty argument must never let rm -rf reach the primary or the daily profile.
delete_clone() {
  local dir="$1" parent name
  if [[ -z "$dir" || -z "$BASE" || -L "$dir" ]]; then
    echo "error: refusing to delete clone dir '$dir'" >&2
    return 1
  fi
  parent="$(realpath -m -- "$(dirname -- "$dir")")"
  name="$(basename -- "$dir")"
  if [[ "$parent" != "$(realpath -m -- "$BASE")" || ! "$name" =~ ^${CLONE_PREFIX}[A-Za-z0-9_-]+$ \
      || "$(realpath -m -- "$dir")" == "$(realpath -m -- "$PRIMARY_DIR")" ]]; then
    echo "error: refusing to delete clone dir '$dir'" >&2
    return 1
  fi
  if copy_pid "$dir"; then
    echo "error: Vivaldi PID $COPY_PID still uses $dir" >&2
    return 1
  fi
  rm -rf --one-file-system -- "$dir"
}

# Usage: delete_orphan_clones. A daemon that stops sends Browser.close, so a clone can end without stop.sh.
delete_orphan_clones() {
  local d
  for d in "$BASE/$CLONE_PREFIX"*; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    copy_pid "$d" || delete_clone "$d" || true
  done
}

# Usage: session_port <name>. Sets SESSION_PORT. Returns 0 when a running instance has the claim <name> and
# its ready file, 2 when it runs without the ready file (start.sh has not finished), and 1 otherwise.
# It takes no lock: a start.sh of another session can hold the lock for minutes.
session_port() {
  local d
  SESSION_PORT=""
  d="$(clone_dir "$1")"
  if copy_pid "$d" && [[ "$(claim_of "$d")" == "$1" ]]; then
    [[ -e "$d/ready" ]] || return 2
    SESSION_PORT="$(cat -- "$d/port" 2>/dev/null)" || return 1
    [[ -n "$SESSION_PORT" ]] || return 1
    return 0
  fi
  if copy_pid "$PRIMARY_DIR" && [[ "$(claim_of "$PRIMARY_DIR")" == "$1" ]]; then
    [[ -e "$PRIMARY_DIR/ready" ]] || return 2
    SESSION_PORT="$PRIMARY_PORT"
    return 0
  fi
  return 1
}
