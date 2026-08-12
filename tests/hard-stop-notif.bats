#!/usr/bin/env bats

load helpers

setup() { setup_env; }
teardown() { teardown_env; }

@test "hard-stop line rings exactly once" {
  seed_transcript
  settings_notify
  run_start
  append_hard_stop
  wait_for_rings 1
  settle
  [ "$(ring_count)" -eq 1 ]
}

@test "entry missing isSidechain rings" {
  seed_transcript
  settings_notify
  run_start
  append_jq 'del(.isSidechain)'
  wait_for_rings 1
}

@test "non-hard-stop and sidechain lines never ring" {
  seed_transcript
  settings_notify
  run_start
  cat "$FIXTURES/other-lines.jsonl" >> "$TRANSCRIPT"
  append_jq '.isSidechain = true'
  settle
  [ "$(ring_count)" -eq 0 ]
}

@test "lines before the recorded start offset never ring" {
  seed_transcript
  append_hard_stop
  settings_notify
  run_start
  settle
  [ "$(ring_count)" -eq 0 ]
}

@test "hard stop appended right after the claim rings once" {
  seed_transcript
  settings_notify
  run_start
  append_hard_stop
  cat "$FIXTURES/other-lines.jsonl" >> "$TRANSCRIPT"
  wait_for_rings 1
  settle
  [ "$(ring_count)" -eq 1 ]
}

@test "filter honored" {
  seed_transcript
  settings_notify '{filter: "HUMAN REVIEW"}'
  run_start
  append_jq '.attachment.message = "codex: something else entirely"'
  settle
  [ "$(ring_count)" -eq 0 ]
  append_hard_stop
  wait_for_rings 1
}

@test "configured sound and text reach the notifier arguments" {
  seed_transcript
  settings_notify '{sound: "Glass", text: "custom ring text"}'
  run_start
  append_hard_stop
  wait_for_rings 1
  grep -q '^Glass|custom ring text$' "$RINGS"
}

@test "default text is the hard-stop message first line, default sound Purr" {
  seed_transcript
  settings_notify
  run_start
  append_hard_stop
  wait_for_rings 1
  head -n 1 "$RINGS" | grep -q '^Purr|hard stop: codex-inspect: the first inspection'
}

@test "tilde-prefixed notifyCommand expands to HOME" {
  export HOME="$TESTDIR/home"
  mkdir -p "$HOME/bin"
  cp "$NOTIFY" "$HOME/bin/notify.sh"
  seed_transcript
  write_settings '{"notifyCommand": "~/bin/notify.sh"}'
  run_start
  append_hard_stop
  wait_for_rings 1
}

@test "relative notifyCommand disables the plugin" {
  seed_transcript
  write_settings '{"notifyCommand": "bin/notify.sh"}'
  run_start
  [ ! -e "$(pidfile)" ]
}

@test "empty notifyCommand spawns nothing" {
  seed_transcript
  write_settings '{}'
  run_start
  [ ! -e "$(pidfile)" ]
}

@test "concurrent SessionStart claims spawn one watcher" {
  seed_transcript
  settings_notify
  run_start &
  run_start &
  wait
  settle
  [ "$(watchers_for_key)" -eq 1 ]
  append_hard_stop
  wait_for_rings 1
  settle
  [ "$(ring_count)" -eq 1 ]
}

@test "claiming-phase pidfile inside its grace window is never removed" {
  seed_transcript
  settings_notify
  dead=$(certainly_dead_pid)
  printf 'claiming %s %s\n' "$dead" "$(date +%s)" > "$(pidfile)"
  before=$(cat "$(pidfile)")
  run_start
  [ "$(cat "$(pidfile)")" = "$before" ]
  [ "$(watchers_for_key)" -eq 0 ]
}

@test "claiming-phase pidfile past its grace window is reclaimed" {
  export CC_HSN_CLAIM_GRACE=1
  seed_transcript
  settings_notify
  dead=$(certainly_dead_pid)
  printf 'claiming %s %s\n' "$dead" "$(date +%s)" > "$(pidfile)"
  sleep 2.2
  run_start
  grep -q '^running ' "$(pidfile)"
}

@test "reused pidfile pid is treated as stale and never killed" {
  seed_transcript
  settings_notify
  sleep 30 &
  bystander=$!
  printf 'running %s %s\n' "$bystander" "$(date +%s)" > "$(pidfile)"
  run_end
  kill -0 "$bystander"
  [ ! -e "$(pidfile)" ]
  printf 'running %s %s\n' "$bystander" "$(date +%s)" > "$(pidfile)"
  run_start
  grep -q '^running ' "$(pidfile)"
  [ "$(watcher_pid)" != "$bystander" ]
  kill -0 "$bystander"
  kill "$bystander" 2>/dev/null || true
}

@test "dead harness pid ends the watcher" {
  seed_transcript
  cat > "$TESTDIR/claude" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$TESTDIR/claude"
  "$TESTDIR/claude" &
  fake_harness=$!
  printf 'claiming %s %s\n' "$$" "$(date +%s)" > "$(pidfile)"
  bash "$WATCHER" sess-hsn "$TRANSCRIPT" 0 "$fake_harness" "$NOTIFY" "" Purr "" &
  wpid=$!
  printf 'running %s %s\n' "$wpid" "$(date +%s)" > "$(pidfile)"
  settle
  kill -0 "$wpid"
  kill "$fake_harness" 2>/dev/null || true
  wait "$fake_harness" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$wpid" 2>/dev/null || break
    sleep 0.2
  done
  ! kill -0 "$wpid" 2>/dev/null
}

@test "failing notifier does not kill the watcher" {
  write_notifier 1
  seed_transcript
  settings_notify
  run_start
  append_hard_stop
  wait_for_rings 1
  append_hard_stop
  wait_for_rings 2
  kill -0 "$(watcher_pid)"
}

@test "missing jq disables the plugin with a visible message" {
  seed_transcript
  settings_notify
  bindir="$TESTDIR/nojq-bin"
  mkdir -p "$bindir"
  for tool in bash cat dirname mkdir; do
    ln -s "$(command -v "$tool")" "$bindir/$tool"
  done
  out=$(start_input | PATH="$bindir" bash "$START_HOOK")
  printf '%s' "$out" | grep -q "jq is required"
  [ ! -e "$(pidfile)" ]
}

@test "watcher expires when the transcript never appears" {
  export CC_HSN_IDLE_MAX=1
  printf 'claiming %s %s\n' "$$" "$(date +%s)" > "$(pidfile)"
  bash "$WATCHER" sess-hsn "$TESTDIR/never.jsonl" 0 "" "$NOTIFY" "" Purr "" &
  wpid=$!
  printf 'running %s %s\n' "$wpid" "$(date +%s)" > "$(pidfile)"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    kill -0 "$wpid" 2>/dev/null || break
    sleep 0.2
  done
  ! kill -0 "$wpid" 2>/dev/null
}

@test "session-end for a prefix key does not kill the sibling watcher" {
  seed_transcript
  printf 'claiming %s %s\n' "$$" "$(date +%s)" > "$(pidfile sess-hsn2)"
  bash "$WATCHER" sess-hsn2 "$TRANSCRIPT" 0 "" "$NOTIFY" "" Purr "" &
  victim=$!
  printf 'running %s %s\n' "$victim" "$(date +%s)" > "$(pidfile sess-hsn2)"
  printf 'running %s %s\n' "$victim" "$(date +%s)" > "$(pidfile)"
  run_end
  kill -0 "$victim"
  [ ! -e "$(pidfile)" ]
  kill "$victim" 2>/dev/null || true
}
