#!/usr/bin/env bash
# Import new Apple Voice Memos into VAULT_AUDIO_DIR and trigger transcribe.sh.
set -euo pipefail

CONFIG_FILE="${VOICE_MEMO_CONFIG:-$HOME/.config/voice-memo-obsidian/config.env}"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

AUDIO_DIR="${VAULT_AUDIO_DIR:-}"
if [ -z "$AUDIO_DIR" ]; then
  echo "ERROR: VAULT_AUDIO_DIR is not set. Configure $CONFIG_FILE." >&2
  exit 1
fi
if [ ! -d "$AUDIO_DIR" ]; then
  echo "ERROR: VAULT_AUDIO_DIR does not exist: $AUDIO_DIR" >&2
  exit 1
fi

VM_DIR="$HOME/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
STATE_DIR="$HOME/.local/state/voice-memo-watcher"
STATE="$STATE_DIR/processed_voice_memos.txt"
CUTOFF_FILE="$STATE_DIR/cutoff.env"
LOG="$STATE_DIR/watcher.log"
LOCK="/tmp/voice-memo-watcher.lock"
SNAPSHOT_BIN="$HOME/.local/bin/write_snapshot.py"
TRANSCRIBE_BIN="$HOME/.local/bin/transcribe.sh"
PAUSE_BIN="$HOME/.local/bin/pause_control.py"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"
[ -x "$PYTHON_BIN" ] || PYTHON_BIN="$(command -v python3)"

mkdir -p "$STATE_DIR"

write_status() {
  local state="$1"
  local file_label="$2"
  local escaped tmp
  escaped=$(printf '%s' "$file_label" | sed 's/\\/\\\\/g; s/"/\\"/g')
  tmp="$STATE_DIR/status.json.tmp.$$"
  printf '{"state":"%s","file":"%s","updated_at":"%s"}\n' \
    "$state" "$escaped" "$(date '+%F %T')" > "$tmp"
  mv -f "$tmp" "$STATE_DIR/status.json"
}

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG"
}

refresh_snapshot() {
  if [ -x "$SNAPSHOT_BIN" ] || [ -f "$SNAPSHOT_BIN" ]; then
    "$PYTHON_BIN" "$SNAPSHOT_BIN" >/dev/null 2>&1 || true
  fi
}

pause_is_active() {
  if [ -f "$PAUSE_BIN" ]; then
    "$PYTHON_BIN" "$PAUSE_BIN" check >/dev/null 2>&1
    return $?
  fi
  return 1
}

pause_label() {
  if [ -f "$PAUSE_BIN" ]; then
    "$PYTHON_BIN" "$PAUSE_BIN" status 2>/dev/null | "$PYTHON_BIN" -c '
import json, sys, time
try:
    data = json.load(sys.stdin)
except Exception:
    print("Paused")
    raise SystemExit(0)
until = data.get("paused_until")
if until:
    print("Paused until " + time.strftime("%H:%M", time.localtime(int(until))))
else:
    print("Paused until resumed")
'
  else
    printf '%s\n' "Paused"
  fi
}

# Count new Voice Memos without importing or marking them processed.
count_pending_memos() {
  local pending=0
  local b
  if [ ! -d "$VM_DIR" ] || ! ls "$VM_DIR" >/dev/null 2>&1; then
    printf '%s\n' "0"
    return 0
  fi
  if [ ! -f "$STATE" ]; then
    printf '%s\n' "0"
    return 0
  fi
  while IFS= read -r -d '' f; do
    b="$(basename "$f")"
    if grep -Fxq "$b" "$STATE"; then
      continue
    fi
    pending=$((pending + 1))
  done < <(find "$VM_DIR" -maxdepth 1 -type f \( -iname '*.m4a' -o -iname '*.qta' \) -print0)
  printf '%s\n' "$pending"
}

# shellcheck disable=SC2329,SC2317  # invoked indirectly via trap EXIT
cleanup() {
  if pause_is_active; then
    write_status "paused" "$(pause_label)" || true
  else
    write_status "idle" "" || true
  fi
  refresh_snapshot
  rm -rf "$LOCK"
}

export VMW_PARENT=1

if ! mkdir "$LOCK" 2>/dev/null; then
  pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || exit 0
  log "Removed stale lock"
fi
printf '%s\n' "$$" > "$LOCK/pid"
trap cleanup EXIT

CUTOFF_DATE="${CUTOFF_DATE:-0}"
CUTOFF_EPOCH=0
if [ -f "$CUTOFF_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CUTOFF_FILE"
fi
CUTOFF_DATE="${CUTOFF_DATE:-0}"
CUTOFF_EPOCH="${CUTOFF_EPOCH:-0}"

if pause_is_active; then
  pending="$(count_pending_memos)"
  label="$(pause_label)"
  if [ "$pending" -gt 0 ]; then
    label="$label ($pending waiting)"
  fi
  write_status "paused" "$label"
  log "Paused: skipping import and transcription. Pending Voice Memos: $pending"
  refresh_snapshot
  exit 0
fi

write_status "checking" "Voice Memos"
if ls "$VM_DIR" >/dev/null 2>&1; then
  if [ ! -f "$STATE" ]; then
    find "$VM_DIR" -maxdepth 1 -type f \( -iname '*.m4a' -o -iname '*.qta' \) -exec basename {} \; > "$STATE"
    seeded_count=$(wc -l < "$STATE" | tr -d ' ')
    log "First run: seeded ${seeded_count} existing Voice Memos (not imported)"
  else
    while IFS= read -r -d '' f; do
      b="$(basename "$f")"
      if grep -Fxq "$b" "$STATE"; then
        continue
      fi

      # Skip recordings older than the cutoff (protects against late iCloud downloads)
      mtime=$(stat -f %m "$f" 2>/dev/null || echo 0)
      file_date=""
      if [[ "$b" =~ ^(20[0-9]{6}) ]]; then
        file_date="${BASH_REMATCH[1]}"
      fi
      if { [ -n "$file_date" ] && [ "$file_date" -lt "$CUTOFF_DATE" ]; } || [ "$mtime" -lt "$CUTOFF_EPOCH" ]; then
        printf '%s\n' "$b" >> "$STATE"
        log "Skipped pre-cutoff Voice Memo: $b"
        continue
      fi

      s1=$(stat -f %z "$f" 2>/dev/null || echo 0)
      sleep 2
      s2=$(stat -f %z "$f" 2>/dev/null || echo 0)
      if [ "$s1" -eq 0 ] || [ "$s1" -ne "$s2" ]; then
        log "Skipping (still recording?): $b"
        continue
      fi

      ts=$(date -r "$mtime" +%Y%m%d_%H%M%S)
      # Keep the original container extension (lowercased): .m4a before iOS 26, .qta from iOS 26 on
      ext=$(printf '%s' "${b##*.}" | tr '[:upper:]' '[:lower:]')
      clean=$(printf '%s' "${b%.*}" | tr -c 'A-Za-z0-9_-' '_')
      dest="$AUDIO_DIR/${ts}_${clean}.${ext}"
      i=2
      while [ -e "$dest" ]; do
        dest="$AUDIO_DIR/${ts}_${clean}_${i}.${ext}"
        i=$((i + 1))
      done

      if cp "$f" "$dest"; then
        printf '%s\n' "$b" >> "$STATE"
        log "Imported Voice Memo: $b -> $(basename "$dest")"
      else
        log "ERROR copying $b"
      fi
    done < <(find "$VM_DIR" -maxdepth 1 -type f \( -iname '*.m4a' -o -iname '*.qta' \) -print0)

    refresh_snapshot
  fi
else
  log "Voice Memos folder not readable; grant Full Disk Access to VoiceMemoWatcher.app in System Settings"
fi

if pause_is_active; then
  log "Paused after import check: leaving queued audio for the next resume"
  refresh_snapshot
  exit 0
fi

first_audio=$(find "$AUDIO_DIR" -maxdepth 1 -type f \
  \( -iname '*.m4a' -o -iname '*.qta' -o -iname '*.mp3' -o -iname '*.wav' -o -iname '*.ogg' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.flac' \) \
  2>/dev/null | head -n 1 || true)

if [ -n "$first_audio" ]; then
  log "Audio found, running transcribe.sh"
  if /bin/bash "$TRANSCRIBE_BIN" >> "$LOG" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  log "transcribe.sh finished (exit $rc)"
fi

exit 0
