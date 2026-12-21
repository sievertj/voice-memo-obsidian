#!/usr/bin/env bash
# Transcribe audio in VAULT_AUDIO_DIR with MLX Whisper, archive audio, and summarize with local Ollama.
# After a successful summary, note, transcript, and audio share one YYYYMMDD_Title stem.
# Usage:
#   transcribe.sh            (process all audio files in VAULT_AUDIO_DIR)
#   transcribe.sh file.m4a file.qta   (process specific file paths)
# Env: SKIP_SUMMARY=1, OLLAMA_MODEL, WHISPER_MODEL, VOICE_MEMO_CONFIG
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

ARCHIVE_DIR="$AUDIO_DIR/Archive"
FAILED_DIR="$ARCHIVE_DIR/Failed"
STATE_DIR="$HOME/.local/state/voice-memo-watcher"
MODEL="${WHISPER_MODEL:-mlx-community/whisper-large-v3-turbo}"
SUMMARIZER="$HOME/.local/bin/summarize_transcript.py"
SNAPSHOT_BIN="$HOME/.local/bin/write_snapshot.py"
PAUSE_BIN="$HOME/.local/bin/pause_control.py"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"
[ -x "$PYTHON_BIN" ] || PYTHON_BIN="$(command -v python3)"

mkdir -p "$ARCHIVE_DIR" "$STATE_DIR"

refresh_snapshot() {
  if [ -f "$SNAPSHOT_BIN" ]; then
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

if pause_is_active; then
  echo "Paused: leaving queued audio until processing resumes."
  write_status "paused" "Paused"
  refresh_snapshot
  exit 0
fi

WHISPER="${MLX_WHISPER_BIN:-$HOME/.local/bin/mlx_whisper}"
if [ ! -x "$WHISPER" ]; then
  WHISPER="$(command -v mlx_whisper || true)"
fi
if [ -z "$WHISPER" ] || [ ! -x "$WHISPER" ]; then
  echo "ERROR: mlx_whisper not found. Install mlx-whisper or set MLX_WHISPER_BIN in $CONFIG_FILE." >&2
  exit 1
fi

unique_path() {
  local dir="$1"
  local name="$2"
  local ext="$3"
  local p="$dir/${name}${ext}"
  local i=2
  while [ -e "$p" ]; do
    p="$dir/${name}_${i}${ext}"
    i=$((i + 1))
  done
  printf '%s\n' "$p"
}

files=()
if [ "$#" -gt 0 ]; then
  for a in "$@"; do
    if [ -f "$a" ]; then
      files+=("$(cd "$(dirname "$a")" && pwd)/$(basename "$a")")
    elif [ -f "$AUDIO_DIR/$a" ]; then
      files+=("$AUDIO_DIR/$a")
    else
      echo "Not found: $a" >&2
    fi
  done
else
  while IFS= read -r -d '' f; do
    files+=("$f")
  done < <(find "$AUDIO_DIR" -maxdepth 1 -type f \
    \( -iname '*.m4a' -o -iname '*.qta' -o -iname '*.mp3' -o -iname '*.wav' -o -iname '*.ogg' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.flac' \) \
    -print0)
fi

if [ "${#files[@]}" -eq 0 ]; then
  echo "No audio files to transcribe."
  exit 0
fi

if pause_is_active; then
  echo "Paused: leaving ${#files[@]} audio file(s) queued until processing resumes."
  write_status "paused" "Paused"
  refresh_snapshot
  exit 0
fi

for f in "${files[@]}"; do
  if pause_is_active; then
    echo "Paused: remaining audio stays queued until processing resumes."
    write_status "paused" "Paused"
    refresh_snapshot
    exit 0
  fi
  base="$(basename "$f")"
  name="${base%.*}"
  ext=".${base##*.}"
  printf '[%s] Transcribing: %s\n' "$(date '+%F %T')" "$base"

  refresh_snapshot
  write_status "transcribing" "$base"

  if "$WHISPER" "$f" --model "$MODEL" --output-format txt --output-dir "$ARCHIVE_DIR" --condition-on-previous-text False; then
    archived="$(unique_path "$ARCHIVE_DIR" "$name" "$ext")"
    mv "$f" "$archived"
    txt="$ARCHIVE_DIR/$name.txt"
    echo "Transcript: $txt"
    if [ "${SKIP_SUMMARY:-0}" != "1" ] && [ -f "$txt" ]; then
      write_status "summarizing" "$base"
      if ! "$PYTHON_BIN" "$SUMMARIZER" "$txt" "$AUDIO_DIR" "$name" "$archived"; then
        echo "WARNING: Summary failed (is Ollama running?). Transcript kept at $txt, audio at $archived"
      fi
    fi
    refresh_snapshot
  else
    echo "ERROR: Whisper failed for $base, moving to Archive/Failed" >&2
    mkdir -p "$FAILED_DIR"
    mv "$f" "$(unique_path "$FAILED_DIR" "$name" "$ext")"
  fi
done

refresh_snapshot

exit 0
