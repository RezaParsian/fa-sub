#!/usr/bin/env python3
"""Helper utilities for whisper-fa-kit (TinyASR engine):
  1. plan-chunks: Split long audio at Silero VAD silence boundaries for safe resume & zero drift.
  2. glossary-terms: Extract the correct spellings from glossary.txt to bias recognition toward them.
  3. merge-and-clean: Group TinyASR word timestamps of all chunks into subtitle cues, normalize
     Persian script, strip repetitions, apply the glossary, wrap lines cleanly on word boundaries,
     and repair timestamps.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import List, Tuple


# ---------------------------------------------------------------------------
# SRT data model & parsing
# ---------------------------------------------------------------------------

TS_RE = re.compile(
    r"(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})"
)

PERSIAN_CHAR_RE = re.compile(r"[\u0600-\u06FF]")
WORD_CHAR_RE = re.compile(r"[\w\u0600-\u06FF]", re.UNICODE)


@dataclass
class Cue:
    start_ms: int
    end_ms: int
    text: str


def to_ms(h: str, m: str, s: str, ms: str) -> int:
    ms_padded = ms.ljust(3, "0")[:3]
    return ((int(h) * 3600 + int(m) * 60 + int(s)) * 1000) + int(ms_padded)


def format_ts(ms: int, sep: str = ",") -> str:
    if ms < 0:
        ms = 0
    total_s, rem_ms = divmod(ms, 1000)
    h, rem_s = divmod(total_s, 3600)
    m, s = divmod(rem_s, 60)
    return f"{h:02d}:{m:02d}:{s:02d}{sep}{rem_ms:03d}"


def parse_srt(path: Path) -> List[Cue]:
    if not path.exists():
        return []
    raw = path.read_text(encoding="utf-8-sig", errors="replace")
    raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    blocks = re.split(r"\n\s*\n", raw.strip())
    cues: List[Cue] = []
    for block in blocks:
        lines = [ln.strip() for ln in block.split("\n") if ln.strip()]
        if not lines:
            continue
        ts_idx = -1
        ts_match = None
        for idx, ln in enumerate(lines[:2]):
            m = TS_RE.search(ln)
            if m:
                ts_idx = idx
                ts_match = m
                break
        if ts_match is None:
            continue
        start_ms = to_ms(*ts_match.groups()[:4])
        end_ms = to_ms(*ts_match.groups()[4:])
        text = " ".join(lines[ts_idx + 1 :]).strip()
        if text:
            cues.append(Cue(start_ms=start_ms, end_ms=end_ms, text=text))
    return cues


# ---------------------------------------------------------------------------
# VAD chunk planner
# ---------------------------------------------------------------------------

def parse_vad_json(path: str) -> List[Tuple[float, float]]:
    """Speech segments [[start, end], ...] in seconds, as printed by `fa-transcribe vad`."""
    if not path or not Path(path).exists():
        return []
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8") or "[]")
    except json.JSONDecodeError:
        return []
    segs: List[Tuple[float, float]] = []
    for item in data:
        try:
            s, e = float(item[0]), float(item[1])
        except (TypeError, ValueError, IndexError):
            continue
        if e > s:
            segs.append((s, e))
    segs.sort()
    return segs


def plan_chunks(
    segments: List[Tuple[float, float]],
    duration: float,
    target_s: float,
    max_s: float,
) -> List[dict]:
    if duration <= 0:
        return []
    if duration <= max_s or not segments:
        # Short file or VAD found nothing -> single chunk (or simple fixed split if very long & no VAD)
        if duration <= max_s:
            return [{"index": 0, "start": 0.0, "end": round(duration, 3)}]
        chunks = []
        pos = 0.0
        idx = 0
        while pos < duration - 0.5:
            end = min(duration, pos + target_s)
            chunks.append({"index": idx, "start": round(pos, 3), "end": round(end, 3)})
            pos = end
            idx += 1
        return chunks

    # Walk VAD speech segments and choose natural silence midpoints near target_s
    chunks = []
    n = len(segments)
    i = 0
    chunk_start = 0.0
    min_s = max(30.0, target_s * 0.6)

    while i < n:
        # Advance while within target_s, looking for the best silence gap in [min_s, max_s]
        best_split_idx = None
        best_gap = -1.0
        j = i
        while j < n:
            seg_end = segments[j][1]
            elapsed = seg_end - chunk_start
            if j + 1 < n:
                next_start = segments[j + 1][0]
                gap = max(0.0, next_start - seg_end)
            else:
                gap = 0.0

            if elapsed >= min_s and j + 1 < n:
                # Score gap: prefer longer silence, slight bonus when near target_s
                proximity = 1.0 - min(abs(elapsed - target_s) / max(target_s, 1.0), 0.7)
                score = gap * (0.5 + proximity)
                if score > best_gap:
                    best_gap = score
                    best_split_idx = j

            if elapsed >= max_s:
                break
            j += 1

        if j >= n - 1 and (segments[-1][1] - chunk_start) <= max_s * 1.15:
            # Remaining audio fits in the final chunk
            chunks.append(
                {
                    "index": len(chunks),
                    "start": round(chunk_start, 3),
                    "end": round(duration, 3),
                }
            )
            break

        split_idx = best_split_idx if best_split_idx is not None else min(j, n - 1)
        if split_idx >= n - 1:
            chunks.append(
                {
                    "index": len(chunks),
                    "start": round(chunk_start, 3),
                    "end": round(duration, 3),
                }
            )
            break

        seg_end = segments[split_idx][1]
        next_start = segments[split_idx + 1][0]
        if next_start > seg_end:
            split_time = seg_end + min((next_start - seg_end) / 2.0, 0.5)
        else:
            split_time = seg_end

        split_time = max(chunk_start + 1.0, min(split_time, duration))
        chunks.append(
            {
                "index": len(chunks),
                "start": round(chunk_start, 3),
                "end": round(split_time, 3),
            }
        )
        chunk_start = split_time
        i = split_idx + 1

    if not chunks:
        return [{"index": 0, "start": 0.0, "end": round(duration, 3)}]
    return chunks


# ---------------------------------------------------------------------------
# Persian text normalization & hallucination guard
# ---------------------------------------------------------------------------

NON_SPEECH_BRACKET_RE = re.compile(r"[\[\(♪♫][^\]\)]{0,32}[\]\)♪♫]")
PUNCT_STRIP_RE = re.compile(r"[^\w\u0600-\u06FF]+", re.UNICODE)


def normalize_persian(text: str) -> str:
    # Unify Arabic & Urdu forms to standard Persian
    text = text.replace("\u064a", "\u06cc")  # ي -> ی
    text = text.replace("\u0649", "\u06cc")  # ى -> ی
    text = text.replace("\u06d2", "\u06cc")  # ے -> ی
    text = text.replace("\u0643", "\u06a9")  # ك -> ک
    text = text.replace("\u06c1", "\u0647")  # ہ -> ه
    text = text.replace("\u06be", "\u0647")  # ھ -> ه
    text = text.replace("\u0688", "\u062f")  # ڈ -> د
    text = text.replace("\u0679", "\u062a")  # ٹ -> ت
    text = text.replace("\u0691", "\u0631")  # ڑ -> ر
    text = text.replace("\u06ba", "\u0646")  # ں -> ن
    # Remove stray CJK characters when mixed into Persian text (multilingual model glitch)
    if PERSIAN_CHAR_RE.search(text):
        text = re.sub(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+", " ", text)
    # Remove bidi/control garbage from raw output (we add RLM cleanly if requested)
    text = re.sub(r"[\u200e\u200f\u202a-\u202e\ufeff]", "", text)
    # Remove music notes & short non-speech tags
    text = text.replace("♪", " ").replace("♫", " ")
    text = NON_SPEECH_BRACKET_RE.sub(" ", text)
    # Collapse ZWNJ runs and strip stray ZWNJ next to whitespace/punctuation
    text = re.sub(r"\u200c+", "\u200c", text)
    text = re.sub(r"(?:^|\s)\u200c+|\u200c+(?:\s|$)", " ", text)
    # Normalize whitespace and punctuation spacing
    text = re.sub(r"\s+", " ", text).strip()
    text = re.sub(r"\s+([،؛؟!.؟,:])", r"\1", text)
    return text


def _norm_token(tok: str) -> str:
    return PUNCT_STRIP_RE.sub("", tok).lower()


def collapse_repetitions(text: str) -> str:
    """Collapse stuck n-gram loops like 'باستیل باستیل باستیل...' or 'و اینجا به اینجا به اینجا...'."""
    words = text.split()
    if len(words) < 3:
        return text

    normed = [_norm_token(w) for w in words]

    # Try phrase lengths from 1 up to 6 words
    changed = True
    while changed:
        changed = False
        n = len(words)
        for k in range(1, min(7, n // 3 + 1)):
            i = 0
            out_words: List[str] = []
            out_norm: List[str] = []
            while i < n:
                phrase = normed[i : i + k]
                if len(phrase) == k and any(phrase):
                    reps = 1
                    while i + (reps + 1) * k <= n and normed[
                        i + reps * k : i + (reps + 1) * k
                    ] == phrase:
                        reps += 1
                    # 3+ consecutive repeats is a Whisper hallucination loop
                    if reps >= 3:
                        out_words.extend(words[i : i + k])
                        out_norm.extend(phrase)
                        i += reps * k
                        changed = True
                        continue
                out_words.append(words[i])
                out_norm.append(normed[i])
                i += 1
            if changed:
                words = out_words
                normed = out_norm
                break

    return " ".join(words).strip()


def is_meaningful(text: str) -> bool:
    return bool(WORD_CHAR_RE.search(text))


# ---------------------------------------------------------------------------
# User glossary replacements (glossary.txt)
# ---------------------------------------------------------------------------

GlossaryRule = Tuple[re.Pattern, str]


def load_glossary(path: Path) -> List[GlossaryRule]:
    if not path or not path.exists():
        return []
    pairs: List[Tuple[str, str]] = []
    for raw_line in path.read_text(encoding="utf-8-sig", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        sep = None
        for candidate in ("=>", "->", "="):
            if candidate in line:
                sep = candidate
                break
        if sep is None:
            continue
        src, dst = line.split(sep, 1)
        src = normalize_persian(src)
        dst = normalize_persian(dst)
        if src:
            pairs.append((src, dst))

    # Longest phrases first so multi-word rules win over single-word rules
    pairs.sort(key=lambda kv: len(kv[0]), reverse=True)
    rules: List[GlossaryRule] = []
    for src, dst in pairs:
        pat = re.compile(
            r"(?<![\w\u0600-\u06FF\u200c])" + re.escape(src) + r"(?![\w\u0600-\u06FF\u200c])",
            re.IGNORECASE | re.UNICODE,
        )
        rules.append((pat, dst))
    return rules


def apply_glossary(text: str, rules: List[GlossaryRule]) -> str:
    if not rules:
        return text
    for pat, dst in rules:
        text = pat.sub(dst, text)
    return re.sub(r"\s+", " ", text).strip()


def glossary_targets(path: Path) -> List[str]:
    """The correct spellings (right-hand side) of glossary.txt, unique, in file order."""
    if not path or not path.exists():
        return []
    seen = set()
    out: List[str] = []
    for raw_line in path.read_text(encoding="utf-8-sig", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        for candidate in ("=>", "->", "="):
            if candidate in line:
                dst = normalize_persian(line.split(candidate, 1)[1])
                if dst and dst not in seen:
                    seen.add(dst)
                    out.append(dst)
                break
    return out


# ---------------------------------------------------------------------------
# TinyASR word timestamps -> subtitle cues
# ---------------------------------------------------------------------------

SENTENCE_END_RE = re.compile(r"[.!?\u061f\u2026]+[\"'»)\]]*$")  # . ! ? ؟ …
CLAUSE_END_RE = re.compile(r"[,\u060c;\u061b:]+[\"'»)\]]*$")      # , ، ; ؛ :


def load_words(path: Path) -> List[dict]:
    if not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8") or "[]")
    except json.JSONDecodeError:
        return []
    return [w for w in data if isinstance(w, dict) and "text" in w]


def words_to_cues(
    words: List[dict],
    offset_s: float = 0.0,
    max_chars: int = 42,
    max_gap_s: float = 0.8,
    max_dur_s: float = 7.0,
) -> List[Cue]:
    """Group word-timed tokens into cues: break on pauses, sentence/clause ends, length and duration."""
    # 1. Merge "join" pieces (written without a space) into their previous token; drop paragraph marks
    tokens: List[List] = []  # [text, start, end]
    for w in words:
        text = str(w.get("text", ""))
        if not text.strip():
            continue
        try:
            start = float(w.get("start", 0.0)) + offset_s
            end = float(w.get("end", start)) + offset_s
        except (TypeError, ValueError):
            continue
        if w.get("join") and tokens:
            tokens[-1][0] += text.strip()
            tokens[-1][2] = max(tokens[-1][2], end)
        else:
            tokens.append([text.strip(), start, max(end, start)])

    # 2. Group tokens
    groups: List[List[List]] = []
    cur: List[List] = []
    cur_len = 0
    for tok in tokens:
        if cur:
            prev = cur[-1]
            gap = tok[1] - prev[2]
            new_len = cur_len + 1 + len(tok[0])
            brk = (
                gap > max_gap_s
                or new_len > max_chars
                or (tok[2] - cur[0][1]) > max_dur_s
                or (SENTENCE_END_RE.search(prev[0]) and cur_len >= max_chars * 0.35)
                or (CLAUSE_END_RE.search(prev[0]) and cur_len >= max_chars * 0.6)
            )
            if brk:
                groups.append(cur)
                cur, cur_len = [], 0
        cur.append(tok)
        cur_len = len(tok[0]) if cur_len == 0 else cur_len + 1 + len(tok[0])
    if cur:
        groups.append(cur)

    cues = [
        Cue(
            start_ms=int(round(g[0][1] * 1000)),
            end_ms=int(round(g[-1][2] * 1000)),
            text=" ".join(t[0] for t in g),
        )
        for g in groups
    ]

    # 3. Keep each cue on screen long enough to read: linger up to 1.2 s minimum, never into the next cue
    for i, cue in enumerate(cues):
        limit = cues[i + 1].start_ms if i + 1 < len(cues) else cue.end_ms + 1500
        want = max(cue.end_ms + 200, cue.start_ms + 1200)
        cue.end_ms = max(cue.end_ms, min(want, limit))
    return cues


# ---------------------------------------------------------------------------
# Balanced word-boundary wrapping & cue splitting
# ---------------------------------------------------------------------------

def wrap_balanced_lines(words: List[str], max_len: int, max_lines: int) -> List[str]:
    """Pack words into up to max_lines balanced lines, never splitting a word."""
    full = " ".join(words)
    if len(full) <= max_len or max_lines <= 1 or len(words) <= 1:
        return [full]

    if max_lines == 2:
        # Pick split point that keeps both lines <= max_len and minimizes length imbalance
        best_split = None
        best_diff = 10**9
        for idx in range(1, len(words)):
            l1 = " ".join(words[:idx])
            l2 = " ".join(words[idx:])
            if len(l1) <= max_len and len(l2) <= max_len:
                diff = abs(len(l1) - len(l2))
                if diff < best_diff:
                    best_diff = diff
                    best_split = idx
        if best_split is not None:
            return [" ".join(words[:best_split]), " ".join(words[best_split:])]

    # Greedy fallback
    lines: List[str] = []
    cur: List[str] = []
    cur_len = 0
    for w in words:
        add = len(w) if not cur else len(w) + 1
        if cur and cur_len + add > max_len:
            lines.append(" ".join(cur))
            cur = [w]
            cur_len = len(w)
        else:
            cur.append(w)
            cur_len += add
    if cur:
        lines.append(" ".join(cur))
    return lines


def split_words_into_balanced_chunks(words: List[str], max_chars: int) -> List[List[str]]:
    """Split words into the minimum number of balanced word-boundary chunks <= max_chars."""
    full = " ".join(words)
    if len(full) <= max_chars or len(words) <= 1:
        return [words]

    # First pass: greedy count to determine minimum chunk count K
    greedy: List[List[str]] = []
    cur: List[str] = []
    cur_len = 0
    for w in words:
        add = len(w) if not cur else len(w) + 1
        if cur and cur_len + add > max_chars:
            greedy.append(cur)
            cur = [w]
            cur_len = len(w)
        else:
            cur.append(w)
            cur_len += add
    if cur:
        greedy.append(cur)

    k = len(greedy)
    if k <= 1:
        return greedy

    # Second pass: aim for balanced target length per chunk (~total / k)
    target = len(full) / k
    balanced: List[List[str]] = []
    cur = []
    cur_len = 0
    remaining_len = len(full)

    for idx, w in enumerate(words):
        add = len(w) if not cur else len(w) + 1
        chunks_left = k - len(balanced)
        if chunks_left > 1 and cur:
            # Would adding w push us over max_chars, OR is splitting now closer to balanced target?
            if cur_len + add > max_chars:
                balanced.append(cur)
                cur = [w]
                cur_len = len(w)
                continue
            avg_needed = remaining_len / chunks_left
            if cur_len >= avg_needed * 0.85 and abs((cur_len + add) - target) > abs(
                cur_len - target
            ):
                # Ensure remaining words still fit in remaining chunks
                rest_len = sum(len(x) for x in words[idx:]) + max(0, len(words) - idx - 1)
                if rest_len <= (chunks_left - 1) * max_chars:
                    balanced.append(cur)
                    cur = [w]
                    cur_len = len(w)
                    continue
        cur.append(w)
        cur_len += add
        remaining_len -= len(w) + (1 if idx > 0 else 0)

    if cur:
        balanced.append(cur)

    return balanced


def split_cue_cleanly(cue: Cue, max_len: int, max_lines: int) -> List[Cue]:
    words = cue.text.split()
    if not words:
        return []
    max_cue_chars = max_len * max_lines
    chunks = split_words_into_balanced_chunks(words, max_cue_chars)
    if len(chunks) == 1:
        lines = wrap_balanced_lines(chunks[0], max_len, max_lines)
        return [Cue(cue.start_ms, cue.end_ms, "\n".join(lines))]

    total_dur = max(cue.end_ms - cue.start_ms, len(chunks) * 400)
    weights = [max(len(" ".join(ch)), 1) for ch in chunks]
    total_w = sum(weights)

    out: List[Cue] = []
    cur_start = cue.start_ms
    acc_w = 0
    for idx, (ch, w) in enumerate(zip(chunks, weights)):
        acc_w += w
        if idx == len(chunks) - 1:
            cur_end = cue.start_ms + total_dur
        else:
            cur_end = cue.start_ms + int(round(total_dur * acc_w / total_w))
            cur_end = max(cur_end, cur_start + 300)
        lines = wrap_balanced_lines(ch, max_len, max_lines)
        out.append(Cue(cur_start, cur_end, "\n".join(lines)))
        cur_start = cur_end
    return out


# ---------------------------------------------------------------------------
# Merging, deduplication & timestamp repair
# ---------------------------------------------------------------------------

def merge_and_clean(
    raw_cues: List[Cue],
    max_len: int = 42,
    max_lines: int = 1,
    rtl_mark: bool = False,
    glossary_rules: List[GlossaryRule] | None = None,
) -> List[Cue]:
    cleaned: List[Cue] = []
    prev_norm = ""
    repeat_streak = 0

    for cue in raw_cues:
        text = normalize_persian(cue.text)
        text = collapse_repetitions(text)
        if glossary_rules:
            text = apply_glossary(text, glossary_rules)
        if not is_meaningful(text):
            continue

        norm_key = _norm_token(text)
        if norm_key and norm_key == prev_norm:
            repeat_streak += 1
            # Drop repeated identical hallucinated cues
            if repeat_streak >= 1 and (
                not cleaned or (cue.start_ms - cleaned[-1].end_ms) < 4000
            ):
                continue
        else:
            prev_norm = norm_key
            repeat_streak = 0

        start_ms = max(0, cue.start_ms)
        end_ms = cue.end_ms
        if end_ms <= start_ms:
            # Repair zero/negative duration using ~65ms per character (min 700ms, max 4500ms)
            est = max(700, min(4500, len(text) * 65))
            end_ms = start_ms + est

        for sub in split_cue_cleanly(Cue(start_ms, end_ms, text), max_len, max_lines):
            cleaned.append(sub)

    # Sort by start_ms stably and repair overlaps / tiny durations
    cleaned.sort(key=lambda c: (c.start_ms, c.end_ms))

    final: List[Cue] = []
    for cue in cleaned:
        if final:
            prev = final[-1]
            if cue.start_ms < prev.end_ms:
                if cue.start_ms > prev.start_ms + 250:
                    prev.end_ms = cue.start_ms
                else:
                    cue.start_ms = prev.end_ms
            if cue.end_ms <= cue.start_ms:
                cue.end_ms = cue.start_ms + 400

        text = cue.text
        if rtl_mark:
            rtl_lines = []
            for ln in text.split("\n"):
                if PERSIAN_CHAR_RE.search(ln):
                    rtl_lines.append("\u200f" + ln)
                else:
                    rtl_lines.append(ln)
            text = "\n".join(rtl_lines)

        final.append(Cue(cue.start_ms, cue.end_ms, text))

    return final


def write_srt_atomic(cues: List[Cue], out_path: Path) -> None:
    lines: List[str] = []
    for idx, cue in enumerate(cues, start=1):
        lines.append(f"{idx}\n{format_ts(cue.start_ms)} --> {format_ts(cue.end_ms)}\n{cue.text}\n")
    content = "\n".join(lines)
    tmp_path = out_path.with_name(out_path.name + ".tmp")
    tmp_path.write_text(content, encoding="utf-8")
    os.replace(tmp_path, out_path)


def write_vtt_atomic(cues: List[Cue], out_path: Path) -> None:
    lines: List[str] = ["WEBVTT\n"]
    for cue in cues:
        lines.append(f"{format_ts(cue.start_ms, '.')} --> {format_ts(cue.end_ms, '.')}\n{cue.text}\n")
    content = "\n".join(lines)
    tmp_path = out_path.with_name(out_path.name + ".tmp")
    tmp_path.write_text(content, encoding="utf-8")
    os.replace(tmp_path, out_path)


def write_txt_atomic(cues: List[Cue], out_path: Path) -> None:
    text = " ".join(c.text.replace("\n", " ").strip() for c in cues if c.text.strip())
    content = (text + "\n") if text else ""
    tmp_path = out_path.with_name(out_path.name + ".tmp")
    tmp_path.write_text(content, encoding="utf-8")
    os.replace(tmp_path, out_path)


# ---------------------------------------------------------------------------
# CLI entrypoints
# ---------------------------------------------------------------------------

def cmd_plan_chunks(args: argparse.Namespace) -> int:
    segs = parse_vad_json(args.vad_json)
    chunks = plan_chunks(segs, args.duration, args.target_chunk_s, args.max_chunk_s)
    out = Path(args.out)
    out.write_text(json.dumps(chunks, ensure_ascii=False, indent=2), encoding="utf-8")
    print(len(chunks))
    return 0


def cmd_glossary_terms(args: argparse.Namespace) -> int:
    terms = glossary_targets(Path(args.glossary))
    Path(args.out).write_text("\n".join(terms) + ("\n" if terms else ""), encoding="utf-8")
    print(len(terms))
    return 0


def cmd_merge_and_clean(args: argparse.Namespace) -> int:
    raw_cues: List[Cue] = []
    max_chars = args.max_len * max(args.max_lines, 1)
    if args.input:
        # A single TinyASR words JSON (or, for convenience, an existing SRT to re-clean)
        src = Path(args.input)
        if src.suffix.lower() == ".srt":
            raw_cues = parse_srt(src)
        else:
            raw_cues = words_to_cues(load_words(src), 0.0, max_chars)
    else:
        chunks = json.loads(Path(args.chunks).read_text(encoding="utf-8"))
        chunks_dir = Path(args.chunks_dir)
        for ch in chunks:
            idx = ch["index"]
            offset_s = float(ch["start"])
            max_end_ms = int(round(float(ch["end"]) * 1000.0)) + 500
            words = load_words(chunks_dir / f"chunk_{idx:04d}.json")
            for cue in words_to_cues(words, offset_s, max_chars):
                cue.end_ms = min(cue.end_ms, max_end_ms)
                raw_cues.append(cue)

    glossary_rules: List[GlossaryRule] = []
    if not args.no_glossary:
        gpath = Path(args.glossary) if args.glossary else Path(__file__).with_name("glossary.txt")
        glossary_rules = load_glossary(gpath)

    final_cues = merge_and_clean(
        raw_cues,
        max_len=args.max_len,
        max_lines=args.max_lines,
        rtl_mark=args.rtl,
        glossary_rules=glossary_rules,
    )
    write_srt_atomic(final_cues, Path(args.output))
    written = [args.output]
    if args.vtt:
        write_vtt_atomic(final_cues, Path(args.vtt))
        written.append(args.vtt)
    if args.txt:
        write_txt_atomic(final_cues, Path(args.txt))
        written.append(args.txt)
    extra = f" (glossary: {len(glossary_rules)} rules)" if glossary_rules else ""
    print(f"Wrote {len(final_cues)} cues to {', '.join(written)}{extra}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="whisper-fa-kit helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_plan = sub.add_parser("plan-chunks")
    p_plan.add_argument("--vad-json", default="")
    p_plan.add_argument("--duration", type=float, required=True)
    p_plan.add_argument("--target-chunk-s", type=float, default=180.0)
    p_plan.add_argument("--max-chunk-s", type=float, default=240.0)
    p_plan.add_argument("--out", required=True)
    p_plan.set_defaults(func=cmd_plan_chunks)

    p_terms = sub.add_parser("glossary-terms")
    p_terms.add_argument("--glossary", required=True)
    p_terms.add_argument("--out", required=True)
    p_terms.set_defaults(func=cmd_glossary_terms)

    p_merge = sub.add_parser("merge-and-clean")
    p_merge.add_argument("--input", default="")
    p_merge.add_argument("--chunks", default="")
    p_merge.add_argument("--chunks-dir", default="")
    p_merge.add_argument("--output", required=True)
    p_merge.add_argument("--vtt", default="")
    p_merge.add_argument("--txt", default="")
    p_merge.add_argument("--max-len", type=int, default=42)
    p_merge.add_argument("--max-lines", type=int, default=1)
    p_merge.add_argument("--rtl", action="store_true")
    p_merge.add_argument("--glossary", default="")
    p_merge.add_argument("--no-glossary", action="store_true")
    p_merge.set_defaults(func=cmd_merge_and_clean)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
