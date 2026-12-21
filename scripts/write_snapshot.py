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
STATE_DIR = Path.home() / ".local" / "state" / "voice-memo-watcher"
OUT_PATH = STATE_DIR / "snapshot.json"
PAUSE_PATH = STATE_DIR / "pause.json"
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


def load_previous_snapshot() -> dict[str, Any]:
    if not OUT_PATH.is_file():
        return {}
    try:
        data = json.loads(OUT_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError, TypeError):
        return {}
    return data if isinstance(data, dict) else {}


def load_pause_state() -> dict[str, Any]:
    idle = {"paused": False, "paused_until": None, "mode": None}
    if not PAUSE_PATH.is_file():
        return idle
    try:
        raw = json.loads(PAUSE_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError, TypeError):
        return idle
    if not isinstance(raw, dict) or not raw.get("paused"):
        return idle
    until = raw.get("paused_until")
    until_epoch = int(until) if isinstance(until, (int, float)) else None
    if until_epoch is not None and time.time() >= until_epoch:
        return idle
    mode = raw.get("mode") if raw.get("mode") in ("timed", "until_resumed") else (
        "timed" if until_epoch is not None else "until_resumed"
    )
    return {"paused": True, "paused_until": until_epoch, "mode": mode}


def is_today_note(item: dict[str, Any], today: str) -> bool:
    """True when the note was written today or its filename carries today's date."""
    mtime_day = time.strftime("%Y%m%d", time.localtime(item.get("mtime") or 0))
    name = str(item.get("name") or "")
    return mtime_day == today or name.startswith(today)


def scan_audio_dir(audio_dir: str) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Return (queue, notes) from VAULT_AUDIO_DIR. Raises OSError on scan failure."""
    queue: list[dict[str, Any]] = []
    notes: list[dict[str, Any]] = []
    with os.scandir(audio_dir) as entries:
        for entry in entries:
            if entry.name.startswith("."):
                continue
            try:
                if not entry.is_file():
                    continue
                st = entry.stat()
            except OSError:
                continue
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
    queue.sort(key=lambda item: item["mtime"])
    notes.sort(key=lambda item: item["mtime"], reverse=True)
    return queue, notes


def enrich_notes(notes: list[dict[str, Any]], vault_name: str, vault_root: str) -> None:
    today = time.strftime("%Y%m%d")
    for note in notes:
        note["relativePath"] = os.path.relpath(os.path.realpath(note["path"]), vault_root)
        note["vault"] = vault_name
        note["today"] = is_today_note(note, today)
        try:
            with open(note["path"], encoding="utf-8", errors="replace") as handle:
                note["content"] = handle.read(MAX_CONTENT_BYTES)
        except OSError:
            note["content"] = ""


def select_notes(notes: list[dict[str, Any]]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Keep every note from today, plus the most recent notes up to MAX_NOTES."""
    today_notes = [note for note in notes if note.get("today")]
    selected: list[dict[str, Any]] = []
    seen: set[str] = set()
    for note in today_notes + notes[:MAX_NOTES]:
        path = str(note.get("path") or "")
        if not path or path in seen:
            continue
        seen.add(path)
        selected.append(note)
    selected.sort(key=lambda item: item["mtime"], reverse=True)
    return selected, today_notes


def write_snapshot(snapshot: dict[str, Any]) -> None:
    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = OUT_PATH.with_name(f"{OUT_PATH.name}.tmp.{os.getpid()}")
    with open(tmp_path, "w", encoding="utf-8") as handle:
        json.dump(snapshot, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    os.replace(tmp_path, OUT_PATH)


def main() -> int:
    config_path = Path(os.environ.get("VOICE_MEMO_CONFIG", str(DEFAULT_CONFIG_PATH)))
    cfg = load_config(config_path)
    audio_dir = os.environ.get("VAULT_AUDIO_DIR") or cfg.get("VAULT_AUDIO_DIR", "")
    if not audio_dir:
        print("WARNING: VAULT_AUDIO_DIR not configured; skipping snapshot.", file=sys.stderr)
        return 1

    configured_vault = os.environ.get("OBSIDIAN_VAULT_NAME") or cfg.get("OBSIDIAN_VAULT_NAME", "")
    vault_name, vault_root = detect_vault_info(audio_dir, configured_vault)
    previous = load_previous_snapshot()
    pause = load_pause_state()

    scan_error = None
    try:
        queue, notes = scan_audio_dir(audio_dir)
        enrich_notes(notes, vault_name, vault_root)
        selected, today_notes = select_notes(notes)
    except OSError as exc:
        scan_error = str(exc)
        print(f"WARNING: could not scan {audio_dir} ({exc}); keeping previous snapshot notes.", file=sys.stderr)
        queue = previous.get("queue") if isinstance(previous.get("queue"), list) else []
        selected = previous.get("notes") if isinstance(previous.get("notes"), list) else []
        today_notes = previous.get("today_notes") if isinstance(previous.get("today_notes"), list) else []
        if previous.get("vault"):
            vault_name = str(previous.get("vault"))
        if previous.get("audio_dir"):
            audio_dir = str(previous.get("audio_dir"))

    snapshot = {
        "updated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        "audio_dir": audio_dir,
        "vault": vault_name,
        "queue": queue,
        "notes": selected,
        "today_notes": today_notes,
        "paused": pause["paused"],
        "paused_until": pause["paused_until"],
        "pause_mode": pause["mode"],
        "scan_error": scan_error,
    }
    write_snapshot(snapshot)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
