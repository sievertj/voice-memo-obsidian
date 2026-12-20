# voice-memo-obsidian

Local-first macOS automation that turns Apple Voice Memos into structured, two-way linked Obsidian notes using **MLX Whisper**, **Ollama**, a least-privilege **C TCC wrapper**, and a native **SwiftUI menu bar monitor**.

No cloud APIs. No subscriptions. Your audio, transcripts, and notes stay on your Mac.

## Why This Architecture

Most local audio scripts either grant Full Disk Access to `/bin/bash` or Terminal (over-privileged) or keep a 12B+ LLM resident in RAM alongside Whisper (causing swap pressure on 16 GB Apple Silicon Macs). This pipeline solves both:

- **Least-privilege macOS TCC boundary:** Full Disk Access is granted only to a tiny compiled C wrapper (`VoiceMemoWatcher.app`) that executes one fixed script path (`$HOME/.local/bin/voice-memo-watcher.sh`) and stays alive as the TCC responsible parent.
- **Unprivileged menu bar UI (`snapshot.json`):** `VoiceMemoMonitor.app` requires zero macOS privacy permissions. The background watcher writes an atomic JSON snapshot to `~/.local/state/voice-memo-watcher/snapshot.json`, which the SwiftUI popover reads to render the queue, recent notes, inline previews, and `obsidian://` deep links.
- **16 GB Apple Silicon memory hygiene:** `summarize_transcript.py` calls Ollama with `keep_alive: 0`, unloading the LLM from unified memory immediately after writing the note so MLX Whisper and your daily apps never fight for RAM.
- **Two-way Obsidian wikilinks:** Each processed recording produces a clean summary note (`YYYYMMDD_Title.md`) linked to its full raw Whisper transcript (`Archive/YYYYMMDD_Title_transcript.md`), with a matching backlink and renamed archived audio file.
- **Cutoff protection:** `install.sh` records today's date in `cutoff.env` so historical Voice Memos synced later from iCloud are never accidentally backfilled.

## Architecture

```mermaid
flowchart LR
    VM[Apple Voice Memos<br/>Group Container] -->|Watched by LaunchAgent| C[VoiceMemoWatcher.app<br/>Minimal C Wrapper · FDA]
    C -->|execv| W[voice-memo-watcher.sh<br/>Lock · Cutoff · Stability Check]
    W -->|Copies new .m4a| INBOX[VAULT_AUDIO_DIR<br/>Obsidian Inbox/Audio]
    W -->|Triggers| T[transcribe.sh<br/>MLX Whisper on Apple Silicon]
    T -->|Raw .txt + archived audio| SUM[summarize_transcript.py<br/>Local Ollama · keep_alive: 0]
    SUM -->|Summary note| NOTE[YYYYMMDD_Title.md]
    SUM -->|Raw transcript + backlink| TR[Archive/YYYYMMDD_Title_transcript.md]
    NOTE <-->|Obsidian wikilinks| TR
    W -->|Atomic write| SNAP[snapshot.json + status.json<br/>~/.local/state/voice-memo-watcher/]
    SNAP -->|Read-only · Zero FDA| UI[VoiceMemoMonitor.app<br/>SwiftUI Menu Bar · Inline Preview]
    UI -->|obsidian://open| OBS[Obsidian]
```

## Prerequisites

- **macOS 13+** on **Apple Silicon** (M1/M2/M3/M4)
- **Xcode Command Line Tools** (`xcode-select --install`) for `clang`, `swiftc`, and `codesign`
- **Python 3** (macOS system `python3` or Homebrew)
- **MLX Whisper** (`pipx install mlx-whisper` or `pip install mlx-whisper`)
- **Ollama** running locally (`brew install ollama`) with a model pulled, for example:
  ```bash
  ollama pull mistral-nemo:latest
  ```
- **Obsidian** (optional, for `obsidian://` deep links and wikilink navigation)

## Installation (3 Steps)

### 1. Clone and initialize configuration

```bash
git clone https://github.com/sievertj/voice-memo-obsidian.git
cd voice-memo-obsidian
./install.sh
```

On the first run, `./install.sh` creates `~/.config/voice-memo-obsidian/config.env` from `config.env.example` and stops so you can set `VAULT_AUDIO_DIR` to the audio inbox folder inside your Obsidian vault.

### 2. Build and install LaunchAgents

After setting `VAULT_AUDIO_DIR` in `~/.config/voice-memo-obsidian/config.env`, run:

```bash
./install.sh
```

This installs the scripts into `~/.local/bin/`, compiles and ad-hoc signs `~/Applications/VoiceMemoWatcher.app` and `~/Applications/VoiceMemoMonitor.app`, initializes `cutoff.env` to today's date, and registers both LaunchAgents so they start automatically at login.

### 3. Grant Full Disk Access to `VoiceMemoWatcher.app`

1. Open **System Settings -> Privacy & Security -> Full Disk Access**.
2. Click **+** and select `~/Applications/VoiceMemoWatcher.app`.
3. Toggle it **ON**.

`VoiceMemoMonitor.app` appears immediately as a waveform icon in your menu bar and does **not** need Full Disk Access.

## Configuration

All settings live in `~/.config/voice-memo-obsidian/config.env`:

| Variable | Default | Description |
| --- | --- | --- |
| `VAULT_AUDIO_DIR` | *(required)* | Folder inside your Obsidian vault where audio files and summary notes live. |
| `OBSIDIAN_VAULT_NAME` | *(auto-detected)* | Vault name for `obsidian://` deep links. Auto-detected from `obsidian.json` when empty. |
| `WHISPER_MODEL` | `mlx-community/whisper-large-v3-turbo` | Hugging Face repo ID for MLX Whisper. |
| `OLLAMA_MODEL` | `mistral-nemo:latest` | Local Ollama model used to generate the Markdown summary. |
| `OLLAMA_URL` | `http://127.0.0.1:11434/api/generate` | Local Ollama HTTP generate endpoint. |
| `OLLAMA_NUM_CTX` | `8192` | Context window passed to Ollama. |
| `CUTOFF_DATE` | *(today on install)* | Optional `YYYYMMDD` cutoff. Recordings older than this date are skipped. |
| `MLX_WHISPER_BIN` | *(auto-resolved)* | Explicit path to `mlx_whisper` if not in `~/.local/bin` or `PATH`. |
| `WATCH_INTERVAL_SECONDS` | `60` | LaunchAgent polling interval in seconds (in addition to `WatchPaths`). |

## How Two-Way Wikilinks and `snapshot.json` Work

When a recording finishes processing:

1. **Summary note:** Saved to `<VAULT_AUDIO_DIR>/YYYYMMDD_Title.md` with a clean heading, metadata, key topics, decisions, action items, and a wikilink to the raw transcript: `[[YYYYMMDD_Title_transcript|Transcript]]` (or `Transkript` for German recordings).
2. **Raw transcript note:** Saved to `<VAULT_AUDIO_DIR>/Archive/YYYYMMDD_Title_transcript.md` with the full unedited Whisper text and a backlink to `[[YYYYMMDD_Title]]`.
3. **Archived audio:** Moved and renamed to `<VAULT_AUDIO_DIR>/Archive/YYYYMMDD_Title.m4a` without overwriting existing files.
4. **Menu bar snapshot:** `write_snapshot.py` refreshes `~/.local/state/voice-memo-watcher/snapshot.json` with the current queue and the 10 most recent notes (including inline preview text and resolved Obsidian vault metadata). Clicking any note in the menu bar opens an inline preview with **Open in Obsidian** and **Copy** buttons.

## Repository Layout

```text
.
├── install.sh                                  # Idempotent macOS installer and app builder
├── uninstall.sh                                # Clean removal (preserves vault notes and archives)
├── config.env.example                          # Documented user configuration template
├── macos/
│   ├── VoiceMemoWatcher.c                      # Minimal C TCC wrapper for Full Disk Access
│   ├── VoiceMemoMonitor.swift                  # Native SwiftUI/AppKit menu bar monitor
│   └── launchagents/
│       ├── com.voice-memo-obsidian.watcher.plist.template
│       └── com.voice-memo-obsidian.monitor.plist.template
├── scripts/
│   ├── voice-memo-watcher.sh                   # Voice Memos scanner, lock, and cutoff guard
│   ├── transcribe.sh                           # MLX Whisper transcription and archival
│   ├── summarize_transcript.py                 # Local Ollama summarizer with keep_alive: 0
│   └── write_snapshot.py                       # Atomic snapshot.json writer for the menu bar UI
├── SECURITY.md                                 # TCC least-privilege and local-only security model
└── LICENSE                                     # MIT License
```

## Troubleshooting

- **"Voice Memos folder not readable" in the log:** Confirm `~/Applications/VoiceMemoWatcher.app` is enabled under **System Settings -> Privacy & Security -> Full Disk Access**, then click **Scan Now** in the menu bar.
- **Summary skipped / Ollama warning:** Make sure Ollama is running (`ollama serve` or the Ollama macOS app) and the configured `OLLAMA_MODEL` is pulled. The raw transcript and audio are preserved in `Archive/`.
- **Menu bar icon not visible:** Reload the monitor LaunchAgent:
  ```bash
  launchctl kickstart -k "gui/$(id -u)/com.voice-memo-obsidian.monitor"
  ```
- **Inspect logs:** All logs live in `~/.local/state/voice-memo-watcher/` (`watcher.log`, `launchd.err.log`, `monitor.err.log`).

## Uninstall

```bash
./uninstall.sh
```

This unloads both LaunchAgents and removes the installed scripts and `.app` bundles while keeping your Obsidian notes, audio archives, config, and logs intact.

## License

[MIT](LICENSE)
