# cc-hard-stop-notif

A Claude Code plugin that emits the user's notification and sound when a hook hard-stops a turn (`{"continue": false}`). No hook event fires on a hard stop — the turn just ends silently — so this plugin follows the session transcript instead and rings when a hard-stop record appears.

## Prerequisites

- `jq` must be on `PATH`. When it is missing, the SessionStart hook says so in the session context and the plugin disables itself — it never fails silently into "no notifications".
- a shell script can emit a sound and an OS notification on your system

Tested with macOS only.

## Install

```text
/plugin marketplace add sorelmitra/cc-hard-stop-notif
/plugin install cc-hard-stop-notif@sorelmitra-hard-stop-notif
/reload-plugins
```

`sorelmitra-hard-stop-notif` is the marketplace name, not a typo. `/reload-plugins` is required — Claude Code won't pick up the hooks until you run it.

Pull updates later with:

```text
/plugin marketplace update sorelmitra-hard-stop-notif
/plugin update cc-hard-stop-notif@sorelmitra-hard-stop-notif
/reload-plugins
```

## Settings

`${CLAUDE_CONFIG_DIR:-~/.claude}/cc-hard-stop-notif/settings.json` (hand-edited; invalid settings disable the plugin, they never break a session):

```json
{
  "notifyCommand": "~/bin/my-notify.sh",
  "filter": "",
  "sound": "Purr",
  "text": ""
}
```

- `notifyCommand` (default empty) — executable invoked as `<cmd> <sound> <text>` with stdin closed. Should be able to emit sound and a notification on your system. Empty disables the plugin entirely (no watcher is spawned). A leading `~/` expands to `$HOME/`; anything else must be an absolute path or the setting counts as empty.
- `filter` (default empty) — extended regex matched against the full hard-stop message; empty rings on every hard stop.
- `sound` (default `Purr`) — first notifier argument.
- `text` (default empty) — second notifier argument; empty means the hard-stop message's first line, prefixed `hard stop: `.

## How it works

- `SessionStart` spawns one detached watcher per session and records where the transcript ends at that moment. Lines before that boundary are history (resume replay) and never ring; every hard stop after it rings, including one that lands while the watcher is still starting.
- The watcher follows the transcript and invokes your notifier once per main-session `hook_stopped_continuation` entry (sidechain/subagent entries are skipped; a missing `isSidechain` field counts as main-session).
- `SessionEnd` kills the watcher. If SessionEnd never fires (crash, killed terminal), the watcher notices its Claude Code process is gone and exits on its own; with no known harness pid it expires after the transcript goes idle for 24 hours.
- Duplicate watchers are prevented by an atomically created per-session pidfile with a two-phase handoff (`claiming <hook-pid>` → `running <watcher-pid>`). A pid is trusted, or killed, only when its process command still matches this plugin's watcher — a reused pid is treated as stale and left alone.

## Schema-drift risk

The transcript entry this plugin keys on (`type: "attachment"` with `attachment.type: "hook_stopped_continuation"`) is an undocumented Claude Code internal, observed on version 2.1.227. An update can rename it silently, and a silent break means missed alerts — the bad failure direction for a notifier.

After each Claude Code upgrade, re-verify once: trigger a hard stop (any hook returning `{"continue": false}`) and confirm the ring. To inspect what the harness writes now:

```bash
jq -r 'select(.type=="attachment") | .attachment.type' ~/.claude/projects/<project>/<session>.jsonl | sort -u
```

## Development

Local install from a clone (sideload):

```text
/plugin marketplace add /path/to/cc-hard-stop-notif
/plugin install cc-hard-stop-notif@sorelmitra-hard-stop-notif
/reload-plugins
```

Tests:

- `npm install` once, then `npm test` (bats) and `npm run lint` (shellcheck).
- Run the suite from a normal terminal: two tests need a real process table (`ps`/`pgrep`), which sandboxed environments may block.
- Fixtures under `tests/fixtures/` are real transcript lines (paths anonymized); the hard-stop fixture is the reference shape the watcher must keep matching.
