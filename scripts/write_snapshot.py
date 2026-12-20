#!/usr/bin/env python3
"""Write an atomic JSON snapshot of queued audio and recent notes for VoiceMemoMonitor.app.

Keeping this snapshot in ~/.local/state/voice-memo-watcher/snapshot.json allows
the SwiftUI menu bar app to display recent notes and deep links without needing
Full Disk Access or iCloud Drive permissions.
"""

from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path
from typing import Any

DEFAULT_CONFIG_PATH = Path.home() / ".config" / "voice-memo-obsidian" / "config.env"
OUT_PATH = Path.home() / ".local" / "state" / "voice-memo-watcher" / "snapshot.json"
OBSIDIAN_JSON_PATH = Path.home() / "Library" / "Application Support" / "obsidian" / "obsidian.json"
AUDIO_EXTS = {".m4a", ".qta", ".mp3", ".wav", ".ogg", ".mp4", ".webm", ".flac"}
MAX_NOTES = 10
MAX_CONTENT_BYTES = 65536


def load_config(config_path: Path) -> dict[str, str]:
    """Parse simple KEY=VALUE entries from config.env without executing shell."""
    values: dict[str, str] = {}
    if not config_path.is_file():
        return values
    try:
        for raw_line in config_path.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            val = val.replace("$HOME", str(Path.home())).replace("${HOME}", str(Path.home()))
            values[key] = os.path.expanduser(val)
    except OSError:
        return values
    return values


def detect_vault_info(audio_dir: str, configured_vault: str) -> tuple[str, str]:
    """Return (vault_name, vault_root) for the Obsidian vault containing audio_dir."""
    audio_real = os.path.realpath(audio_dir)
    best_root: str | None = None

    try:
        with open(OBSIDIAN_JSON_PATH, encoding="utf-8") as handle:
            data = json.load(handle)
        for entry in data.get("vaults", {}).values():
            raw_path = entry.get("path", "")
            if not raw_path:
                continue
            vault_real = os.path.realpath(os.path.expanduser(raw_path))
            if audio_real == vault_real or audio_real.startswith(vault_real + os.sep):
                if best_root is None or len(vault_real) > len(best_root):
                    best_root = vault_real
    except (OSError, ValueError, TypeError):
        pass

    if best_root:
        name = configured_vault or os.path.basename(best_root)
        return name, best_root

    fallback_root = os.path.dirname(os.path.dirname(audio_real)) or audio_real
    fallback_name = configured_vault or os.path.basename(fallback_root) or "Vault"
    return fallback_name, fallback_root


def main() -> int:
    config_path = Path(os.environ.get("VOICE_MEMO_CONFIG", str(DEFAULT_CONFIG_PATH)))
    cfg = load_config(config_path)
    audio_dir = os.environ.get("VAULT_AUDIO_DIR") or cfg.get("VAULT_AUDIO_DIR", "")
    if not audio_dir:
        print("WARNING: VAULT_AUDIO_DIR not configured; skipping snapshot.", file=sys.stderr)
        return 1

    configured_vault = os.environ.get("OBSIDIAN_VAULT_NAME") or cfg.get("OBSIDIAN_VAULT_NAME", "")
    vault_name, vault_root = detect_vault_info(audio_dir, configured_vault)

    queue: list[dict[str, Any]] = []
    notes: list[dict[str, Any]] = []

    try:
        with os.scandir(audio_dir) as entries:
            for entry in entries:
                if entry.name.startswith(".") or not entry.is_file():
                    continue
                st = entry.stat()
                item: dict[str, Any] = {
                    "name": entry.name,
                    "path": entry.path,
                    "size": st.st_size,
                    "mtime": int(st.st_mtime),
                }
                ext = os.path.splitext(entry.name)[1].lower()
                if ext in AUDIO_EXTS:
                    queue.append(item)
                elif ext == ".md":
                    notes.append(item)
    except OSError:
        pass

    queue.sort(key=lambda item: item["mtime"])
    notes = sorted(notes, key=lambda item: item["mtime"], reverse=True)[:MAX_NOTES]

    for note in notes:
        note["relativePath"] = os.path.relpath(os.path.realpath(note["path"]), vault_root)
        note["vault"] = vault_name
        try:
            with open(note["path"], encoding="utf-8", errors="replace") as handle:
                note["content"] = handle.read(MAX_CONTENT_BYTES)
        except OSError:
            note["content"] = ""

    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = OUT_PATH.with_name(f"{OUT_PATH.name}.tmp.{os.getpid()}")
    snapshot = {
        "updated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        "audio_dir": audio_dir,
        "vault": vault_name,
        "queue": queue,
        "notes": notes,
    }
    with open(tmp_path, "w", encoding="utf-8") as handle:
        json.dump(snapshot, handle, ensure_ascii=False, indent=2)
    os.replace(tmp_path, OUT_PATH)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
