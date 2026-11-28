BASE="$HOME/.local/share/agent-browser"
PRIMARY_DIR="$BASE/vivaldi"
PRIMARY_PORT=9223
# claims/<session>: the session uses the instance. tabs/<session>: ids of the tabs that the session opened with
# ab.sh newtab, one per line. The last line is the current tab of the session.
CLAIM_DIR="$PRIMARY_DIR/claims"
TABS_DIR="$PRIMARY_DIR/tabs"

# Usage: take_lock. Holds an exclusive lock until the script exits. Sets LOCK_FD.
# Parallel runs must not start two Vivaldi on one profile, or stop Vivaldi while another run adds a claim.
# A child that lives longer than the script (the browser) must close LOCK_FD, or it keeps the lock.
LOCK_FILE="$BASE/vivaldi.lock"
take_lock() {
  mkdir -p "$BASE"
  exec {LOCK_FD}>"$LOCK_FILE"
  if ! flock -w 200 "$LOCK_FD"; then
    echo "error: another start.sh or stop.sh holds $LOCK_FILE for more than 200 s" >&2
    exit 1
  fi
}

# Usage: take_tab_lock. Holds an exclusive lock on the tabs until the script exits. Sets TAB_LOCK_FD.
# All sessions share the tab list, each daemon has its own active tab, and a new tab from any client becomes
# the active tab of every daemon. agent-browser selects a tab by index. So no other newtab or tab close can
# come between the index lookup, the tab selection and the command. vivaldi.lock is not used: start.sh holds
# it for minutes. Take vivaldi.lock first when both are needed.
TAB_LOCK_FILE="$BASE/tab.lock"
take_tab_lock() {
  mkdir -p "$BASE"
  exec {TAB_LOCK_FD}>"$TAB_LOCK_FILE"
  if ! flock -w 200 "$TAB_LOCK_FD"; then
    echo "error: another ab.sh or stop.sh holds $TAB_LOCK_FILE for more than 200 s" >&2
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

# Usage: other_claims <name>. Prints the names of the other sessions that have a claim. A claim is in force
# only while Vivaldi runs.
other_claims() {
  local f
  for f in "$CLAIM_DIR"/*; do
    [[ -e "$f" && "${f##*/}" != "$1" ]] && printf '%s\n' "${f##*/}"
  done
  return 0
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

# Usage: wait_exit <dir> <pid> <seconds>. Returns 0 when the process has exited within the time.
wait_exit() {
  local i
  for (( i = 0; i < $3 * 2; i++ )); do
    copy_pid "$1" && [[ "$COPY_PID" == "$2" ]] || return 0
    sleep 0.5
  done
  return 1
}

# Usage: stop_copy. Stops the Vivaldi of the instance and waits for its exit (bound: 30 s).
# Returns 0 when it does not run at the end.
# Vivaldi writes cookies to disk about every 30 s and exits on SIGTERM without a last write, so a login made
# just before the stop is lost. Browser.close through CDP writes them. SIGTERM is only the fallback.
# Browser.close goes only when ss shows this Vivaldi as the listener of the port.
# No SIGKILL: it loses even more of the session.
stop_copy() {
  local dir="$PRIMARY_DIR" port="$PRIMARY_PORT" pid ss_out
  copy_pid "$dir" || return 0
  pid="$COPY_PID"
  ss_out="$(ss -ltnpH "sport = :$port" 2>/dev/null)" || ss_out=""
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
  # Vivaldi can exit between copy_pid and kill.
  kill -TERM "$pid" 2>/dev/null || true
  wait_exit "$dir" "$pid" 15 && return 0
  echo "error: Vivaldi PID $pid did not exit in 30 s" >&2
  return 1
}

# Usage: session_port <name>. Sets SESSION_PORT. Returns 0 when Vivaldi runs, <name> has a claim and the
# ready file exists, 2 when it runs without the ready file (start.sh has not finished), and 1 otherwise.
# It takes no lock: a start.sh of another session can hold the lock for minutes.
session_port() {
  SESSION_PORT=""
  copy_pid "$PRIMARY_DIR" && [[ -e "$CLAIM_DIR/$1" ]] || return 1
  [[ -e "$PRIMARY_DIR/ready" ]] || return 2
  SESSION_PORT="$PRIMARY_PORT"
}
