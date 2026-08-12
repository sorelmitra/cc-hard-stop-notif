#!/usr/bin/env bash
# Per-session transcript watcher: rings the notifier for each hard-stop
# record appended after the start offset. Spawned detached by
# session-start.sh.
# Usage: watcher.sh <key> <transcript> <start-byte-offset> <harness-pid>
#        <notify-cmd> <filter> <sound> <text>
set -u

# Byte-accurate ${#var}: offsets are counted in bytes and the transcript
# carries multibyte UTF-8.
export LC_ALL=C

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh disable=SC1091
. "$SCRIPT_DIR/lib.sh"
notif_init_paths

KEY="${1:-}"
TRANSCRIPT="${2:-}"
OFFSET="${3:-0}"
HARNESS_PID="${4:-}"
NOTIFY_CMD="${5:-}"
FILTER="${6:-}"
SOUND="${7:-Purr}"
TEXT="${8:-}"

[ -n "$KEY" ] && [ -n "$TRANSCRIPT" ] && [ -n "$NOTIFY_CMD" ] || exit 0
case "$OFFSET" in ''|*[!0-9]*) OFFSET=0 ;; esac

PIDFILE=$(pidfile_for "$KEY")
TRANSCRIPT_SEEN=false
START_EPOCH=$(date +%s)

b64_decode() { base64 -d 2>/dev/null || base64 --decode 2>/dev/null; }

# Another process owns the session (or nobody does) -- stand down. The
# claiming phase is tolerated inside its grace window: the spawning hook has
# not rewritten the file to this watcher's pid yet.
pidfile_says_go() {
  local phase pid epoch now age
  read -r phase pid epoch _ < "$PIDFILE" 2>/dev/null || return 1
  case "$phase" in
    running) [ "$pid" = "$$" ] ;;
    claiming)
      case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
      now=$(date +%s)
      age=$((now - epoch))
      [ "$age" -le "$(claim_grace)" ] && [ "$age" -ge 0 ]
      ;;
    *) return 1 ;;
  esac
}

ring() { # message
  local msg text
  msg="$1"
  if [ -n "$FILTER" ]; then
    printf '%s' "$msg" | grep -E -q -- "$FILTER" || return 0
  fi
  text="$TEXT"
  if [ -z "$text" ]; then
    text="hard stop: $(printf '%s' "$msg" | head -n 1)"
  fi
  ( "$NOTIFY_CMD" "$SOUND" "$text" </dev/null >/dev/null 2>&1 & ) || true
}

# Only the bytes appended since the last poll are read; complete lines are
# consumed, a trailing partial line waits for the next poll. The sentinel
# byte survives command substitution's newline stripping.
consume_new_lines() {
  local size chunk partial complete matches b
  size=$(wc -c < "$TRANSCRIPT" 2>/dev/null | tr -d '[:space:]')
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  if [ "$size" -lt "$OFFSET" ]; then
    OFFSET=$size
    return 0
  fi
  [ "$size" -gt "$OFFSET" ] || return 0
  chunk=$(tail -c +"$((OFFSET + 1))" "$TRANSCRIPT" 2>/dev/null; printf x)
  chunk=${chunk%x}
  partial=${chunk##*$'\n'}
  complete=${chunk%"$partial"}
  [ -n "$complete" ] || return 0
  OFFSET=$((OFFSET + ${#complete}))
  matches=$(printf '%s' "$complete" | jq -Rr 'try (fromjson
      | select(.type == "attachment"
          and (.attachment.type // "") == "hook_stopped_continuation"
          and (.isSidechain != true))
      | .attachment.message // "" | @base64) catch empty' 2>/dev/null)
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    ring "$(printf '%s' "$b" | b64_decode)"
  done <<EOF
$matches
EOF
}

while :; do
  pidfile_says_go || exit 0

  if [ -n "$HARNESS_PID" ]; then
    process_matches "$HARNESS_PID" claude || exit 0
  fi

  if [ -f "$TRANSCRIPT" ]; then
    TRANSCRIPT_SEEN=true
    if [ -z "$HARNESS_PID" ]; then
      now=$(date +%s)
      idle=$((now - $(file_mtime "$TRANSCRIPT")))
      [ "$idle" -le "$(idle_max)" ] || exit 0
    fi
    consume_new_lines
  elif [ "$TRANSCRIPT_SEEN" = "true" ]; then
    exit 0
  elif [ -z "$HARNESS_PID" ]; then
    # No harness to watch and no transcript ever seen: without this age
    # limit a session killed before transcript creation leaks the watcher.
    now=$(date +%s)
    [ $((now - START_EPOCH)) -le "$(idle_max)" ] || exit 0
  fi

  sleep "$(poll_interval)"
done
