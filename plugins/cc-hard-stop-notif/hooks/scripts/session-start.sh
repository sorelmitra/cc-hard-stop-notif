#!/usr/bin/env bash
# SessionStart hook: claim the session, then hand off to a detached watcher.
# Fail open everywhere -- this hook must never break or delay a session.
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh disable=SC1091
. "$SCRIPT_DIR/lib.sh"
notif_init_paths

INPUT=$(cat 2>/dev/null || true)

# Everything downstream needs jq; disable loudly, not silently.
if ! command -v jq >/dev/null 2>&1; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"cc-hard-stop-notif: jq is required but not installed; the plugin is disabled. Install jq to enable hard-stop notifications."}}'
  exit 0
fi

printf '%s' "$INPUT" | jq -e . >/dev/null 2>&1 || { echo '{}'; exit 0; }

settings_load
[ -n "$NOTIFY_CMD" ] || { echo '{}'; exit 0; }

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty')
TRANSCRIPT=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty')
KEY=$(derive_session_key "$SESSION_ID")
if [ -z "$KEY" ] || [ -z "$TRANSCRIPT" ]; then
  echo '{}'; exit 0
fi

PIDFILE=$(pidfile_for "$KEY")
if [ -e "$PIDFILE" ]; then
  if pidfile_stale "$PIDFILE" "$KEY"; then
    rm -f "$PIDFILE"
  else
    echo '{}'; exit 0
  fi
fi

# Atomic claim: noclobber creation is the mutual exclusion; the losing
# concurrent hook exits here.
if ! (set -o noclobber; printf 'claiming %s %s\n' "$$" "$(date +%s)" > "$PIDFILE") 2>/dev/null; then
  echo '{}'; exit 0
fi

# Boundary for the watcher: bytes present at claim time are history (resume
# replay); everything after must ring.
START_OFFSET=$(wc -c < "$TRANSCRIPT" 2>/dev/null | tr -d '[:space:]')
case "$START_OFFSET" in ''|*[!0-9]*) START_OFFSET=0 ;; esac

# Nearest `claude` ancestor: the hook's direct parent can be a transient
# shell, so walk up. Empty when not found; the watcher then falls back to
# transcript-idle expiry.
harness_pid() {
  local pid cmd base i
  pid=$PPID
  i=0
  while [ "$pid" -gt 1 ] && [ "$i" -lt 15 ]; do
    cmd=$(ps -p "$pid" -o command= 2>/dev/null) || break
    # Parameter expansion, not basename(1): argv[0] of a login shell starts
    # with a dash ("-zsh"), which basename rejects as an option.
    base=${cmd%% *}
    base=${base##*/}
    case "$base" in
      claude|claude-*) printf '%s' "$pid"; return 0 ;;
    esac
    pid=$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d '[:space:]') || break
    case "$pid" in ''|*[!0-9]*) break ;; esac
    i=$((i + 1))
  done
  printf ''
}
HARNESS_PID=$(harness_pid)

# All fds detached so the harness never waits on the watcher's pipes.
"$SCRIPT_DIR/watcher.sh" "$KEY" "$TRANSCRIPT" "$START_OFFSET" "$HARNESS_PID" \
  "$NOTIFY_CMD" "$FILTER" "$SOUND" "$TEXT" </dev/null >/dev/null 2>&1 &
WATCHER_PID=$!
disown "$WATCHER_PID" 2>/dev/null || true

if ! pidfile_write_atomic "$PIDFILE" "running $WATCHER_PID $(date +%s)"; then
  kill "$WATCHER_PID" 2>/dev/null || true
  rm -f "$PIDFILE"
fi

echo '{}'
exit 0
