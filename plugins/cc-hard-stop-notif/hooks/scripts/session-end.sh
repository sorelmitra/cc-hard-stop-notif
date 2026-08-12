#!/usr/bin/env bash
# SessionEnd hook: tear down this session's watcher, sweep stale pidfiles.
# Fail open -- cleanup problems must never block a session from ending.
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh disable=SC1091
. "$SCRIPT_DIR/lib.sh"
notif_init_paths

INPUT=$(cat 2>/dev/null || true)
printf '%s' "$INPUT" | jq -e . >/dev/null 2>&1 || { echo '{}'; exit 0; }

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty')
KEY=$(derive_session_key "$SESSION_ID")

if [ -n "$KEY" ]; then
  PIDFILE=$(pidfile_for "$KEY")
  if [ -e "$PIDFILE" ]; then
    read -r phase pid _ < "$PIDFILE" 2>/dev/null || phase=""
    # Kill only on verified identity: a reused pid is not our watcher. The
    # trailing space matches the key as a whole argument, or key "abc"
    # would kill the watcher of key "abc2".
    if [ "$phase" = "running" ] && process_matches "$pid" "watcher.sh $KEY "; then
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "$PIDFILE"
  fi
fi

# Other sessions' leftovers: age-gate the sweep so a live claim or watcher
# (crashed SessionEnd, resumed session) is never swept by a younger session.
NOW=$(date +%s)
for pf in "$NOTIF_ROOT"/watcher.*.pid; do
  [ -f "$pf" ] || continue
  age=$((NOW - $(file_mtime "$pf")))
  [ "$age" -gt "$(idle_max)" ] || [ "$age" -lt 0 ] || continue
  pf_key=${pf##*/watcher.}
  pf_key=${pf_key%.pid}
  if pidfile_stale "$pf" "$pf_key"; then
    rm -f "$pf"
  fi
done

echo '{}'
exit 0
