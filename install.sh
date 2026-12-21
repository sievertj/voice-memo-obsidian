#!/usr/bin/env bash
# Install and build voice-memo-obsidian on macOS (Apple Silicon).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="$HOME/.config/voice-memo-obsidian"
CONFIG_FILE="$CONFIG_DIR/config.env"
BIN_DIR="$HOME/.local/bin"
STATE_DIR="$HOME/.local/state/voice-memo-watcher"
APPS_DIR="$HOME/Applications"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"

WATCHER_APP="$APPS_DIR/VoiceMemoWatcher.app"
MONITOR_APP="$APPS_DIR/VoiceMemoMonitor.app"
WATCHER_LABEL="com.voice-memo-obsidian.watcher"
MONITOR_LABEL="com.voice-memo-obsidian.monitor"
WATCHER_PLIST="$LAUNCH_AGENTS_DIR/$WATCHER_LABEL.plist"
MONITOR_PLIST="$LAUNCH_AGENTS_DIR/$MONITOR_LABEL.plist"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "ERROR: voice-memo-obsidian requires macOS." >&2
  exit 1
fi

if [ "$(uname -m)" != "arm64" ]; then
  echo "WARNING: Apple Silicon (arm64) is recommended for MLX Whisper." >&2
fi

for tool in clang swiftc python3 codesign launchctl shasum; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found: $tool (install Xcode Command Line Tools with: xcode-select --install)" >&2
    exit 1
  fi
done

if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "WARNING: ffmpeg was not found in PATH. MLX Whisper needs it to decode .m4a and .qta audio. Install it with: brew install ffmpeg" >&2
fi

if ! command -v ollama >/dev/null 2>&1; then
  echo "WARNING: ollama was not found in PATH. Install Ollama before running summaries." >&2
fi

mkdir -p "$CONFIG_DIR" "$BIN_DIR" "$STATE_DIR" "$APPS_DIR" "$LAUNCH_AGENTS_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cp "$REPO_DIR/config.env.example" "$CONFIG_FILE"
  echo "Created $CONFIG_FILE from config.env.example."
  echo "Edit VAULT_AUDIO_DIR in $CONFIG_FILE to point to your Obsidian vault folder, then re-run ./install.sh."
  exit 0
fi

# shellcheck disable=SC1090
source "$CONFIG_FILE"

AUDIO_DIR="${VAULT_AUDIO_DIR:-}"
WATCH_INTERVAL="${WATCH_INTERVAL_SECONDS:-600}"

if [ -z "$AUDIO_DIR" ]; then
  echo "ERROR: VAULT_AUDIO_DIR is empty in $CONFIG_FILE." >&2
  exit 1
fi

if [ ! -d "$AUDIO_DIR" ]; then
  echo "ERROR: VAULT_AUDIO_DIR does not exist: $AUDIO_DIR" >&2
  echo "Create the directory or update VAULT_AUDIO_DIR in $CONFIG_FILE." >&2
  exit 1
fi

WHISPER_BIN="${MLX_WHISPER_BIN:-$HOME/.local/bin/mlx_whisper}"
if [ ! -x "$WHISPER_BIN" ] && ! command -v mlx_whisper >/dev/null 2>&1; then
  echo "WARNING: mlx_whisper was not found. Install it with: pipx install mlx-whisper" >&2
fi

echo "Installing scripts to $BIN_DIR..."
install -m 0755 "$REPO_DIR/scripts/voice-memo-watcher.sh" "$BIN_DIR/voice-memo-watcher.sh"
install -m 0755 "$REPO_DIR/scripts/transcribe.sh" "$BIN_DIR/transcribe.sh"
install -m 0755 "$REPO_DIR/scripts/summarize_transcript.py" "$BIN_DIR/summarize_transcript.py"
install -m 0755 "$REPO_DIR/scripts/write_snapshot.py" "$BIN_DIR/write_snapshot.py"
install -m 0755 "$REPO_DIR/scripts/pause_control.py" "$BIN_DIR/pause_control.py"

WATCHER_SOURCE="$REPO_DIR/macos/VoiceMemoWatcher.c"
WATCHER_HASH_FILE="$STATE_DIR/VoiceMemoWatcher.c.sha256"
WATCHER_SOURCE_HASH="$(shasum -a 256 "$WATCHER_SOURCE" | awk '{print $1}')"
STORED_WATCHER_HASH=""
if [ -f "$WATCHER_HASH_FILE" ]; then
  STORED_WATCHER_HASH="$(tr -d '[:space:]' < "$WATCHER_HASH_FILE")"
fi

if [ -d "$WATCHER_APP" ] && [ -n "$STORED_WATCHER_HASH" ] && [ "$STORED_WATCHER_HASH" = "$WATCHER_SOURCE_HASH" ]; then
  echo "Skipping $WATCHER_APP rebuild; VoiceMemoWatcher.c hash is unchanged."
elif [ -d "$WATCHER_APP" ] && [ -z "$STORED_WATCHER_HASH" ]; then
  echo "Keeping existing $WATCHER_APP to preserve Full Disk Access."
  echo "Recording VoiceMemoWatcher.c SHA-256 without rebuilding or re-signing the app."
  printf '%s\n' "$WATCHER_SOURCE_HASH" > "$WATCHER_HASH_FILE"
else
  echo "Building $WATCHER_APP..."
  mkdir -p "$WATCHER_APP/Contents/MacOS"
  clang -O2 -std=c11 -Wall -Wextra -Werror \
    "$WATCHER_SOURCE" \
    -o "$WATCHER_APP/Contents/MacOS/VoiceMemoWatcher"

  cat > "$WATCHER_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>VoiceMemoWatcher</string>
  <key>CFBundleIdentifier</key>
  <string>com.voice-memo-obsidian.watcher</string>
  <key>CFBundleName</key>
  <string>VoiceMemoWatcher</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST
  codesign --force --sign - "$WATCHER_APP"
  printf '%s\n' "$WATCHER_SOURCE_HASH" > "$WATCHER_HASH_FILE"
fi

echo "Building $MONITOR_APP..."
mkdir -p "$MONITOR_APP/Contents/MacOS"
swiftc -O \
  -target "$(uname -m)-apple-macos14.0" \
  "$REPO_DIR/macos/VoiceMemoMonitor.swift" \
  -framework AppKit -framework SwiftUI \
  -o "$MONITOR_APP/Contents/MacOS/VoiceMemoMonitor"

cat > "$MONITOR_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>VoiceMemoMonitor</string>
  <key>CFBundleIdentifier</key>
  <string>com.voice-memo-obsidian.monitor</string>
  <key>CFBundleName</key>
  <string>VoiceMemoMonitor</string>
  <key>CFBundleDisplayName</key>
  <string>Voice Memo Monitor</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$MONITOR_APP"

CUTOFF_FILE="$STATE_DIR/cutoff.env"
if [ ! -f "$CUTOFF_FILE" ]; then
  cutoff_date="${CUTOFF_DATE:-$(date +%Y%m%d)}"
  cutoff_epoch="$(date -j -f '%Y%m%d%H%M%S' "${cutoff_date}000000" +%s 2>/dev/null || date +%s)"
  cat > "$CUTOFF_FILE" <<EOF
CUTOFF_DATE=$cutoff_date
CUTOFF_EPOCH=$cutoff_epoch
EOF
  echo "Initialized $CUTOFF_FILE (CUTOFF_DATE=$cutoff_date so older recordings are not backfilled)."
fi

render_plist() {
  local template="$1"
  local output="$2"
  python3 - "$template" "$output" "$HOME" "$AUDIO_DIR" "$WATCH_INTERVAL" <<'PY'
import sys
from xml.sax.saxutils import escape

template_path, output_path, home, audio_dir, interval = sys.argv[1:6]
with open(template_path, encoding="utf-8") as src:
    content = src.read()

content = (
    content
    .replace("__HOME__", escape(home))
    .replace("__VAULT_AUDIO_DIR__", escape(audio_dir))
    .replace("__WATCH_INTERVAL_SECONDS__", escape(interval))
)

with open(output_path, "w", encoding="utf-8") as dst:
    dst.write(content)
PY
}

echo "Installing LaunchAgents..."
render_plist "$REPO_DIR/macos/launchagents/com.voice-memo-obsidian.watcher.plist.template" "$WATCHER_PLIST"
render_plist "$REPO_DIR/macos/launchagents/com.voice-memo-obsidian.monitor.plist.template" "$MONITOR_PLIST"

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$WATCHER_LABEL" >/dev/null 2>&1 || true
launchctl bootout "gui/$UID_NUM/$MONITOR_LABEL" >/dev/null 2>&1 || true

launchctl bootstrap "gui/$UID_NUM" "$WATCHER_PLIST"
launchctl bootstrap "gui/$UID_NUM" "$MONITOR_PLIST"

python3 "$BIN_DIR/write_snapshot.py" >/dev/null 2>&1 || true

cat <<EOF

Installation complete.

Final 1-step macOS permission setup:
  1. Open System Settings -> Privacy & Security -> Full Disk Access
  2. Click '+' and add: $WATCHER_APP
  3. Toggle it ON.

VoiceMemoMonitor.app is already running in your menu bar and requires NO extra permissions.
EOF
