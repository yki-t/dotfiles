#!/usr/bin/env bash
# Usage: ab.sh --session <name> <agent-browser arguments...>
#        ab.sh --session <name> newtab <url>
# Run agent-browser against the shared Vivaldi instance, on the current tab of the session.
# newtab opens <url> in a new tab through CDP, prints its id and url, and makes it the
# current tab of the session. tab <n> and tab close <n> accept only a tab that the session opened.
# The current tab is the last selected or opened tab of the session that still exists.
# tab close [<n>] closes the tab through CDP, not through agent-browser.
# The agent-browser daemon reconnects to any browser on its --cdp port when its connection is dead, so refuse
# when the session has no claim on a running instance.
# Exit 2: usage error. Exit 3: no page command ran, because the session has no claim on a running
# instance, the instance is still starting, the session has no such tab of its own, its current tab has no
# url yet or does not answer, agent-browser did not select it, or dialog accept|dismiss found no dialog that
# only the current tab has. To look for the tab, ab.sh can select other tabs in the daemon.
set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/common.sh"

usage() {
  echo "usage: $0 --session <name> <agent-browser arguments...> | newtab <url>" >&2
  echo "Do not pass --session, --cdp, --auto-connect, -p or --provider in the agent-browser arguments." >&2
  echo "Put the agent-browser command first. Do not run close, quit, exit, connect, frame, cookies clear or tab new." >&2
  echo "tab accepts only: tab, tab list, tab <n>, tab close, tab close <n>." >&2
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

# agent-browser takes the first word that is not a flag or a flag value as the command, and flags can come
# between the words of tab. So the checks of the command and of the tab index read fixed positions, and
# any other form is refused.
case "$1" in
  # frame: agent-browser 0.19.0 stores the frame but no command reads it.
  -* | close | quit | exit | connect | frame) usage ;;
  # cookies clear clears the cookies of the shared profile for all sessions.
  cookies) [[ " $* " != *" clear "* ]] || usage ;;
  newtab) [[ $# -eq 2 && -n "$2" ]] || usage ;;
  tab)
    # agent-browser reads the index as a decimal i32 ("010" is 10, "+1" is 1). bash reads "010" as octal.
    n_re='^(0|[1-9][0-9]{0,3})$'
    [[ $# -eq 1 || ( $# -eq 2 && ( "$2" == list || "$2" == close || "$2" =~ $n_re ) ) \
      || ( $# -eq 3 && "$2" == close && "$3" =~ $n_re ) ]] || usage
    ;;
esac

rc=0
session_port "$SESSION" || rc=$?
if [[ "$rc" -eq 2 ]]; then
  echo "error: the Vivaldi instance is still starting (no ready file). Wait for start.sh to finish, or run: bash $SCRIPT_DIR/start.sh --session $SESSION" >&2
  exit 3
elif [[ "$rc" -ne 0 ]]; then
  echo "error: session '$SESSION' has no claim on a running Vivaldi instance. Run: bash $SCRIPT_DIR/start.sh --session $SESSION" >&2
  exit 3
fi

take_tab_lock
TABS_FILE="$TABS_DIR/$SESSION"
# The lock fd must not go to agent-browser: the daemon that its first call starts lives on and keeps the lock.
ab() { agent-browser --session "$SESSION" --cdp "$SESSION_PORT" "$@" {TAB_LOCK_FD}>&- </dev/null; }

if [[ "$1" == newtab ]]; then
  # A dialog that opens before the daemon attaches to a tab cannot be closed (see dialog below). The daemon
  # attaches to a new tab at the start of its next command. So open about:blank, run one daemon command, and
  # then load <url>.
  if ! tid="$(curl -sS --fail --max-time 10 -X PUT "http://127.0.0.1:$SESSION_PORT/json/new?about:blank" \
      | jq -er 'select(.id | type == "string" and length > 0) | .id')"; then
    echo "error: CDP /json/new on port $SESSION_PORT gave no tab id" >&2
    exit 1
  fi
  mkdir -p "$TABS_DIR"
  printf '%s\n' "$tid" >>"$TABS_FILE"
  ab tab >/dev/null 2>&1 || true
  if ! timeout 10 node - "$SESSION_PORT" "$tid" "$2" >/dev/null 2>&1 <<'JS'; then
;(async () => {
  const [port, targetId, url] = process.argv.slice(2)
  const v = await (await fetch(`http://127.0.0.1:${port}/json/version`, { signal: AbortSignal.timeout(2000) })).json()
  const ws = new WebSocket(v.webSocketDebuggerUrl)
  let id = 0
  const pend = {}
  const send = (method, params, sessionId) => new Promise(r => { pend[++id] = r; ws.send(JSON.stringify({ id, method, params, sessionId })) })
  ws.onmessage = e => { const m = JSON.parse(e.data); if (m.id && pend[m.id]) pend[m.id](m) }
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j })
  const a = await send('Target.attachToTarget', { targetId, flatten: true })
  const r = await send('Page.navigate', { url }, a.result.sessionId)
  process.exit(r.result && !r.result.errorText ? 0 : 1)
})().catch(() => process.exit(1))
JS
    echo "error: CDP Page.navigate to $2 in tab $tid failed" >&2
    exit 1
  fi
  printf 'id: %s\nurl: %s\n' "$tid" "$2"
  exit 0
fi

# tab and tab list act on no page, and the agent needs them also when the lookup below fails.
if [[ "$1" == tab && ( $# -eq 1 || "$2" == list ) ]]; then
  ab "$@"
  exit
fi

# agent-browser cannot select a tab by id, and its tab list has no ids. Its index order is not always the
# order of Target.getTargets, and /json/list has the most recently active tab first. So put a random value
# in each tab of the session through CDP by tab id, and read it through the daemon.
# The page can read the value, but the value is new for each run and a match also needs a recorded tab id.
NONCE="$(od -An -N8 -tx8 /dev/urandom | tr -d ' \n')"

# Usage: mark_tabs <probe> <id>... Sets window.__abNonce to <NONCE>:<id> in each tab <id>. For each page
# target in the order of Target.getTargets, prints "<id> <listed> <answers>": listed is 1 when agent-browser
# lists it (it has a url), answers is 0 when it did not answer Runtime.evaluate in 2 s. With <probe> 0, only
# the tabs <id> are asked.
mark_tabs() {
  timeout 20 node - "$SESSION_PORT" "$NONCE" "$@" 2>/dev/null <<'JS' || { echo "error: CDP request on port $SESSION_PORT failed" >&2; return 1; }
;(async () => {
  const [port, nonce, probe, ...mine] = process.argv.slice(2)
  const v = await (await fetch(`http://127.0.0.1:${port}/json/version`, { signal: AbortSignal.timeout(2000) })).json()
  const ws = new WebSocket(v.webSocketDebuggerUrl)
  let id = 0
  const pend = {}
  const send = (method, params, sessionId) => new Promise(r => { pend[++id] = r; ws.send(JSON.stringify({ id, method, params, sessionId })) })
  const within = (p, ms) => Promise.race([p, new Promise(r => setTimeout(r, ms))])
  ws.onmessage = e => { const m = JSON.parse(e.data); if (m.id && pend[m.id]) pend[m.id](m) }
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j })
  const t = await within(send('Target.getTargets', {}), 2000)
  for (const x of t.result.targetInfos.filter(x => x.type === 'page' || x.type === 'webview')) {
    const own = mine.includes(x.targetId)
    let answers = 1
    if (own || probe === '1') {
      const a = await within(send('Target.attachToTarget', { targetId: x.targetId, flatten: true }), 2000)
      const expression = own ? `window.__abNonce = ${JSON.stringify(nonce + ':' + x.targetId)}` : '1'
      const r = a && a.result && await within(send('Runtime.evaluate', { expression }, a.result.sessionId), 2000)
      answers = r && r.result ? 1 : 0
    }
    // agent-browser lists only targets with a url.
    console.log(`${x.targetId} ${x.url ? 1 : 0} ${answers}`)
  }
  process.exit(0)
})().catch(() => process.exit(1))
JS
}

DIALOG=0
if [[ "$1" == dialog && ( "${2:-}" == accept || "${2:-}" == dismiss ) ]]; then DIALOG=1; fi
RECORDED=()
if [[ -e "$TABS_FILE" ]]; then mapfile -t RECORDED <"$TABS_FILE"; fi

# Usage: probe <0|1>. Runs mark_tabs on the recorded tabs and sets EXISTS, IDS and SILENT.
probe() {
  local out tid listed answers
  out="$(mark_tabs "$1" "${RECORDED[@]}")" || exit 1
  EXISTS=() IDS=() SILENT=()
  while read -r tid listed answers; do
    [[ -n "$tid" ]] || continue
    EXISTS[$tid]=1
    if [[ "$listed" == 1 ]]; then IDS+=("$tid"); fi
    if [[ "$answers" == 0 ]]; then SILENT+=("$tid"); fi
  done <<<"$out"
}
declare -A EXISTS=()
probe "$DIALOG"

# Usage: tab_index <id>. Prints the index of the tab id in IDS. Returns 1 when agent-browser does not list it.
tab_index() {
  local i
  for i in "${!IDS[@]}"; do
    if [[ "${IDS[$i]}" == "$1" ]]; then printf '%s\n' "$i"; return 0; fi
  done
  return 1
}

declare -A seen=()
kept=()
for (( i = ${#RECORDED[@]} - 1; i >= 0; i-- )); do
  r="${RECORDED[$i]}"
  [[ -n "$r" && -z "${seen[$r]:-}" && -n "${EXISTS[$r]:-}" ]] || continue
  seen[$r]=1
  kept=("$r" "${kept[@]}")
done
if [[ ${#kept[@]} -eq 0 ]]; then
  rm -f -- "$TABS_FILE"
  echo "error: session '$SESSION' has no open tab of its own. Run: bash $SCRIPT_DIR/ab.sh --session $SESSION newtab <url>" >&2
  exit 3
fi
printf '%s\n' "${kept[@]}" >"$TABS_FILE"
current="${kept[-1]}"

# Usage: close_tab <id>. agent-browser closes a tab by index, and its CLI sends a command again after a read
# timeout. The second send can close the tab that took that index, also a tab of another session.
# /json/close only starts the close, so wait until the tab is gone before the record changes.
close_tab() {
  local k r list rest=()
  if ! curl -s -o /dev/null --fail --max-time 5 "http://127.0.0.1:$SESSION_PORT/json/close/$1"; then
    echo "error: CDP /json/close/$1 on port $SESSION_PORT failed" >&2
    exit 1
  fi
  for (( k = 0; k < 20; k++ )); do
    if list="$(curl -s --fail --max-time 2 "http://127.0.0.1:$SESSION_PORT/json/list")" \
        && ! jq -e --arg id "$1" 'any(.[]; .id == $id)' <<<"$list" >/dev/null; then
      for r in "${kept[@]}"; do [[ "$r" == "$1" ]] || rest+=("$r"); done
      printf '%s\n' "${rest[@]}" >"$TABS_FILE"
      echo "closed: $1"
      exit 0
    fi
    sleep 0.1
  done
  echo "error: tab $1 is still open 2 s after the close request, for example because of a beforeunload dialog" >&2
  exit 1
}
if [[ "$1 ${2:-}" == "tab close" && $# -eq 2 ]]; then close_tab "$current"; fi

if ! tab_index "$current" >/dev/null; then
  echo "error: tab $current of session '$SESSION' has no url yet. No command ran. Run the command again." >&2
  exit 3
fi

# Usage: owner_here. Prints the id of the session tab that the daemon is on, from the value that mark_tabs set.
owner_here() {
  local v r
  v="$(ab eval 'window.__abNonce' --json 2>/dev/null | jq -er '.data.result | strings' 2>/dev/null)" || return 1
  [[ "$v" =~ ^$NONCE:([A-Za-z0-9]+)$ ]] || return 1
  for r in "${kept[@]}"; do
    if [[ "$r" == "${BASH_REMATCH[1]}" ]]; then printf '%s\n' "$r"; return 0; fi
  done
  return 1
}

# One agent-browser call can wait 30 s, and other sessions wait at most 200 s for tab.lock. So a lookup stops
# 60 s after its start, checked before each agent-browser call.
# Usage: owner_at <index>. Selects the tab <index> in the daemon, then runs owner_here.
# tab <index> clears the refs of the last snapshot, also when the daemon is on that tab already.
owner_at() {
  (( SECONDS - t0 < 60 )) && ab tab "$1" >/dev/null 2>&1 && (( SECONDS - t0 < 60 )) && owner_here
}
is_current_at() { [[ "$(owner_at "$1" || true)" == "$current" ]]; }

# Usage: is_silent_at <index>. Returns 0 when tab <index> in the daemon does not answer. The daemon is then
# on that tab: tab <index> sets the index before Page.enable fails after 30 s.
is_silent_at() {
  local out
  (( SECONDS - t0 < 60 )) || return 1
  out="$(ab tab "$1" 2>&1)" && return 1
  [[ "$out" == *"timed out: Page.enable"* ]]
}

# Usage: search <check>. Runs "<check> <index>" on candidate indices until it returns 0, and saves the index.
# A run saves the index after each tried index, so that the next run tries other indices when a slow tab
# uses up the time limit.
search() {
  local state saved k i n=${#IDS[@]} tries=()
  local -A tried=()
  read -r state saved 2>/dev/null <"$TABS_FILE.index" || state=""
  if ! [[ "${saved:-}" =~ ^(0|[1-9][0-9]{0,3})$ ]] || (( saved >= n )); then state="" saved=0; fi
  if [[ "$state" != next ]]; then tries=("$saved" $(( n - 1 )) "$(tab_index "$current")"); saved=0; fi
  for (( k = 0; k < n; k++ )); do tries+=($(( (saved + k) % n ))); done
  t0=$SECONDS
  for i in "${tries[@]}"; do
    [[ -z "${tried[$i]:-}" ]] || continue
    tried[$i]=1
    (( SECONDS - t0 < 60 )) || return 1
    if "$1" "$i"; then printf 'found %s\n' "$i" >"$TABS_FILE.index"; return 0; fi
    printf 'next %s\n' $(( (i + 1) % n )) >"$TABS_FILE.index"
  done
  return 1
}

# A dialog stops Runtime.evaluate in its tab, so the value of mark_tabs cannot be read there. A new CDP
# session cannot close a dialog that opened before it attached ("No dialog is showing"), but the daemon can.
# agent-browser dialog acts on the active tab of the daemon. So put the daemon on a tab that does not answer,
# and send the dialog command only while the current tab is the only tab that does not answer.
if [[ "$DIALOG" -eq 1 ]]; then
  if [[ "${SILENT[*]}" == "$current" ]] && search is_silent_at && probe 1 && [[ "${SILENT[*]}" == "$current" ]]; then
    ab "$@"
    exit
  fi
  echo "error: dialog accept|dismiss needs a dialog in tab $current of session '$SESSION' and in no other tab," \
    "and agent-browser on that tab. No dialog command ran. Run it again, or close the tab with tab close." >&2
  exit 3
fi

if [[ " ${SILENT[*]} " == *" $current "* ]]; then
  echo "error: tab $current of session '$SESSION' does not answer: it is loading or busy, or a dialog is open." \
    "No command ran. Run the command again, run dialog accept or dialog dismiss, or close the tab with tab close." >&2
  exit 3
fi

n=""
if [[ "$1" == tab && $# -ge 2 && "${!#}" =~ ^[0-9]+$ ]]; then n="${!#}"; fi
if [[ -n "$n" ]]; then
  t0=$SECONDS
  owner="$(owner_at "$n")" || owner=""
  if [[ -z "$owner" ]]; then
    echo "error: tab $n is not a tab that session '$SESSION' opened with newtab" >&2
    exit 3
  fi
  if [[ "$2" == close ]]; then close_tab "$owner"; fi
  others=()
  for r in "${kept[@]}"; do [[ "$r" == "$owner" ]] || others+=("$r"); done
  printf '%s\n' "${others[@]}" "$owner" >"$TABS_FILE"
  printf 'found %s\n' "$n" >"$TABS_FILE.index"
  echo "selected: $owner"
  exit 0
fi

# After a run that stopped at the time limit, the daemon can be on a tab that does not answer.
read -r state _ 2>/dev/null <"$TABS_FILE.index" || state=""
if { [[ "$state" == next ]] || [[ "$(owner_here || true)" != "$current" ]]; } && ! search is_current_at; then
  echo "error: agent-browser did not select tab $current of session '$SESSION'. No page command ran. Run the command again." >&2
  exit 3
fi
ab "$@"
