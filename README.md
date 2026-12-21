# voice-memo-obsidian

Local-first macOS automation that turns **Apple Voice Memos** into structured, two-way linked **[Obsidian](https://obsidian.md/)** notes using **[MLX Whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)**, **[Ollama](https://ollama.com/)**, a least-privilege **C TCC wrapper**, and a native **SwiftUI menu bar monitor**.

No cloud APIs. No subscriptions. Your audio, transcripts, and notes stay on your Mac.

## Why This Architecture

Most local audio scripts either grant Full Disk Access to `/bin/bash` or Terminal (over-privileged) or keep a 12B+ LLM resident in RAM alongside Whisper (causing swap pressure on 16 GB Apple Silicon Macs). This pipeline solves both:

- **Least-privilege macOS TCC boundary:** Full Disk Access is granted only to a tiny compiled C wrapper (`VoiceMemoWatcher.app`) that executes one fixed script path (`$HOME/.local/bin/voice-memo-watcher.sh`) and stays alive as the TCC responsible parent.
- **Unprivileged menu bar UI (`snapshot.json`):** `VoiceMemoMonitor.app` requires zero macOS privacy permissions. The background watcher writes an atomic JSON snapshot to `~/.local/state/voice-memo-watcher/snapshot.json`, which the SwiftUI monitor window reads to render the queue, today's notes, recent notes, inline previews, and `obsidian://` deep links.
- **16 GB Apple Silicon memory hygiene:** `summarize_transcript.py` calls Ollama with `keep_alive: 0`, unloading the LLM from unified memory immediately after writing the note so MLX Whisper and your daily apps never fight for RAM.
- **Two-way Obsidian wikilinks:** Each processed recording produces a clean summary note (`YYYYMMDD_Title.md`) linked to its full raw Whisper transcript (`Archive/YYYYMMDD_Title_transcript.md`), with a matching backlink and renamed archived audio file.
- **Cutoff protection:** `install.sh` records today's date in `cutoff.env` so historical Voice Memos synced later from iCloud are never accidentally backfilled.

## Architecture

```mermaid
flowchart LR
    VM[Apple Voice Memos<br/>Group Container] -->|Watched by LaunchAgent| C[VoiceMemoWatcher.app<br/>Minimal C Wrapper · FDA]
    C -->|execv| W[voice-memo-watcher.sh<br/>Lock · Cutoff · Stability Check]
    W -->|Copies new .m4a / .qta| INBOX[VAULT_AUDIO_DIR<br/>Obsidian Inbox/Audio]
    W -->|Triggers| T[transcribe.sh<br/>MLX Whisper on Apple Silicon]
    T -->|Raw .txt + archived audio| SUM[summarize_transcript.py<br/>Local Ollama · keep_alive: 0]
    SUM -->|Summary note| NOTE[YYYYMMDD_Title.md]
    SUM -->|Raw transcript + backlink| TR[Archive/YYYYMMDD_Title_transcript.md]
    NOTE <-->|Obsidian wikilinks| TR
    W -->|Atomic write| SNAP[snapshot.json + status.json<br/>~/.local/state/voice-memo-watcher/]
    SNAP -->|Read-only · Zero FDA| UI[VoiceMemoMonitor.app<br/>SwiftUI Menu Bar · Inline Preview]
    UI -->|obsidian://open| OBS[Obsidian]
```

## Prerequisites & Required Tools

- **macOS 13+** on **Apple Silicon** (M1 / M2 / M3 / M4)
- **Apple Voice Memos** (built into macOS and iOS, with iCloud sync enabled if you record on iPhone/Apple Watch)
- **[Obsidian](https://obsidian.md/)** (for `obsidian://` deep links and two-way wikilink navigation)
- **Xcode Command Line Tools** (provides `clang`, `swiftc`, and `codesign`):
  ```bash
  xcode-select --install
  ```
- **[Homebrew](https://brew.sh/)** and **[uv](https://docs.astral.sh/uv/)** (or **[Python 3](https://www.python.org/)** with `pipx`):
  ```bash
  brew install uv
  ```
- **[FFmpeg](https://ffmpeg.org/)** (required: MLX Whisper does not read audio files itself, it calls `ffmpeg` to decode `.m4a`, `.qta`, `.mp3`, and other audio containers):
  ```bash
  brew install ffmpeg
  ```
- **[MLX Whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)** ([PyPI: `mlx-whisper`](https://pypi.org/project/mlx-whisper/)):
  ```bash
  uv tool install mlx-whisper
  ```
  On first transcription, MLX Whisper automatically downloads the default Apple Silicon model [`mlx-community/whisper-large-v3-turbo`](https://huggingface.co/mlx-community/whisper-large-v3-turbo) from Hugging Face.
- **[Ollama](https://ollama.com/)** running locally with the default summarization model [`mistral-nemo`](https://ollama.com/library/mistral-nemo):
  ```bash
  brew install ollama
  ollama pull mistral-nemo:latest
  ```
  You can swap in any other Ollama model (for example `llama3.1:8b` or `qwen2.5:14b`) at any time by changing `OLLAMA_MODEL` in `~/.config/voice-memo-obsidian/config.env`.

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

`VoiceMemoWatcher.app` is only the Full Disk Access helper. Opening it from Finder, Spotlight, or the Dock runs one background scan and does not show the monitor UI. Use the menu bar icon, or open `~/Applications/VoiceMemoMonitor.app`, to see the monitor window.

## How to Use It (Day-to-Day Workflow)

1. **Record anywhere:** Record a voice note in Apple Voice Memos on your iPhone, Apple Watch, or Mac. iCloud syncs the recording into your Mac's Voice Memos container automatically. Recordings made before iOS 26 are saved as `.m4a`; from iOS 26 on, Voice Memos saves them as QuickTime Audio `.qta` (AAC audio in a QuickTime container). The watcher imports both and keeps the original extension.
2. **Watch progress in the menu bar:** Click the waveform icon in your macOS menu bar to open the monitor window with live status (`Checking`, `Transcribing`, `Summarizing`, `Paused`, `Idle`), the current queue, today's notes, and the live log. Right-click the icon for **Open Monitor**, **Scan Now**, pause, and resume. You can also click **Scan Now** to trigger a run immediately, or drop any `.m4a` / `.qta` / `.mp3` / `.wav` file directly into `VAULT_AUDIO_DIR`. Closing the monitor window leaves the menu bar app running. Click the status item, choose **Open Monitor**, or open `VoiceMemoMonitor.app` again to bring the window back.
3. **Preview inline:** Once finished, the new note appears under **Today** and at the top of **Recent Notes**. Click any note title to read the full Markdown summary right inside the monitor window, or hit **Copy** to copy it to your clipboard. Each summary is structured meeting documentation: an overview, detailed notes by topic (facts, numbers, dates, arguments, trade-offs), decisions with rationale, open questions and risks, and action items.
4. **Pause processing:** Use **Pause** in the monitor window or the menu bar menu to pause until resumed, or to snooze for 15 minutes, 30 minutes, 1 hour, 2 hours, or until tomorrow morning. The menu bar icon and tooltip show the paused state and resume time. Voice memos recorded while paused stay unmarked and are imported after you click **Resume**, or automatically when a timed pause expires.
5. **Jump straight to Obsidian:** Click **Open in Obsidian** (in the preview header or on any row) to open the note via `obsidian://`.
6. **Re-analyze any note:** Click **Re-analyze** in the preview header (or the circular arrows icon on a row) to re-summarize an existing note from its archived transcript, for example after switching `OLLAMA_MODEL`. The note keeps its filename and transcript link, live progress (for example `chunk 2/3` or `merging 3 chunks`) shows next to the spinner, in the menu bar badge and in the Live Log, and the preview reloads when it is done. From a terminal: `python3 ~/.local/bin/summarize_transcript.py --reanalyze <path/to/note.md>`.
7. **Follow two-way wikilinks:** Inside Obsidian, the summary note's **Quelle / Source** line links directly to `[[YYYYMMDD_Title_transcript|Transcript]]` in `Archive/`, and the raw Markdown transcript links right back to `[[YYYYMMDD_Title]]`.

## Configuration

All settings live in `~/.config/voice-memo-obsidian/config.env`:

| Variable | Default | Description |
| --- | --- | --- |
| `VAULT_AUDIO_DIR` | *(required)* | Folder inside your Obsidian vault where audio files and summary notes live. |
| `OBSIDIAN_VAULT_NAME` | *(auto-detected)* | Vault name for `obsidian://` deep links. Auto-detected from `obsidian.json` when empty. |
| `WHISPER_MODEL` | `mlx-community/whisper-large-v3-turbo` | Hugging Face repo ID for MLX Whisper. |
| `OLLAMA_MODEL` | `mistral-nemo:latest` | Local Ollama model used to generate the Markdown summary (swap to any Ollama model). |
| `OLLAMA_URL` | `http://127.0.0.1:11434/api/generate` | Local Ollama HTTP generate endpoint. |
| `OLLAMA_NUM_CTX` | `16384` | Context window passed to Ollama. Longer transcripts are split into overlapping chunks and merged automatically, so nothing is cut off. |
| `OLLAMA_NUM_PREDICT` | `4096` | Maximum tokens Ollama generates per summary pass. |
| `SUMMARY_LANGUAGE` | `auto` | Language of the summary note, headings and labels: `auto` detects German or English from the transcript, `en` forces English, `de` forces German. Prompts are sent in one language only, so English recordings get English headings. |
| `CUTOFF_DATE` | *(today on install)* | Optional `YYYYMMDD` cutoff. Recordings older than this date are skipped. |
| `MLX_WHISPER_BIN` | *(auto-resolved)* | Explicit path to `mlx_whisper` if not in `~/.local/bin` or `PATH`. |
| `WATCH_INTERVAL_SECONDS` | `600` | Fallback polling interval in seconds (10 minutes). `WatchPaths` already triggers instantly on new memos and dropped files, and **Scan Now** in the menu bar is always instant. |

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
│   ├── write_snapshot.py                       # Atomic snapshot.json writer for the menu bar UI
│   ├── pause_control.py                        # Shared pause / timed-pause state for UI and scripts
│   └── version.sh                              # Next release version from git tags and commit markers
├── CONTRIBUTING.md                             # Chill 2-branch workflow (dev -> main) & DCO
├── CODE_OF_CONDUCT.md                          # Community guidelines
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
- **Monitor window closed and will not reopen:** Click the menu bar icon, right-click it and choose **Open Monitor**, or open `~/Applications/VoiceMemoMonitor.app`. Opening `VoiceMemoWatcher.app` only runs the background importer.
- **Today's notes missing after a successful transcription:** Confirm `~/.local/state/voice-memo-watcher/snapshot.json` was refreshed, then reopen the monitor window. After pulling this change, rebuild the monitor with `./install.sh`.
- **Rebuild only the monitor app on macOS** (does not rebuild or re-sign `VoiceMemoWatcher.app`):
  ```bash
  mkdir -p "$HOME/Applications/VoiceMemoMonitor.app/Contents/MacOS"
  swiftc -O -target "$(uname -m)-apple-macos14.0" macos/VoiceMemoMonitor.swift -framework AppKit -framework SwiftUI \
    -o "$HOME/Applications/VoiceMemoMonitor.app/Contents/MacOS/VoiceMemoMonitor"
  codesign --force --sign - "$HOME/Applications/VoiceMemoMonitor.app"
  launchctl kickstart -k "gui/$(id -u)/com.voice-memo-obsidian.monitor"
  ```
  A full `./install.sh` also reinstalls scripts, including `pause_control.py`.
- **Inspect logs:** All logs live in `~/.local/state/voice-memo-watcher/` (`watcher.log`, `launchd.err.log`, `monitor.err.log`). Pause state lives in `pause.json` in the same folder.

## Uninstall

```bash
./uninstall.sh
```

This unloads both LaunchAgents and removes the installed scripts and `.app` bundles while keeping your Obsidian notes, audio archives, config, and logs intact.

## Contributing and License

Contributions are welcome! This repository uses a simple two-branch flow: open pull requests against `dev`, and verified changes are promoted from `dev` to `main`. See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [SECURITY.md](SECURITY.md) for details.

Licensed under the [MIT License](LICENSE). Copyright (c) 2026 Joshua Sievert.

## Author

Built by [Joshua Sievert](https://joshuasievert.com). For questions, feedback, or collaboration, reach out via [joshuasievert.com](https://joshuasievert.com).
