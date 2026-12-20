#!/usr/bin/env python3
"""Summarize a Whisper transcript into an Obsidian note via local Ollama.

After a successful summary, the raw transcript is saved as a Markdown note in
Archive/ with two-way Obsidian wikilinks to the summary note, and the archived
audio file is renamed to share the same YYYYMMDD_Title stem.

Usage:
    summarize_transcript.py <txt_path> <out_dir> <name> [archived_audio_path]
"""

from __future__ import annotations

import datetime
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

EM_DASH = chr(0x2014)
BACKTICK = chr(96)
SOURCE_PLACEHOLDER = "QUELLE_PLACEHOLDER"
DEFAULT_CONFIG_PATH = Path.home() / ".config" / "voice-memo-obsidian" / "config.env"
UMLAUT_MAP = (
    ("\u00e4", "ae"),
    ("\u00f6", "oe"),
    ("\u00fc", "ue"),
    ("\u00c4", "Ae"),
    ("\u00d6", "Oe"),
    ("\u00dc", "Ue"),
    ("\u00df", "ss"),
)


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


def get_setting(cfg: dict[str, str], key: str, default: str) -> str:
    """Return environment override, config.env value, or default."""
    env_val = os.environ.get(key)
    if env_val is not None and env_val != "":
        return env_val
    cfg_val = cfg.get(key)
    if cfg_val is not None and cfg_val != "":
        return cfg_val
    return default


def derive_date(name: str, fallback_path: str) -> datetime.datetime:
    """Extract YYYYMMDD date from the filename or fall back to file mtime."""
    match = re.match(r"(20\d{6})", name)
    if match:
        try:
            return datetime.datetime.strptime(match.group(1), "%Y%m%d")
        except ValueError:
            pass
    return datetime.datetime.fromtimestamp(os.path.getmtime(fallback_path))


def sanitize_stem(title: str) -> str:
    """Build a filename-safe ASCII stem with words joined by underscores."""
    cleaned = title
    for src, dst in UMLAUT_MAP:
        cleaned = cleaned.replace(src, dst)
    cleaned = re.sub(r"[^A-Za-z0-9]+", "_", cleaned).strip("_")[:70].strip("_")
    return cleaned or "Voice_Note"


def strip_em_dashes(text: str) -> str:
    """Replace em dashes with commas for clean typography."""
    return text.replace(f" {EM_DASH} ", ", ").replace(EM_DASH, ", ")


def build_prompt(transcript: str, date_de: str) -> str:
    """Construct the summarization prompt for Ollama."""
    return f"""You turn a raw automatic voice transcript into a clean Obsidian note.

RULES:
- Write the note in the SAME language as the transcript (German transcript = German note, English transcript = English note).
- NEVER use em dashes (the long dash character). Use commas, colons, periods or a middle dot instead.
- Output ONLY Markdown, no preamble, no code fences.
- First line must be: # {date_de} \u00b7 <short clean meeting title derived from the content, max 8 words>
- Then these lines (translate labels to English if the transcript is English):
**Datum:** {date_de}
**Teilnehmer:** names mentioned, each as a wikilink like [[Name]] (write "unbekannt" if none)
**Sprache:** language of the recording
**Quelle:** {SOURCE_PLACEHOLDER}

> **Hinweis:** Automatische Transkription. Note any words that were likely misheard.

## Kernthemen
Bullet points with the key topics and a concise summary, important terms in **bold**.

## Entscheidungen
Bullet points with decisions made (or "Keine expliziten Entscheidungen").

## Action Items
Checkboxes "- [ ] task (owner, deadline if mentioned)".

TRANSCRIPT:
{transcript[:60000]}
"""


def call_ollama(url: str, model: str, prompt: str, num_ctx: int) -> str:
    """Call Ollama /api/generate with keep_alive=0 to free unified memory immediately."""
    payload = {
        "model": model,
        "prompt": prompt,
        "stream": False,
        "keep_alive": 0,
        "options": {"num_ctx": num_ctx},
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=300) as resp:
        body = json.loads(resp.read().decode("utf-8"))
        return str(body.get("response", "")).strip()


def atomic_write(path: str, content: str) -> None:
    """Write UTF-8 text atomically via a PID-scoped temporary file."""
    tmp_path = f"{path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as handle:
        handle.write(content)
    os.replace(tmp_path, path)


def main(argv: list[str]) -> int:
    if len(argv) < 4:
        print(
            "Usage: summarize_transcript.py <txt_path> <out_dir> <name> [archived_audio_path]",
            file=sys.stderr,
        )
        return 2

    txt_path, out_dir, name = argv[1], argv[2], argv[3]
    audio_path = argv[4] if len(argv) > 4 and os.path.isfile(argv[4]) else None
    archive_dir = os.path.dirname(os.path.abspath(txt_path))

    config_path = Path(os.environ.get("VOICE_MEMO_CONFIG", str(DEFAULT_CONFIG_PATH)))
    cfg = load_config(config_path)
    model = get_setting(cfg, "OLLAMA_MODEL", "mistral-nemo:latest")
    ollama_url = get_setting(cfg, "OLLAMA_URL", "http://127.0.0.1:11434/api/generate")
    try:
        num_ctx = int(get_setting(cfg, "OLLAMA_NUM_CTX", "8192"))
    except ValueError:
        num_ctx = 8192

    with open(txt_path, encoding="utf-8", errors="replace") as handle:
        transcript = handle.read().strip()
    if not transcript:
        print("WARNING: empty transcript, no note written")
        return 0

    recorded_dt = derive_date(name, audio_path or txt_path)
    date_de = recorded_dt.strftime("%d.%m.%Y")
    date_id = recorded_dt.strftime("%Y%m%d")

    prompt = build_prompt(transcript, date_de)
    try:
        note = call_ollama(ollama_url, model, prompt, num_ctx)
    except Exception as exc:
        print(f"WARNING: Ollama not reachable or failed ({exc}). Transcript kept at {txt_path}")
        return 1

    if not note:
        print("WARNING: Ollama returned empty response")
        return 1

    fence = BACKTICK * 3
    if note.startswith(fence):
        note = note.split("\n", 1)[1] if "\n" in note else ""
    if note.rstrip().endswith(fence):
        note = note.rstrip()[:-3]
    note = strip_em_dashes(note)

    # Extract or derive a clean heading
    title = ""
    heading_match = re.search(r"^#\s+(.+)$", note, re.M)
    if heading_match:
        title = heading_match.group(1).split("\u00b7")[-1].strip().strip("*").strip()
    if not title:
        title = re.sub(r"^\d{8}(_\d{6})?_?", "", name).replace("_", " ").strip() or "Voice Note"
    heading = f"# {date_de} \u00b7 {title}"
    if heading_match:
        note = note[: heading_match.start()] + heading + note[heading_match.end() :]
    else:
        note = heading + "\n\n" + note

    # Filename-safe title: words joined by underscores
    safe_title = sanitize_stem(title)
    audio_ext = os.path.splitext(audio_path)[1] if audio_path else ""

    def stem_taken(candidate: str) -> bool:
        if os.path.exists(os.path.join(out_dir, f"{candidate}.md")):
            return True
        if os.path.exists(os.path.join(archive_dir, f"{candidate}_transcript.md")):
            return True
        txt_candidate = os.path.join(archive_dir, f"{candidate}.txt")
        if os.path.exists(txt_candidate) and os.path.abspath(txt_candidate) != os.path.abspath(txt_path):
            return True
        if audio_path:
            audio_candidate = os.path.join(archive_dir, f"{candidate}{audio_ext}")
            if os.path.exists(audio_candidate) and os.path.abspath(audio_candidate) != os.path.abspath(audio_path):
                return True
        return False

    base_stem = f"{date_id}_{safe_title}"
    stem = base_stem
    suffix = 2
    while stem_taken(stem):
        stem = f"{base_stem}_{suffix}"
        suffix += 1

    # Rename archived audio to match the summary stem (never overwrite)
    final_audio = audio_path
    if audio_path:
        new_audio = os.path.join(archive_dir, f"{stem}{audio_ext}")
        try:
            if os.path.abspath(new_audio) != os.path.abspath(audio_path) and not os.path.exists(new_audio):
                os.rename(audio_path, new_audio)
                print(f"Audio renamed: {new_audio}")
            final_audio = new_audio
        except OSError as exc:
            print(f"WARNING: could not rename audio ({exc}), keeping {audio_path}")
    audio_name = os.path.basename(final_audio) if final_audio else ""

    # Write raw transcript as Markdown in Archive/ with backlink to summary note
    is_german = "**Datum:**" in note
    tr_stem = f"{stem}_transcript"
    tr_path = os.path.join(archive_dir, f"{tr_stem}.md")
    tr_lines = [
        f"# Transkript: {title}" if is_german else f"# Transcript: {title}",
        "",
        f"**{'Zusammenfassung' if is_german else 'Summary'}:** [[{stem}]]",
        f"**{'Datum' if is_german else 'Date'}:** {date_de}",
        f"**Audio:** Archive/{audio_name}" if audio_name else "**Audio:** -",
        "",
        "---",
        "",
        strip_em_dashes(transcript),
    ]

    tr_ok = False
    try:
        atomic_write(tr_path, "\n".join(tr_lines).rstrip() + "\n")
        tr_ok = os.path.getsize(tr_path) > 0
    except OSError as exc:
        print(f"WARNING: could not write transcript note ({exc}), keeping {txt_path}")

    if tr_ok:
        try:
            os.remove(txt_path)
        except OSError as exc:
            print(f"WARNING: could not remove {txt_path} ({exc})")
        link_label = "Transkript" if is_german else "Transcript"
        audio_suffix = f" (Audio: Archive/{audio_name})" if audio_name else ""
        src_md = f"[[{tr_stem}|{link_label}]]{audio_suffix}"
    else:
        src_md = f"Whisper transcript ({BACKTICK}Archive/{os.path.basename(txt_path)}{BACKTICK})"

    if SOURCE_PLACEHOLDER in note:
        note = note.replace(SOURCE_PLACEHOLDER, src_md)
    else:
        note += f"\n\n**{'Quelle' if is_german else 'Source'}:** {src_md}\n"

    md_path = os.path.join(out_dir, f"{stem}.md")
    atomic_write(md_path, note.rstrip() + "\n")
    print(f"Transcript: {tr_path if tr_ok else txt_path}")
    print(f"Note written: {md_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
