#!/usr/bin/env bash
# Usage: start.sh --session <name> [--headed]
# Start the Vivaldi instance of an agent-browser session (headless by default) and wait until CDP is ready.
# The session gets the primary instance when no other session uses it, else a clone of the primary.
# A running instance in the requested mode is kept. An instance in the other mode is stopped first.
# The last line on stdout is CDP_PORT=<port>. Other messages go to stderr.
# DRY_RUN=1 prints the Vivaldi command and changes nothing. It takes no lock and deletes no orphan clones,
# so its choice of instance and port can differ from a real run.
set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/common.sh"

usage() { echo "usage: $0 --session <name> [--headed]" >&2; exit 1; }
SESSION=""
HEADLESS=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --session) [[ $# -ge 2 ]] || usage; SESSION="$2"; shift 2 ;;
    --headed) HEADLESS=0; shift ;;
    *) usage ;;
  esac
done
[[ -n "$SESSION" ]] || usage
check_session "$SESSION"
STOP_CMD="bash $SCRIPT_DIR/stop.sh --session $SESSION"
DRY=0
if [[ "${DRY_RUN:-0}" == 1 ]]; then DRY=1; fi

# Vivaldi answers /json/version some seconds before Page.enable answers. agent-browser sends
# Page.enable to the first page at connect and fails after 30 s, so wait for a Page.enable answer.
# An attach made too early blocks that page for its full life, so the probe never attaches to a page that
# agent-browser uses. It makes its own tab, attaches after 1 s, and closes the tab.
# A probe tab has the URL about:blank#agent-browser-probe, and the probe records its id in $DIR/probe-targets.
# A probe that timeout kills cannot close its tab, so each probe first closes the recorded ids and the tabs
# with that URL. The id is needed because a tab that was attached too early keeps an empty URL. The URL is
# needed because a probe can be killed before the id is recorded; then nothing attached and the URL loads.
# The outer timeout (10 s) is longer than the deadline in the script (6 s) plus its close (2 s).
wait_ready() {
  local deadline=$((SECONDS + 60))
  if ! node -e 'process.exit(typeof WebSocket === "function" ? 0 : 1)' 2>/dev/null; then
    echo "error: the readiness check needs Node.js 22 or later (global WebSocket) on PATH" >&2
    return 1
  fi
  while (( SECONDS < deadline )); do
    if timeout 10 node - "$PORT" "$DIR/probe-targets" >/dev/null 2>&1 <<'JS'; then return 0; fi
const fs = require('fs')
const [port, rec] = process.argv.slice(2)
const MARK = 'about:blank#agent-browser-probe'
let ws = null, created = null, creating = null, id = 0, done = false
const pend = {}
const send = (method, params = {}, sessionId) => new Promise(r => { pend[++id] = r; ws.send(JSON.stringify({ id, method, params, sessionId })) })
const within = (p, ms) => Promise.race([p, new Promise(r => setTimeout(r, ms))])
const recorded = () => { try { return fs.readFileSync(rec, 'utf8').split('\n').filter(Boolean) } catch { return [] } }
const forget = tids => fs.writeFileSync(rec, recorded().filter(x => !tids.includes(x)).map(x => x + '\n').join(''))
const finish = async code => {
  if (done) return
  done = true
  if (!created && creating) {
    const c = await within(creating, 1000)
    if (c && c.result) created = c.result.targetId
  }
  if (created && ws && ws.readyState === 1) {
    if (await within(send('Target.closeTarget', { targetId: created }), 1000)) forget([created])
  }
  process.exit(code)
}
setTimeout(() => finish(1), 6000)
;(async () => {
  const v = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json()
  ws = new WebSocket(v.webSocketDebuggerUrl)
  ws.onmessage = e => { const m = JSON.parse(e.data); if (m.id && pend[m.id]) pend[m.id](m) }
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j })
  const t = await within(send('Target.getTargets'), 1000)
  if (!t || !t.result) return finish(1)
  const infos = t.result.targetInfos
  // An id that the browser does not list is gone. No answer to the close: keep the id for the next probe.
  const old = new Set(recorded())
  const known = new Set(infos.map(x => x.targetId))
  const gone = [...old].filter(x => !known.has(x))
  const stale = infos.filter(x => x.type === 'page' && (old.has(x.targetId) || x.url === MARK)).map(x => x.targetId)
  const closed = await within(Promise.all(stale.map(tid =>
    send('Target.closeTarget', { targetId: tid }).then(r => (r ? tid : null)))), 1000)
  forget(gone.concat(closed ? closed.filter(Boolean) : []))
  // agent-browser needs a page with a URL (the same filter as agent-browser).
  if (!infos.some(x => (x.type === 'page' || x.type === 'webview') && x.url && x.url !== MARK)) return finish(1)
  creating = send('Target.createTarget', { url: MARK })
  const c = await within(creating, 1000)
  if (!c || !c.result) return finish(1)
  created = c.result.targetId
  fs.appendFileSync(rec, created + '\n')
  await new Promise(r => setTimeout(r, 1000))
  const a = await within(send('Target.attachToTarget', { targetId: created, flatten: true }), 1000)
  if (!a || !a.result) return finish(1)
  const r = await within(send('Page.enable', {}, a.result.sessionId), 2000)
  return finish(r && r.result ? 0 : 1)
})().catch(() => finish(1))
JS
    copy_pid "$DIR" || { echo "error: the Vivaldi instance exited. Log: $DIR/start.log" >&2; return 1; }
    sleep 1
  done
  echo "error: CDP on port $PORT is not ready after 60 s. Log: $DIR/start.log" >&2
  return 1
}

# Usage: settle. In 4 of 5 measured starts, Vivaldi did not answer CDP HTTP requests for about 3 s, starting
# 1 to 2 s after wait_ready. A new agent-browser session gives up on /json/version after 2 s and fails with
# "Operation timed out". So wait until the answers have been fast for 4 s (bound: about 25 s).
# Returns 0 when they were, 1 when the endpoint answers but not fast at the bound, 2 when it does not answer.
settle() {
  local quiet_since=$SECONDS end=$((SECONDS + 20)) s e ok=0
  while (( SECONDS < end )); do
    s=$(date +%s%3N)
    ok=0
    curl -s -o /dev/null --fail --max-time 5 "http://127.0.0.1:$PORT/json/version" && ok=1
    e=$(date +%s%3N)
    if (( ok == 0 || e - s > 500 )); then quiet_since=$SECONDS; fi
    if (( SECONDS - quiet_since >= 4 )); then return 0; fi
    sleep 0.2
  done
  if (( ok == 0 )); then
    echo "warn: CDP on port $PORT does not answer after the settle bound" >&2
    return 2
  fi
  echo "warn: CDP on port $PORT answers slowly after the settle bound; continuing" >&2
  return 1
}

# Usage: close_probe_tabs. Closes probe tabs that a killed probe left. It uses only the HTTP endpoints
# (no attach) and only the probe URL, so it cannot close or block a tab of an agent.
# The cleanup is best effort: a failure in it must not change the result of start.sh, so it always returns 0.
close_probe_tabs() {
  local list ids tid
  list="$(curl -s --fail --max-time 2 "http://127.0.0.1:$PORT/json/list" 2>/dev/null)" || return 0
  ids="$(jq -r '.[] | select(.type == "page" and .url == "about:blank#agent-browser-probe") | .id' \
    <<<"$list" 2>/dev/null)" || return 0
  while read -r tid; do
    [[ "$tid" =~ ^[A-Za-z0-9]+$ ]] || continue
    curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/json/close/$tid" || true
  done <<<"$ids"
  return 0
}

# Usage: finish_ready. Waits for CDP, checks the port owner, waits for the pause after the start,
# closes probe tabs and creates the ready file. ab.sh uses only an instance that has the ready file.
finish_ready() {
  local rc=0
  wait_ready && port_owned_by_copy || return 1
  settle || rc=$?
  [[ "$rc" -ne 2 ]] || return 1
  close_probe_tabs
  copy_pid "$DIR" || { echo "error: the Vivaldi instance exited. Log: $DIR/start.log" >&2; return 1; }
  touch "$DIR/ready"
}

# Another program can take the port before the instance. Then CDP commands go to that program.
port_owned_by_copy() {
  local ss_out
  ss_out="$(ss -ltnpH "sport = :$PORT" 2>/dev/null)" || ss_out=""
  if [[ "$ss_out" != *"pid="* ]]; then
    echo "warn: ss shows no process for port $PORT; cannot check that the instance owns the port" >&2
  elif [[ "$ss_out" != *"pid=$COPY_PID,"* ]]; then
    echo "error: another process listens on port $PORT, not the instance (PID $COPY_PID)" >&2
    echo "$ss_out" >&2
    return 1
  fi
}

# Usage: free_clone_port. Prints the first port from PRIMARY_PORT + 1 that no clone has reserved
# and that has no listener. agent-browser probes 9229 for auto-connect.
free_clone_port() {
  local p d used
  for (( p = PRIMARY_PORT + 1; p < PRIMARY_PORT + 100; p++ )); do
    [[ "$p" -eq 9229 ]] && continue
    used=0
    for d in "$BASE/$CLONE_PREFIX"*; do
      [[ "$(cat -- "$d/port" 2>/dev/null)" == "$p" ]] && used=1
    done
    [[ "$used" -eq 0 ]] || continue
    [[ -z "$(ss -ltnH "sport = :$p" 2>/dev/null)" ]] || continue
    printf '%s\n' "$p"
    return 0
  done
  echo "error: no free port from $((PRIMARY_PORT + 1)) to $((PRIMARY_PORT + 99))" >&2
  return 1
}

if [[ "$DRY" -eq 0 ]]; then
  take_lock
  delete_orphan_clones
fi

# After delete_orphan_clones, a clone directory exists only while its Vivaldi runs.
NEW_CLONE=0
CLONE="$(clone_dir "$SESSION")"
if [[ -d "$CLONE" ]] && copy_pid "$CLONE"; then
  DIR="$CLONE"
  PORT="$(cat -- "$CLONE/port")"
elif ! copy_pid "$PRIMARY_DIR" || [[ "$(claim_of "$PRIMARY_DIR")" == "$SESSION" ]]; then
  DIR="$PRIMARY_DIR"
  PORT="$PRIMARY_PORT"
  if [[ "$DRY" -eq 0 ]]; then printf '%s\n' "$SESSION" >"$PRIMARY_DIR/claim"; fi
else
  if [[ ! -e "$SYNC_MARKER" ]]; then
    echo "error: the primary copy in $PRIMARY_DIR is missing or incomplete. Run: bash $SCRIPT_DIR/sync-profile.sh" >&2
    exit 1
  fi
  DIR="$CLONE"
  PORT="$(free_clone_port)"
  NEW_CLONE=1
  if [[ "$DRY" -eq 0 ]]; then
    echo "the primary instance is in use by session '$(claim_of "$PRIMARY_DIR")'; making clone $CLONE" >&2
    # cp -a into an existing directory makes a nested copy.
    if [[ -e "$CLONE" ]]; then
      echo "error: $CLONE exists but its Vivaldi does not run, and it cannot be deleted" >&2
      exit 1
    fi
    # The primary runs, so a file can vanish between the directory read and its copy. Then cp fails.
    # A new try reads the directory again. rsync accepts vanished files but does not make reflinks.
    COPIED=0
    for _ in 1 2 3; do
      if cp -a --reflink=auto -- "$PRIMARY_DIR" "$CLONE"; then COPIED=1; break; fi
      delete_clone "$CLONE" || exit 1
    done
    if [[ "$COPIED" -eq 0 ]]; then
      echo "error: cannot copy $PRIMARY_DIR to $CLONE" >&2
      exit 1
    fi
    # The Singleton* files name the process of the primary, and a clone must not use them.
    rm -f -- "$CLONE"/Singleton* "$CLONE/start.log" "$CLONE/DevToolsActivePort" "$CLONE/sync-complete" \
      "$CLONE/probe-targets" "$CLONE/ready"
    # The tabs of the primary must not open again in the clone.
    rm -rf -- "$CLONE/Default/Sessions" "$CLONE/Default/Sessions_Encrypted"
    printf '%s\n' "$PORT" >"$CLONE/port"
    printf '%s\n' "$SESSION" >"$CLONE/claim"
  fi
fi

if [[ "$DIR" != "$PRIMARY_DIR" && "$HEADLESS" -eq 0 ]]; then
  echo "note: $DIR is a clone. A login made there is lost when the instance stops." \
    "Make logins that must last in the primary instance." >&2
fi

if [[ "$DRY" -eq 0 ]] && copy_pid "$DIR" && [[ "$COPY_HEADLESS" -eq "$HEADLESS" ]]; then
  if [[ ! -e "$DIR/ready" ]]; then
    # A start.sh that was killed before finish_ready ended. No ab.sh command uses the instance yet.
    echo "the instance runs but is not ready; finishing the start" >&2
    if ! finish_ready; then
      echo "Stop the instance, then run start.sh again: $STOP_CMD" >&2
      exit 1
    fi
  else
    # The run that started this instance did finish_ready. A second probe here would make a probe tab,
    # and a connected agent-browser session can take that tab as its active tab.
    if ! curl -s --fail --max-time 5 "http://127.0.0.1:$PORT/json/version" >/dev/null || ! port_owned_by_copy; then
      echo "Stop the instance, then run start.sh again: $STOP_CMD" >&2
      exit 1
    fi
    close_probe_tabs
  fi
  echo "running: PID $COPY_PID, dir $DIR" >&2
  echo "CDP_PORT=$PORT"
  exit 0
fi

# The agent shell does not have these values, and the running Vivaldi environment has no WAYLAND_DISPLAY.
# DBus is needed to read the cookie and password key from KWallet.
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
WAYLAND_DISPLAY=""
for s in "$XDG_RUNTIME_DIR"/wayland-*; do
  [[ -e "$s" && "$s" != *.lock ]] || continue
  WAYLAND_DISPLAY="$(basename "$s")"
  break
done
if [[ -z "$WAYLAND_DISPLAY" ]]; then
  echo "error: no Wayland socket in $XDG_RUNTIME_DIR" >&2
  exit 1
fi
export WAYLAND_DISPLAY
export XDG_SESSION_TYPE=wayland
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"

MODE_ARGS=()
if [[ "$HEADLESS" -eq 1 ]]; then MODE_ARGS=(--headless=new --window-size=1280,2400); fi
# --disable-sync: the daily profile has Vivaldi Sync. Changes in the copy must not go to the sync account.
# about:blank: Vivaldi can start with only a page that has no URL. agent-browser ignores such a page and
# makes a new tab, which then stays blank (the same problem as "tab new"). A start URL gives a usable page.
CMD=(/usr/bin/vivaldi
  --user-data-dir="$DIR"
  --remote-debugging-port="$PORT"
  "${MODE_ARGS[@]}"
  --no-first-run --no-default-browser-check
  --disable-sync
  --ozone-platform=wayland
  --password-store=kwallet6p
  about:blank)
if [[ "$DRY" -eq 1 ]]; then
  printf '%q ' "${CMD[@]}"
  echo
  exit 0
fi

# Usage: fail <message>. A new clone that cannot start is deleted, so that the next run makes a new one.
fail() {
  echo "$1" >&2
  if [[ "$NEW_CLONE" -eq 1 ]]; then delete_clone "$DIR" || true; fi
  exit 1
}

if [[ "$DIR" == "$PRIMARY_DIR" && ! -e "$SYNC_MARKER" ]]; then
  echo "error: the profile copy in $DIR is missing or incomplete. Run: bash $SCRIPT_DIR/sync-profile.sh" >&2
  exit 1
fi

stop_copy "$DIR" || { echo "Stop it by hand, then run start.sh again." >&2; exit 1; }
rm -f -- "$DIR/ready"

if curl -s --max-time 2 "http://127.0.0.1:$PORT/json/version" >/dev/null; then
  fail "error: another program answers on port $PORT"
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
# A lock left by a copy that did not exit cleanly (reboot, OOM, SIGKILL) can name a PID that now belongs
# to another process, for example the daily Vivaldi. Chromium can kill the process that the lock names.
rm -f "$DIR"/SingletonLock "$DIR"/SingletonSocket "$DIR"/SingletonCookie
# setsid -f forks, so the browser is not a child of this script. A kill of the script process tree
# (for example a tool timeout) then does not stop the browser.
setsid -f "${CMD[@]}" >"$DIR/start.log" 2>&1 </dev/null {LOCK_FD}>&-

# The SingletonLock link appears some time after the start.
for _ in $(seq 30); do
  copy_pid "$DIR" && break
  sleep 0.5
done
# No delete_clone here: Vivaldi can still start in the directory.
if ! copy_pid "$DIR"; then
  echo "error: the Vivaldi instance did not start in 15 s. Log: $DIR/start.log" >&2
  echo "If Vivaldi starts later, stop it with: $STOP_CMD" >&2
  exit 1
fi
if ! finish_ready; then
  # This run started the instance, so stop it. An instance without CDP makes the next start.sh keep it and fail again.
  echo "Stopping the instance that this run started (PID $COPY_PID)" >&2
  stop_copy "$DIR" || { echo "Stop it by hand: $STOP_CMD" >&2; exit 1; }
  fail "error: start failed"
fi
echo "started: PID $COPY_PID, dir $DIR" >&2
echo "CDP_PORT=$PORT"
