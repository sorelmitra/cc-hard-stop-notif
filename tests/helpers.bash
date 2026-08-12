# Shared helpers for the cc-hard-stop-notif test suite.

setup_env() {
  TESTDIR=$(cd "$(mktemp -d)" && pwd -P)

  # Isolate all persistent plugin state from the developer's machine.
  export CLAUDE_CONFIG_DIR="$TESTDIR/config"
  mkdir -p "$CLAUDE_CONFIG_DIR"
  NOTIF_ROOT="$CLAUDE_CONFIG_DIR/cc-hard-stop-notif"
  mkdir -p "$NOTIF_ROOT"

  export CC_HSN_POLL_INTERVAL=0.1
  unset CC_HSN_CLAIM_GRACE CC_HSN_IDLE_MAX 2>/dev/null || true

  PLUGIN_DIR="$BATS_TEST_DIRNAME/../plugins/cc-hard-stop-notif"
  START_HOOK="$PLUGIN_DIR/hooks/scripts/session-start.sh"
  END_HOOK="$PLUGIN_DIR/hooks/scripts/session-end.sh"
  WATCHER="$PLUGIN_DIR/hooks/scripts/watcher.sh"
  FIXTURES="$BATS_TEST_DIRNAME/fixtures"

  TRANSCRIPT="$TESTDIR/transcript.jsonl"
  RINGS="$TESTDIR/rings.log"
  NOTIFY="$TESTDIR/notify.sh"
  write_notifier 0
  HARD_STOP_LINE=$(cat "$FIXTURES/hard-stop.jsonl")
}

teardown_env() {
  # Watchers carry the test transcript path in their argv.
  pkill -f "watcher.sh .*$TESTDIR" 2>/dev/null || true
  rm -rf "$TESTDIR"
}

write_notifier() { # exit-code
  cat > "$NOTIFY" <<SH
#!/usr/bin/env bash
printf '%s|%s\n' "\$1" "\$2" >> "$RINGS"
exit ${1:-0}
SH
  chmod +x "$NOTIFY"
}

write_settings() { printf '%s\n' "$1" > "$NOTIF_ROOT/settings.json"; }

# settings_notify [extra-jq-object]
settings_notify() {
  local extra="${1:-}"
  [ -n "$extra" ] || extra='{}'
  write_settings "$(jq -nc --arg cmd "$NOTIFY" "{notifyCommand: \$cmd} + $extra")"
}

seed_transcript() { cat "$FIXTURES/other-lines.jsonl" > "$TRANSCRIPT"; }

start_input() { # [session_id]
  jq -nc --arg sid "${1:-sess-hsn}" --arg tp "$TRANSCRIPT" \
    '{hook_event_name:"SessionStart", source:"startup",
      session_id:$sid, transcript_path:$tp}'
}

run_start() { start_input "${1:-sess-hsn}" | bash "$START_HOOK"; }

end_input() { # [session_id]
  jq -nc --arg sid "${1:-sess-hsn}" \
    '{hook_event_name:"SessionEnd", reason:"other", session_id:$sid}'
}

run_end() { end_input "${1:-sess-hsn}" | bash "$END_HOOK"; }

pidfile() { echo "$NOTIF_ROOT/watcher.${1:-sess-hsn}.pid"; }

watcher_pid() { awk '$1=="running"{print $2}' "$(pidfile "${1:-sess-hsn}")" 2>/dev/null; }

watchers_for_key() { pgrep -f "watcher.sh ${1:-sess-hsn} " 2>/dev/null | grep -c . || true; }

append_hard_stop() { printf '%s\n' "$HARD_STOP_LINE" >> "$TRANSCRIPT"; }

append_jq() { # jq-program applied to the hard-stop fixture line
  jq -c "$1" "$FIXTURES/hard-stop.jsonl" >> "$TRANSCRIPT"
}

ring_count() {
  if [ -f "$RINGS" ]; then grep -c . "$RINGS" || true; else echo 0; fi
}

# wait_for_rings <n> [tries-of-100ms]
wait_for_rings() {
  local want="$1" tries="${2:-50}" i=0
  while [ "$(ring_count)" -lt "$want" ]; do
    [ "$i" -lt "$tries" ] || return 1
    sleep 0.1
    i=$((i + 1))
  done
}

# Long enough for several watcher polls; used before negative assertions.
settle() { sleep 0.6; }

# certainly_dead_pid: a pid that just exited, so it is real but not running.
certainly_dead_pid() {
  ( sleep 0.01 ) &
  local p=$!
  wait "$p" 2>/dev/null || true
  echo "$p"
}
