# shellcheck shell=bash
# shellcheck disable=SC2034  # globals here are consumed by the sourcing scripts
# Shared plumbing for the cc-hard-stop-notif plugin: paths, settings, session
# keys, pidfile lifecycle.

notif_init_paths() {
  umask 077
  NOTIF_ROOT="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cc-hard-stop-notif"
  SETTINGS_FILE="$NOTIF_ROOT/settings.json"
  mkdir -p "$NOTIF_ROOT" 2>/dev/null || true
}

pidfile_for() { printf '%s/watcher.%s.pid' "$NOTIF_ROOT" "$1"; }

# Test knobs; production always runs the defaults.
poll_interval() { printf '%s' "${CC_HSN_POLL_INTERVAL:-1}"; }
claim_grace() { printf '%s' "${CC_HSN_CLAIM_GRACE:-30}"; }
idle_max() { printf '%s' "${CC_HSN_IDLE_MAX:-86400}"; }

hash_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

# Same semantics as codex-inspect's derive_session_key so both plugins name
# per-session files the same way for the same session id.
derive_session_key() {
  local raw_id safe_id
  raw_id="$1"
  safe_id=$(printf '%s' "$raw_id" | tr -cd 'A-Za-z0-9._-')
  if [ -z "$raw_id" ]; then
    printf ''
  elif [ "$safe_id" = "$raw_id" ] && [ "${#raw_id}" -le 64 ]; then
    printf '%s' "$raw_id"
  else
    printf '=%s.%s' "$(printf '%s' "$safe_id" | cut -c1-40)" \
      "$(printf '%s' "$raw_id" | hash_stdin | cut -c1-12)"
  fi
}

file_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0
}

# CC_NHSN settings globals: NOTIFY_CMD, FILTER, SOUND, TEXT. Fail open: any
# unreadable or invalid settings leave NOTIFY_CMD empty, which disables the
# plugin -- a broken config must never break a session.
settings_load() {
  NOTIFY_CMD=""
  FILTER=""
  SOUND="Purr"
  TEXT=""
  local file="${1:-$SETTINGS_FILE}"
  [ -f "$file" ] || return 0
  jq -e . "$file" >/dev/null 2>&1 || return 0
  NOTIFY_CMD=$(jq -r 'if has("notifyCommand") then .notifyCommand else "" end' "$file")
  FILTER=$(jq -r 'if has("filter") then .filter else "" end' "$file")
  SOUND=$(jq -r 'if has("sound") then .sound else "Purr" end' "$file")
  TEXT=$(jq -r 'if has("text") then .text else "" end' "$file")
  # shellcheck disable=SC2088  # matching a literal ~ prefix is the point
  case "$NOTIFY_CMD" in
    '~/'*) NOTIFY_CMD="$HOME/${NOTIFY_CMD#\~/}" ;;
    /*) ;;
    *) NOTIFY_CMD="" ;;
  esac
}

# process_matches <pid> <needle>: the pid is alive AND its command line still
# carries the needle. Bare liveness is not identity -- a reused pid must never
# count as ours (nor be killed as ours).
process_matches() {
  local pid needle cmd
  pid="$1"; needle="$2"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  cmd=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
  case "$cmd" in *"$needle"*) return 0 ;; *) return 1 ;; esac
}

# pidfile_stale <pidfile> <session-key>: 0 when the file no longer represents
# a live claim or watcher and may be removed. A fresh `claiming` entry is
# never stale inside the grace window: its watcher pid does not exist yet and
# a concurrent hook must not steal the claim.
pidfile_stale() {
  local pf key phase pid epoch now age
  pf="$1"; key="$2"
  read -r phase pid epoch _ < "$pf" 2>/dev/null || {
    now=$(date +%s)
    age=$((now - $(file_mtime "$pf")))
    [ "$age" -gt "$(claim_grace)" ] || [ "$age" -lt 0 ]
    return
  }
  case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
  now=$(date +%s)
  age=$((now - epoch))
  case "$phase" in
    claiming)
      process_matches "$pid" "session-start.sh" && return 1
      [ "$age" -gt "$(claim_grace)" ] || [ "$age" -lt 0 ]
      ;;
    running)
      # Trailing space: the key must match as a whole argument, or key
      # "abc" would claim the watcher of key "abc2".
      ! process_matches "$pid" "watcher.sh $key "
      ;;
    *)
      [ "$age" -gt "$(claim_grace)" ] || [ "$age" -lt 0 ]
      ;;
  esac
}

# Atomic rewrite: readers must never see a torn or empty pidfile.
pidfile_write_atomic() {
  local pf content tmp
  pf="$1"; content="$2"
  tmp="${pf}.tmp.$$"
  printf '%s\n' "$content" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$pf" 2>/dev/null || { rm -f "$tmp"; return 1; }
}
