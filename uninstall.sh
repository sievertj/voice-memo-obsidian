#!/usr/bin/env bash
# Cleanly uninstall voice-memo-obsidian while preserving Obsidian notes and audio archives.
set -euo pipefail

UID_NUM="$(id -u)"
WATCHER_LABEL="com.voice-memo-obsidian.watcher"
MONITOR_LABEL="com.voice-memo-obsidian.monitor"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
APPS_DIR="$HOME/Applications"
BIN_DIR="$HOME/.local/bin"

echo "Unloading LaunchAgents..."
launchctl bootout "gui/$UID_NUM/$WATCHER_LABEL" >/dev/null 2>&1 || true
launchctl bootout "gui/$UID_NUM/$MONITOR_LABEL" >/dev/null 2>&1 || true

rm -f "$LAUNCH_AGENTS_DIR/$WATCHER_LABEL.plist"
rm -f "$LAUNCH_AGENTS_DIR/$MONITOR_LABEL.plist"

echo "Removing application bundles..."
rm -rf "$APPS_DIR/VoiceMemoWatcher.app"
rm -rf "$APPS_DIR/VoiceMemoMonitor.app"

echo "Removing installed scripts..."
rm -f \
  "$BIN_DIR/voice-memo-watcher.sh" \
  "$BIN_DIR/transcribe.sh" \
  "$BIN_DIR/summarize_transcript.py" \
  "$BIN_DIR/write_snapshot.py" \
  "$BIN_DIR/pause_control.py"

cat <<EOF

Uninstall complete.

Preserved user data (delete manually if no longer needed):
  - Config: $HOME/.config/voice-memo-obsidian/config.env
  - State & logs: $HOME/.local/state/voice-memo-watcher/
  - Your Obsidian vault notes and audio Archive/ folder were not touched.
EOF
