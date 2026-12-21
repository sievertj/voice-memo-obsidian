#!/usr/bin/env python3
"""Summarize a Whisper transcript into an Obsidian note via local Ollama.

After a successful summary, the raw transcript is saved as a Markdown note in
Archive/ with two-way Obsidian wikilinks to the summary note, and the archived
audio file is renamed to share the same YYYYMMDD_Title stem.

Long transcripts that do not fit the model context are split into overlapping
chunks, each chunk is condensed into detailed notes, and a final synthesis pass
merges them into one structured note, so nothing is silently cut off.

Usage:
    summarize_transcript.py <txt_path> <out_dir> <name> [archived_audio_path]
    summarize_transcript.py --reanalyze <note_md_path>
"""

from __future__ import annotations

import datetime
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Callable

EM_DASH = chr(0x2014)
BACKTICK = chr(96)
SOURCE_PLACEHOLDER = "SOURCE_LINK_PLACEHOLDER"
DEFAULT_CONFIG_PATH = Path.home() / ".config" / "voice-memo-obsidian" / "config.env"
STATE_DIR = Path.home() / ".local" / "state" / "voice-memo-watcher"
SNAPSHOT_SCRIPT = Path.home() / ".local" / "bin" / "write_snapshot.py"
DEFAULT_NUM_CTX = 16384
DEFAULT_NUM_PREDICT = 4096
PROMPT_OVERHEAD_TOKENS = 1200
CHARS_PER_TOKEN = 3
MIN_CHUNK_CHARS = 6000
CHUNK_OVERLAP = 400
OLLAMA_TIMEOUT_SECONDS = 600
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


def get_int_setting(cfg: dict[str, str], key: str, default: int) -> int:
    """Return a positive integer setting, falling back to default on bad input."""
    try:
        value = int(get_setting(cfg, key, str(default)))
    except ValueError:
        return default
    return value if value > 0 else default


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


NOTE_TEMPLATE_EN = f"""OUTPUT FORMAT:
# {{date_de}} \u00b7 <clear descriptive title derived from the content, max 8 words>

**Date:** {{date_de}}
**Participants:** names mentioned, each as a wikilink like [[Name]] (write "unknown" if none)
**Language:** language of the recording
**Source:** {SOURCE_PLACEHOLDER}

> **Note:** Automatic transcription. List any words or names that were likely misheard.

## Overview
3 to 5 full sentences capturing the context, the purpose and the main outcome.

## Detailed Notes by Topic
Group the discussion into "### <Topic>" subsections, one per distinct topic, in the order discussed.
Under each subsection write detailed bullet points that preserve specific facts, numbers,
amounts, dates, names, arguments, options compared, trade-offs and the reasoning behind them.
Use nested bullets for supporting detail. Put important terms in **bold**.

## Decisions
Concrete decisions that were made, each with its rationale (or "No explicit decisions").

## Open Questions & Risks
Unresolved questions, blockers and risks that were raised (or "None").

## Action Items
Checkboxes "- [ ] task (owner, deadline if mentioned)". Write "- [ ] None" if there are none.

Keep the {SOURCE_PLACEHOLDER} token exactly as written."""

NOTE_TEMPLATE_DE = f"""AUSGABEFORMAT:
# {{date_de}} \u00b7 <klarer, beschreibender Titel aus dem Inhalt, maximal 8 W\u00f6rter>

**Datum:** {{date_de}}
**Teilnehmer:** genannte Namen, jeweils als Wikilink wie [[Name]] (schreibe "unbekannt", falls keine)
**Sprache:** Sprache der Aufnahme
**Quelle:** {SOURCE_PLACEHOLDER}

> **Hinweis:** Automatische Transkription. Liste W\u00f6rter oder Namen auf, die vermutlich falsch verstanden wurden.

## Zusammenfassung
3 bis 5 vollst\u00e4ndige S\u00e4tze zu Kontext, Zweck und wichtigstem Ergebnis.

## Themen im Detail
Gliedere das Gespr\u00e4ch in "### <Thema>"-Abschnitte, einen pro Thema, in der besprochenen Reihenfolge.
Schreibe unter jedem Abschnitt detaillierte Stichpunkte mit konkreten Fakten, Zahlen, Betr\u00e4gen,
Daten, Namen, Argumenten, verglichenen Optionen, Abw\u00e4gungen und den Gr\u00fcnden daf\u00fcr.
Nutze verschachtelte Stichpunkte f\u00fcr Details. Setze wichtige Begriffe **fett**.

## Entscheidungen
Konkrete Entscheidungen, jeweils mit Begr\u00fcndung (oder "Keine expliziten Entscheidungen").

## Offene Fragen & Risiken
Ungekl\u00e4rte Fragen, Blocker und Risiken, die angesprochen wurden (oder "Keine").

## Action Items
Checkboxen "- [ ] Aufgabe (Verantwortliche Person, Frist falls genannt)". Schreibe "- [ ] Keine", falls es keine gibt.

Behalte das Token {SOURCE_PLACEHOLDER} exakt so bei."""

RULES_EN = """RULES:
- Write the entire note in English (or the exact language of the transcript if it is neither English nor German). Do NOT use German headings or labels.
- NEVER use em dashes (the long dash character). Use commas, colons, periods or a middle dot instead.
- Output ONLY Markdown, no preamble, no closing remarks, no code fences.
- Be thorough. This note replaces listening to the recording, so it must be usable as real meeting documentation.
- Do NOT flatten details into vague one-liners like "discussed the budget". Write what was actually said, for example the amount, the date, the options and why one was preferred.
- Do NOT omit concrete specifics mentioned in the transcript: numbers, prices, dates, deadlines, names, tools, places, versions, arguments and counterarguments.
- Do NOT invent facts that are not in the transcript."""

RULES_DE = """REGELN:
- Schreibe die gesamte Notiz auf Deutsch.
- Verwende NIEMALS Geviertstriche (den langen Gedankenstrich). Nutze stattdessen Kommas, Doppelpunkte, Punkte oder einen Mittelpunkt.
- Gib NUR Markdown aus, ohne Einleitung, ohne Schlussbemerkung, ohne Codebl\u00f6cke.
- Sei gr\u00fcndlich. Diese Notiz ersetzt das Anh\u00f6ren der Aufnahme und muss als echtes Besprechungsprotokoll taugen.
- Fasse Details NICHT zu vagen Einzeilern wie "Budget besprochen" zusammen. Schreibe, was tats\u00e4chlich gesagt wurde, zum Beispiel Betrag, Datum, Optionen und warum eine bevorzugt wurde.
- Lass KEINE konkreten Angaben aus dem Transkript weg: Zahlen, Preise, Daten, Fristen, Namen, Werkzeuge, Orte, Versionen, Argumente und Gegenargumente.
- Erfinde KEINE Fakten, die nicht im Transkript stehen."""

GERMAN_STOPWORDS = frozenset(
    (
        "und der die das nicht ist ich wir ein eine auch auf mit f\u00fcr fuer aber oder dass wenn "
        "noch schon sind haben wird werden kann k\u00f6nnen sehr hier dann also bei aus zum zur "
        "\u00fcber ueber"
    ).split()
)
ENGLISH_STOPWORDS = frozenset(
    (
        "the and that this with for are was were have has from they would there their about "
        "which could should what when your just into more some been will very also here then"
    ).split()
)
LANGUAGE_SAMPLE_CHARS = 15000
LANGUAGE_NAMES = {"en": "English", "de": "Deutsch"}


def detect_language(transcript: str) -> str:
    """Return "de" or "en" from a zero-dependency stopword count on the transcript start."""
    tokens = re.findall(r"[^\W\d_]+", transcript[:LANGUAGE_SAMPLE_CHARS].lower())
    de_hits = sum(1 for tok in tokens if tok in GERMAN_STOPWORDS)
    en_hits = sum(1 for tok in tokens if tok in ENGLISH_STOPWORDS)
    return "de" if de_hits > en_hits and de_hits >= 3 else "en"


def resolve_language(transcript: str, cfg: dict[str, str]) -> str:
    """Apply SUMMARY_LANGUAGE (auto, en/english, de/german) and return "de" or "en"."""
    setting = get_setting(cfg, "SUMMARY_LANGUAGE", "auto").strip().lower()
    if setting in ("de", "german", "deutsch"):
        return "de"
    if setting in ("en", "english"):
        return "en"
    return detect_language(transcript)


def note_template(lang: str, date_de: str) -> str:
    """Return the pure single-language output template."""
    template = NOTE_TEMPLATE_DE if lang == "de" else NOTE_TEMPLATE_EN
    return template.format(date_de=date_de)


def build_prompt(transcript: str, date_de: str, lang: str = "en") -> str:
    """Construct the single-pass summarization prompt for Ollama."""
    if lang == "de":
        return f"""Du verwandelst ein rohes automatisches Sprachtranskript in detaillierte, umsetzbare Obsidian-Besprechungsnotizen.

{RULES_DE}

{note_template(lang, date_de)}

TRANSKRIPT:
{transcript}
"""
    return f"""You turn a raw automatic voice transcript into detailed, actionable Obsidian meeting notes.

{RULES_EN}

{note_template(lang, date_de)}

TRANSCRIPT:
{transcript}
"""


def build_chunk_prompt(chunk: str, index: int, total: int, lang: str = "en") -> str:
    """Prompt that extracts every detail from one part of a long transcript."""
    if lang == "de":
        return f"""Du liest Teil {index} von {total} eines langen automatischen Sprachtranskripts.
Extrahiere detaillierte Notizen NUR aus DIESEM TEIL. Ein sp\u00e4terer Schritt f\u00fchrt alle Teile zusammen.

REGELN:
- Schreibe auf Deutsch.
- Verwende NIEMALS Geviertstriche (den langen Gedankenstrich).
- Gib NUR Markdown-Stichpunkte unter "### <Thema>"-\u00dcberschriften aus, ohne Einleitung.
- Bewahre JEDES Thema, jeden Fakt, jede Zahl, jeden Betrag, jedes Datum, jeden Namen, jedes Argument, jede Option, jede Abw\u00e4gung, Entscheidung, offene Frage und Aufgabe (mit verantwortlicher Person und Frist) aus diesem Teil.
- Markiere Entscheidungen mit "ENTSCHEIDUNG:", offene Fragen oder Risiken mit "FRAGE:" und Aufgaben mit "AUFGABE:".
- Fasse NICHT vage zusammen und erfinde NICHTS. Der Text kann mitten im Satz beginnen oder enden, weil sich die Teile leicht \u00fcberlappen.

TRANSKRIPT TEIL {index}/{total}:
{chunk}
"""
    return f"""You are reading part {index} of {total} of a long automatic voice transcript.
Extract detailed notes from THIS PART ONLY. Another step will merge all parts later.

RULES:
- Write in English (or the exact language of the transcript if it is neither English nor German). Do NOT use German headings or labels.
- NEVER use em dashes (the long dash character).
- Output ONLY Markdown bullet points grouped under "### <Topic>" headings, no preamble.
- Preserve EVERY topic, fact, number, amount, date, name, argument, option, trade-off, decision, open question and action item (with owner and deadline) in this part.
- Mark decisions with "DECISION:", open questions or risks with "QUESTION:" and tasks with "TODO:".
- Do NOT summarize vaguely and do NOT invent anything. The text may start or end mid-sentence because parts overlap slightly.

TRANSCRIPT PART {index}/{total}:
{chunk}
"""


def build_merge_prompt(chunk_notes: list[str], date_de: str, lang: str = "en") -> str:
    """Prompt that merges per-chunk notes into one structured note."""
    total = len(chunk_notes)
    if lang == "de":
        parts = "\n\n".join(f"--- NOTIZEN AUS TEIL {i}/{total} ---\n{notes}" for i, notes in enumerate(chunk_notes, 1))
        return f"""Du erh\u00e4ltst detaillierte Notizen aus aufeinanderfolgenden Teilen EINER langen Sprachaufnahme.
F\u00fchre sie zu einer detaillierten, umsetzbaren Obsidian-Besprechungsnotiz zusammen. Fasse Dopplungen
durch \u00fcberlappende Teile zusammen, aber behalte jedes konkrete Detail: Fakten, Zahlen, Daten, Namen,
Argumente, Optionen, Abw\u00e4gungen, Entscheidungen mit Begr\u00fcndung, offene Fragen und Aufgaben. Eintr\u00e4ge
mit ENTSCHEIDUNG:, FRAGE: und AUFGABE: geh\u00f6ren in die passenden Abschnitte.

{RULES_DE}

{note_template(lang, date_de)}

{parts}
"""
    parts = "\n\n".join(f"--- NOTES FROM PART {i}/{total} ---\n{notes}" for i, notes in enumerate(chunk_notes, 1))
    return f"""You receive detailed notes extracted from consecutive parts of ONE long voice recording.
Merge them into one detailed, actionable Obsidian meeting note. Combine duplicates caused by
overlapping parts, but keep every concrete detail: facts, numbers, dates, names, arguments,
options, trade-offs, decisions with rationale, open questions and action items. Items marked
DECISION:, QUESTION: and TODO: belong in the matching sections.

{RULES_EN}

{note_template(lang, date_de)}

{parts}
"""


def transcript_budget(num_ctx: int, num_predict: int) -> int:
    """Characters of transcript that safely fit one prompt next to the output budget."""
    return max(MIN_CHUNK_CHARS, (num_ctx - num_predict - PROMPT_OVERHEAD_TOKENS) * CHARS_PER_TOKEN)


def _find_break(text: str, start: int, end: int) -> int:
    """Return the best split position in text[start:end], preferring paragraph, sentence, word."""
    window = text[start:end]
    min_pos = len(window) // 2
    para = window.rfind("\n\n")
    if para >= min_pos:
        return start + para + 2
    sentence = max(window.rfind(mark) for mark in (". ", "! ", "? ", ".\n", "!\n", "?\n"))
    if sentence >= min_pos:
        return start + sentence + 2
    space = max(window.rfind(" "), window.rfind("\n"))
    if space >= min_pos:
        return start + space + 1
    return end


def split_into_chunks(text: str, max_chars: int, overlap: int = CHUNK_OVERLAP) -> list[str]:
    """Split text into chunks of at most max_chars on clean boundaries, with overlap."""
    text = text.strip()
    if max_chars <= 0 or len(text) <= max_chars:
        return [text] if text else []
    overlap = max(0, min(overlap, max_chars // 4))
    chunks: list[str] = []
    start = 0
    while start < len(text):
        end = start + max_chars
        if end >= len(text):
            chunks.append(text[start:].strip())
            break
        cut = _find_break(text, start, end)
        chunks.append(text[start:cut].strip())
        next_start = cut - overlap
        if overlap:
            space = text.find(" ", next_start, cut)
            if space != -1:
                next_start = space + 1
        start = max(next_start, start + 1)
    return [c for c in chunks if c]


def call_ollama(url: str, model: str, prompt: str, num_ctx: int, num_predict: int = DEFAULT_NUM_PREDICT) -> str:
    """Call Ollama /api/generate with keep_alive=0 to free unified memory immediately."""
    payload = {
        "model": model,
        "prompt": prompt,
        "stream": False,
        "keep_alive": 0,
        "options": {"num_ctx": num_ctx, "temperature": 0.2, "num_predict": num_predict},
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=OLLAMA_TIMEOUT_SECONDS) as resp:
        body = json.loads(resp.read().decode("utf-8"))
        return str(body.get("response", "")).strip()


def strip_fences(note: str) -> str:
    """Remove a wrapping Markdown code fence if the model added one."""
    fence = BACKTICK * 3
    if note.startswith(fence):
        note = note.split("\n", 1)[1] if "\n" in note else ""
    if note.rstrip().endswith(fence):
        note = note.rstrip()[:-3]
    return note


ProgressCallback = Callable[[str, str], None]


def make_progress_reporter(label: str) -> ProgressCallback:
    """Return a callback that updates status.json and prints a flushed Live Log line."""

    def report(detail: str, message: str) -> None:
        write_status("summarizing", f"{label} ({detail})")
        print(message, flush=True)

    return report


def generate_note(
    transcript: str,
    date_de: str,
    cfg: dict[str, str],
    lang: str | None = None,
    label: str = "transcript",
    progress_cb: ProgressCallback | None = None,
) -> str:
    """Run the single-pass or chunk-and-merge pipeline and return the cleaned note.

    progress_cb(detail, message) is called before every Ollama call, so both normal
    runs and --reanalyze runs report live progress to status.json and the Live Log.
    """
    model = get_setting(cfg, "OLLAMA_MODEL", "mistral-nemo:latest")
    ollama_url = get_setting(cfg, "OLLAMA_URL", "http://127.0.0.1:11434/api/generate")
    num_ctx = get_int_setting(cfg, "OLLAMA_NUM_CTX", DEFAULT_NUM_CTX)
    num_predict = get_int_setting(cfg, "OLLAMA_NUM_PREDICT", DEFAULT_NUM_PREDICT)
    lang = lang or resolve_language(transcript, cfg)

    def report(detail: str, message: str) -> None:
        if progress_cb is not None:
            progress_cb(detail, message)
        else:
            print(message, flush=True)

    budget = transcript_budget(num_ctx, num_predict)
    if len(transcript) <= budget:
        report("1/1", f"Summarizing {label} (single pass, {len(transcript)} chars, lang={lang})...")
        note = call_ollama(ollama_url, model, build_prompt(transcript, date_de, lang), num_ctx, num_predict)
    else:
        chunks = split_into_chunks(transcript, budget, CHUNK_OVERLAP)
        total = len(chunks)
        print(f"Long transcript ({len(transcript)} chars, lang={lang}): summarizing in {total} chunks", flush=True)
        chunk_notes: list[str] = []
        for idx, chunk in enumerate(chunks, 1):
            report(f"chunk {idx}/{total}", f"Summarizing {label}: chunk {idx}/{total} ({len(chunk)} chars)...")
            part = call_ollama(ollama_url, model, build_chunk_prompt(chunk, idx, total, lang), num_ctx, num_predict)
            if part:
                chunk_notes.append(strip_em_dashes(strip_fences(part)).strip())
        if not chunk_notes:
            return ""
        report(f"merging {total} chunks", f"Summarizing {label}: merging {total} chunks into final note...")
        note = call_ollama(ollama_url, model, build_merge_prompt(chunk_notes, date_de, lang), num_ctx, num_predict)
    return strip_em_dashes(strip_fences(note)) if note else ""


def apply_heading(note: str, date_de: str, fallback_title: str) -> tuple[str, str]:
    """Normalize the first heading to '# DD.MM.YYYY \u00b7 Title' and return (note, title)."""
    title = ""
    heading_match = re.search(r"^#\s+(.+)$", note, re.M)
    if heading_match:
        title = heading_match.group(1).split("\u00b7")[-1].strip().strip("*").strip()
    if not title:
        title = fallback_title or "Voice Note"
    heading = f"# {date_de} \u00b7 {title}"
    if heading_match:
        note = note[: heading_match.start()] + heading + note[heading_match.end() :]
    else:
        note = heading + "\n\n" + note
    return note, title


def title_from_stem(name: str) -> str:
    """Derive a readable title from a YYYYMMDD_Title stem."""
    return re.sub(r"^\d{8}(_\d{6})?_?", "", name).replace("_", " ").strip() or "Voice Note"


def atomic_write(path: str, content: str) -> None:
    """Write UTF-8 text atomically via a PID-scoped temporary file."""
    tmp_path = f"{path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as handle:
        handle.write(content)
    os.replace(tmp_path, path)


def strip_transcript_header(markdown: str) -> str:
    """Return only the raw transcript from an Archive/<stem>_transcript.md note."""
    lines = markdown.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "---":
            return "\n".join(lines[i + 1 :]).strip()
    return markdown.strip()


def find_reanalyze_sources(note_path: Path) -> tuple[str, Path, Path | None] | None:
    """Locate the archived transcript (and audio, if any) for a summary note."""
    stem = note_path.stem
    archive = note_path.parent / "Archive"
    tr_md = archive / f"{stem}_transcript.md"
    tr_txt = archive / f"{stem}.txt"
    if tr_md.is_file():
        transcript = strip_transcript_header(tr_md.read_text(encoding="utf-8", errors="replace"))
        source = tr_md
    elif tr_txt.is_file():
        transcript = tr_txt.read_text(encoding="utf-8", errors="replace").strip()
        source = tr_txt
    else:
        return None
    audio: Path | None = None
    if archive.is_dir():
        for candidate in sorted(archive.glob(f"{stem}.*")):
            if candidate.suffix in (".txt", ".md") or ".tmp." in candidate.name:
                continue
            if candidate.is_file():
                audio = candidate
                break
    return transcript, source, audio


def write_status(state: str, file_name: str) -> bool:
    """Write status.json for the menu bar app, returning True on success."""
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        status = {"state": state, "file": file_name, "updated": int(time.time())}
        atomic_write(str(STATE_DIR / "status.json"), json.dumps(status) + "\n")
        return True
    except OSError:
        return False


def refresh_snapshot() -> None:
    """Refresh snapshot.json right away so the menu bar preview shows the new note."""
    if not SNAPSHOT_SCRIPT.is_file():
        return
    try:
        cmd = [str(SNAPSHOT_SCRIPT)] if os.access(SNAPSHOT_SCRIPT, os.X_OK) else [sys.executable, str(SNAPSHOT_SCRIPT)]
        subprocess.run(cmd, check=False, timeout=60)
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"WARNING: could not refresh snapshot ({exc})")


def reanalyze(note_arg: str) -> int:
    """Re-summarize an existing note in place from its archived transcript."""
    note_path = Path(note_arg).expanduser().resolve()
    if note_path.suffix != ".md":
        print(f"ERROR: expected a .md note, got {note_path}", file=sys.stderr)
        return 1
    out_dir = note_path.parent
    stem = note_path.stem
    found = find_reanalyze_sources(note_path)
    if found is None:
        print(
            f"ERROR: no archived transcript for {stem} (looked for Archive/{stem}_transcript.md and Archive/{stem}.txt)",
            file=sys.stderr,
        )
        return 1
    transcript, source, audio = found
    if not transcript:
        print(f"ERROR: archived transcript {source} is empty", file=sys.stderr)
        return 1

    config_path = Path(os.environ.get("VOICE_MEMO_CONFIG", str(DEFAULT_CONFIG_PATH)))
    cfg = load_config(config_path)
    recorded_dt = derive_date(stem, str(note_path if note_path.exists() else source))
    date_de = recorded_dt.strftime("%d.%m.%Y")

    wrote_status = write_status("summarizing", f"{stem}.md")
    try:
        lang = resolve_language(transcript, cfg)
        print(f"Re-analyzing {stem} from {source} (lang={lang})", flush=True)
        try:
            note = generate_note(transcript, date_de, cfg, lang, f"{stem}.md", make_progress_reporter(f"{stem}.md"))
        except Exception as exc:
            print(f"ERROR: Ollama not reachable or failed ({exc}). Note left unchanged.", file=sys.stderr)
            return 1
        if not note:
            print("ERROR: Ollama returned empty response. Note left unchanged.", file=sys.stderr)
            return 1

        note, _title = apply_heading(note, date_de, title_from_stem(stem))
        is_german = lang == "de" or "**Datum:**" in note
        link_label = "Transkript" if is_german else "Transcript"
        if source.name.endswith("_transcript.md"):
            src_md = f"[[{stem}_transcript|{link_label}]]"
        else:
            src_md = f"Whisper transcript ({BACKTICK}Archive/{source.name}{BACKTICK})"
        if audio is not None:
            src_md += f" (Audio: Archive/{audio.name})"
        if SOURCE_PLACEHOLDER in note:
            note = note.replace(SOURCE_PLACEHOLDER, src_md)
        else:
            note += f"\n\n**{'Quelle' if is_german else 'Source'}:** {src_md}\n"

        md_path = out_dir / f"{stem}.md"
        atomic_write(str(md_path), note.rstrip() + "\n")
        print(f"Note re-analyzed: {md_path}", flush=True)
        print(f"Done: {md_path}", flush=True)
    finally:
        if wrote_status:
            write_status("idle", "")
    refresh_snapshot()
    return 0


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "--reanalyze":
        if len(argv) != 3:
            print("Usage: summarize_transcript.py --reanalyze <note_md_path>", file=sys.stderr)
            return 2
        return reanalyze(argv[2])

    if len(argv) < 4:
        print(
            "Usage: summarize_transcript.py <txt_path> <out_dir> <name> [archived_audio_path]\n"
            "       summarize_transcript.py --reanalyze <note_md_path>",
            file=sys.stderr,
        )
        return 2

    txt_path, out_dir, name = argv[1], argv[2], argv[3]
    audio_path = argv[4] if len(argv) > 4 and os.path.isfile(argv[4]) else None
    archive_dir = os.path.dirname(os.path.abspath(txt_path))

    config_path = Path(os.environ.get("VOICE_MEMO_CONFIG", str(DEFAULT_CONFIG_PATH)))
    cfg = load_config(config_path)

    with open(txt_path, encoding="utf-8", errors="replace") as handle:
        transcript = handle.read().strip()
    if not transcript:
        print("WARNING: empty transcript, no note written")
        return 0

    recorded_dt = derive_date(name, audio_path or txt_path)
    date_de = recorded_dt.strftime("%d.%m.%Y")
    date_id = recorded_dt.strftime("%Y%m%d")

    lang = resolve_language(transcript, cfg)
    label = os.path.basename(txt_path)
    try:
        note = generate_note(transcript, date_de, cfg, lang, label, make_progress_reporter(label))
    except Exception as exc:
        print(f"WARNING: Ollama not reachable or failed ({exc}). Transcript kept at {txt_path}")
        return 1

    if not note:
        print("WARNING: Ollama returned empty response")
        return 1

    note, title = apply_heading(note, date_de, title_from_stem(name))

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
    is_german = lang == "de" or "**Datum:**" in note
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
    print(f"Done: {md_path}", flush=True)
    refresh_snapshot()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
