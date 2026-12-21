#!/usr/bin/env python3
"""Read and write Voice Memo pipeline pause / snooze state.

The menu bar app and the background scripts share one file:
~/.local/state/voice-memo-watcher/pause.json

{
  "paused": true,
  "paused_until": 1735689600,   // unix seconds, or null for until resumed
  "paused_at": 1735686000,
  "mode": "timed"               // "timed" or "until_resumed"
}

A timed pause expires automatically the next time any caller loads the file.
Voice memos recorded while paused stay unmarked so they are imported after resume.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path
from typing import Any

STATE_DIR = Path.home() / ".local" / "state" / "voice-memo-watcher"
PAUSE_PATH = STATE_DIR / "pause.json"


def _atomic_write(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f"{path.name}.tmp.{os.getpid()}")
    with open(tmp_path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    os.replace(tmp_path, path)


def idle_state() -> dict[str, Any]:
    return {
        "paused": False,
        "paused_until": None,
        "paused_at": None,
        "mode": None,
    }


def load_state(path: Path | None = None, now: float | None = None) -> dict[str, Any]:
    """Return the current pause state, clearing it when a timed pause has expired."""
    pause_path = path or PAUSE_PATH
    current = idle_state()
    if pause_path.is_file():
        try:
            raw = json.loads(pause_path.read_text(encoding="utf-8"))
        except (OSError, ValueError, TypeError):
            raw = {}
        if isinstance(raw, dict):
            current["paused"] = bool(raw.get("paused"))
            until = raw.get("paused_until")
            current["paused_until"] = int(until) if isinstance(until, (int, float)) else None
            paused_at = raw.get("paused_at")
            current["paused_at"] = int(paused_at) if isinstance(paused_at, (int, float)) else None
            mode = raw.get("mode")
            current["mode"] = mode if mode in ("timed", "until_resumed") else None

    clock = time.time() if now is None else now
    if current["paused"] and current["paused_until"] is not None and clock >= current["paused_until"]:
        current = idle_state()
        try:
            _atomic_write(pause_path, current)
        except OSError:
            pass
    elif not current["paused"]:
        current = idle_state()
    return current


def is_paused(path: Path | None = None, now: float | None = None) -> bool:
    return bool(load_state(path, now=now).get("paused"))


def set_pause(
    paused_until: int | None = None,
    path: Path | None = None,
    now: float | None = None,
) -> dict[str, Any]:
    """Pause until resumed when paused_until is None, otherwise until that epoch."""
    pause_path = path or PAUSE_PATH
    clock = int(time.time() if now is None else now)
    if paused_until is not None and paused_until <= clock:
        return resume(path=pause_path)
    state = {
        "paused": True,
        "paused_until": paused_until,
        "paused_at": clock,
        "mode": "timed" if paused_until is not None else "until_resumed",
    }
    _atomic_write(pause_path, state)
    return state


def resume(path: Path | None = None) -> dict[str, Any]:
    pause_path = path or PAUSE_PATH
    state = idle_state()
    _atomic_write(pause_path, state)
    return state


def status_payload(path: Path | None = None, now: float | None = None) -> dict[str, Any]:
    state = load_state(path, now=now)
    clock = time.time() if now is None else now
    remaining = None
    if state["paused"] and state["paused_until"] is not None:
        remaining = max(0, int(state["paused_until"] - clock))
    return {
        **state,
        "remaining_seconds": remaining,
        "path": str(path or PAUSE_PATH),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Pause or resume Voice Memo processing.")
    parser.add_argument(
        "command",
        choices=("check", "status", "pause", "resume"),
        help="check exits 0 when paused; status prints JSON; pause/resume update state",
    )
    parser.add_argument("--seconds", type=int, default=None, help="Timed pause length in seconds")
    parser.add_argument("--until", type=int, default=None, help="Timed pause end as unix epoch seconds")
    parser.add_argument("--file", default=None, help="Override pause.json path")
    args = parser.parse_args(argv)

    path = Path(args.file).expanduser() if args.file else PAUSE_PATH

    if args.command == "check":
        return 0 if is_paused(path) else 1
    if args.command == "status":
        json.dump(status_payload(path), sys.stdout, ensure_ascii=False)
        sys.stdout.write("\n")
        return 0
    if args.command == "resume":
        json.dump(resume(path), sys.stdout, ensure_ascii=False)
        sys.stdout.write("\n")
        return 0

    until = args.until
    if args.seconds is not None:
        if args.seconds <= 0:
            print("ERROR: --seconds must be positive", file=sys.stderr)
            return 2
        until = int(time.time()) + args.seconds
    json.dump(set_pause(until, path=path), sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
