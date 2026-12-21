#!/usr/bin/env python3
"""Regression checks for snapshot notes, scan failures, and pause expiry."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SNAPSHOT = ROOT / "scripts" / "write_snapshot.py"
PAUSE = ROOT / "scripts" / "pause_control.py"


class SnapshotAndPauseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.audio = self.home / "vault" / "Inbox" / "Audio"
        self.audio.mkdir(parents=True)
        self.state = self.home / ".local" / "state" / "voice-memo-watcher"
        self.state.mkdir(parents=True)
        self.config_dir = self.home / ".config" / "voice-memo-obsidian"
        self.config_dir.mkdir(parents=True)
        (self.config_dir / "config.env").write_text(
            f'VAULT_AUDIO_DIR="{self.audio}"\nOBSIDIAN_VAULT_NAME="TestVault"\n',
            encoding="utf-8",
        )
        self.env = os.environ.copy()
        self.env["HOME"] = str(self.home)
        self.env["VOICE_MEMO_CONFIG"] = str(self.config_dir / "config.env")
        self.env["VAULT_AUDIO_DIR"] = str(self.audio)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_script(self, script: Path, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(script), *args],
            env=self.env,
            check=False,
            capture_output=True,
            text=True,
        )

    def test_snapshot_includes_today_notes_and_content(self) -> None:
        today = time.strftime("%Y%m%d")
        older = self.audio / "20200101_Old_Meeting.md"
        current = self.audio / f"{today}_Today_Meeting.md"
        older.write_text("# Old\n", encoding="utf-8")
        current.write_text("# Today\nVisible note body\n", encoding="utf-8")
        os.utime(older, (1_577_836_800, 1_577_836_800))

        result = self.run_script(SNAPSHOT)
        self.assertEqual(result.returncode, 0, result.stderr)

        snapshot = json.loads((self.state / "snapshot.json").read_text(encoding="utf-8"))
        names = [item["name"] for item in snapshot["notes"]]
        today_names = [item["name"] for item in snapshot["today_notes"]]
        self.assertIn(current.name, names)
        self.assertIn(current.name, today_names)
        self.assertNotIn(older.name, today_names)
        today_note = next(item for item in snapshot["notes"] if item["name"] == current.name)
        self.assertIn("Visible note body", today_note["content"])
        self.assertTrue(today_note["today"])
        self.assertEqual(today_note["vault"], "TestVault")

    def test_scan_failure_keeps_previous_notes(self) -> None:
        note = self.audio / "20261221_Keep_Me.md"
        note.write_text("# Keep\n", encoding="utf-8")
        first = self.run_script(SNAPSHOT)
        self.assertEqual(first.returncode, 0, first.stderr)

        missing = self.home / "missing-audio"
        self.env["VAULT_AUDIO_DIR"] = str(missing)
        second = self.run_script(SNAPSHOT)
        self.assertEqual(second.returncode, 0, second.stderr)

        snapshot = json.loads((self.state / "snapshot.json").read_text(encoding="utf-8"))
        names = [item["name"] for item in snapshot["notes"]]
        self.assertIn(note.name, names)
        self.assertTrue(snapshot.get("scan_error"))

    def test_pause_expires_and_check_exit_codes(self) -> None:
        pause_file = self.state / "pause.json"
        paused = self.run_script(PAUSE, "pause", "--seconds", "30", "--file", str(pause_file))
        self.assertEqual(paused.returncode, 0, paused.stderr)
        check_paused = self.run_script(PAUSE, "check", "--file", str(pause_file))
        self.assertEqual(check_paused.returncode, 0)

        state = json.loads(pause_file.read_text(encoding="utf-8"))
        state["paused_until"] = int(time.time()) - 5
        pause_file.write_text(json.dumps(state), encoding="utf-8")

        check_expired = self.run_script(PAUSE, "check", "--file", str(pause_file))
        self.assertEqual(check_expired.returncode, 1)
        expired = json.loads(pause_file.read_text(encoding="utf-8"))
        self.assertFalse(expired["paused"])

        indefinite = self.run_script(PAUSE, "pause", "--file", str(pause_file))
        self.assertEqual(indefinite.returncode, 0, indefinite.stderr)
        resumed = self.run_script(PAUSE, "resume", "--file", str(pause_file))
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        check_resumed = self.run_script(PAUSE, "check", "--file", str(pause_file))
        self.assertEqual(check_resumed.returncode, 1)


if __name__ == "__main__":
    unittest.main()
