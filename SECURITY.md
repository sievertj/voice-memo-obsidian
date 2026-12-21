# Security Policy

## Threat Model and Privilege Separation

This project processes private audio recordings and personal Obsidian notes on macOS. Its architecture minimizes macOS TCC (Transparency, Consent, and Control) privileges:

1. **Least-privilege Full Disk Access (FDA):**
   Apple Voice Memos stores recordings inside a protected container (`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings`). Instead of granting Full Disk Access to `/bin/bash`, Terminal, or a GUI app, only the minimal compiled C wrapper `VoiceMemoWatcher.app` receives Full Disk Access. It executes only `$HOME/.local/bin/voice-memo-watcher.sh` via `execv`, stays alive as the TCC responsible parent, and accepts no arguments.

2. **Unprivileged menu bar app (`snapshot.json` boundary):**
   `VoiceMemoMonitor.app` requires zero macOS privacy permissions. It never touches the Voice Memos container and does not need iCloud Drive or Documents access to render recent notes. Instead, the background pipeline writes an atomic JSON snapshot to `~/.local/state/voice-memo-watcher/snapshot.json`, and the menu bar UI reads only that local state directory. Pause and snooze state is stored beside it in `pause.json`.

3. **100% local processing:**
   Transcription (`mlx-whisper`) and summarization (Ollama on `127.0.0.1`) run strictly on your Mac. No audio, transcripts, or notes are sent to external APIs.

4. **Safe filesystem writes:**
   State files, transcripts, and notes are written to temporary files and moved into place atomically (`os.replace` / `mv -f`). Archived audio files are never overwritten; filename collisions receive a numeric suffix.

## Reporting a Vulnerability

If you discover a security issue, please open a private security advisory on GitHub or report it directly through the repository's Security tab. Do not include private recordings, vault paths, or sensitive personal data in public issue reports.

If GitHub Security Advisories are not an option for you, contact the maintainer via [joshuasievert.com](https://joshuasievert.com) and we will arrange a private channel.
