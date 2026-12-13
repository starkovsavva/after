"""Read-only, local comparison of one reference voice against a meeting.

The caller supplies the approved pair and exact transcript digests. Nothing from
this operation is persisted. An inconclusive comparison returns no speaker key.
"""
from __future__ import annotations

from contextlib import ExitStack
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import stat
import sys
import wave

import job_settings

DATA_ERROR = "Данные встречи изменились или недоступны. Повторите сравнение голосов."
AUDIO_ERROR = "Для сравнения голосов нужен исходный звук обеих встреч в формате WAV."
MODEL_ERROR = "Локальная модель сравнения голосов недоступна. Проверьте модели в настройках."
RATE = 16_000
MAX_SPEAKERS = 8
MAX_SEGMENTS = 50_000
MAX_TRANSCRIPT = 16 * 1024 * 1024
MEETING_ID = re.compile(r"[a-zA-Z0-9_-]{1,128}")
SPEAKER_ID = re.compile(r"speaker_[0-9]{1,6}")
DIGEST = re.compile(r"[0-9a-f]{64}")

# Conservative cosine cutoffs for suggestions, not calibrated probabilities.
# Repeated samples must agree, and a close second speaker vetoes the suggestion.
MATCH = 0.78
MARGIN = 0.12
CONSISTENCY = 0.55
SAMPLE_MATCH = 0.65


class ComparisonError(RuntimeError):
    """Only fixed, non-sensitive messages may reach the worker protocol."""


def _open(stack, parent, name, limit=None):
    """Pin each path component and reject replacements before returning a match."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW_ANY", os.O_NOFOLLOW) | os.O_NONBLOCK
    fd = os.open(name, flags | (os.O_DIRECTORY if limit is None else 0), dir_fd=parent)
    stack.callback(os.close, fd)
    original = os.fstat(fd)
    if limit is not None and (not stat.S_ISREG(original.st_mode) or original.st_nlink != 1
                              or original.st_uid != os.getuid() or not 0 < original.st_size <= limit):
        raise ValueError()

    def verify():
        try:
            current = os.stat(name, dir_fd=parent, follow_symlinks=False)
        except OSError:
            raise ComparisonError(DATA_ERROR) from None
        if not os.path.samestat(original, current) or (limit is not None and
                (original.st_size, original.st_mtime_ns, original.st_ctime_ns) !=
                (current.st_size, current.st_mtime_ns, current.st_ctime_ns)):
            raise ComparisonError(DATA_ERROR)

    stack.callback(verify)
    return fd


def _library(stack, root):
    # macOS aliases these two system directories. Do not resolve caller-
    # controlled links elsewhere in the supplied absolute library path.
    if sys.platform == "darwin" and root.parts[1:2] in (("tmp",), ("var",)):
        root = Path("/private", *root.parts[1:])
    if hasattr(os, "O_NOFOLLOW_ANY"):
        return _open(stack, None, root)
    parent = None
    for part in root.parts:
        parent = _open(stack, parent, part)
    return parent


def _request(root, target):
    value = job_settings.snapshot()["voiceComparison"]
    if (not root.is_absolute() or ".." in root.parts or target.parent != root / "meetings"
            or not MEETING_ID.fullmatch(target.name)
            or not isinstance(value, dict) or set(value) != {"referenceID", "referenceSpeaker", "referenceSHA256", "targetSHA256"}
            or not all(isinstance(item, str) for item in value.values())
            or not MEETING_ID.fullmatch(value["referenceID"]) or target.name == value["referenceID"]
            or not SPEAKER_ID.fullmatch(value["referenceSpeaker"])
            or not DIGEST.fullmatch(value["referenceSHA256"]) or not DIGEST.fullmatch(value["targetSHA256"])):
        raise ComparisonError(DATA_ERROR)
    return value


def _segments(stack, directory, digest):
    fd = _open(stack, directory, "transcript.json", MAX_TRANSCRIPT)
    with os.fdopen(fd, "rb", closefd=False) as source:
        raw = source.read(MAX_TRANSCRIPT + 1)
    if len(raw) > MAX_TRANSCRIPT or hashlib.sha256(raw).hexdigest() != digest:
        raise ComparisonError(DATA_ERROR)
    rows = json.loads(raw)["segments"]
    if not isinstance(rows, list) or len(rows) > MAX_SEGMENTS:
        raise ComparisonError(DATA_ERROR)
    return rows


def _ranges(rows, frames, only=None):
    spans, voices = [], {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("speaker"), str):
            raise ComparisonError(DATA_ERROR)
        start, end, speaker = row.get("start"), row.get("end"), row["speaker"]
        if (not all(type(t) in (int, float) and math.isfinite(t) for t in (start, end))
                or not 0 <= start <= end):
            raise ComparisonError(DATA_ERROR)
        remote = speaker not in ("self", "unknown")
        if remote and not SPEAKER_ID.fullmatch(speaker):
            raise ComparisonError(DATA_ERROR)
        eligible = remote and (only is None or speaker == only)
        if eligible:
            voices.setdefault(speaker, [])
            if len(voices) > MAX_SPEAKERS:
                return {}
        exact = all(row.get(key, False) is False for key in ("overlap", "timingApproximate", "_approximateTiming"))
        clean = eligible and exact and isinstance(row.get("text"), str) and bool(row["text"].strip())
        if start < end:
            spans.append((start, end, speaker, clean))

    # Unmarked concurrent turns, including self and unknown, invalidate both
    # clips. The running maximum also catches long enclosing turns.
    spans.sort()
    previous_end = 0
    for i, (start, end, speaker, clean) in enumerate(spans):
        overlap = previous_end > start or (i + 1 < len(spans) and spans[i + 1][0] < end)
        previous_end = max(previous_end, end)
        if not clean or overlap or end > frames / RATE:
            continue
        left, right = math.ceil(start * RATE) + RATE // 5, math.floor(end * RATE) - RATE // 5
        if right - left >= 2 * RATE:
            voices[speaker].append((left, right))
    return voices


def _windows(spans):
    longest = sorted(spans, key=lambda span: span[1] - span[0], reverse=True)[:3]
    if len(longest) == 1:
        left, right = longest[0]
        if right - left >= 5 * RATE:
            middle = (left + right) // 2
            longest = [(left, middle), (middle, right)]
    for left, right in longest:
        count = min(right - left, 4 * RATE)
        yield (left + right - count) // 2, count


def _audio(stack, directory, rows, only=None):
    fd = _open(stack, directory, "audio.wav", 2**32)
    # Parse a bounded header, then seek directly to selected PCM frames.
    header = io.BytesIO(os.pread(fd, 64 * 1024, 0))
    with wave.open(header, "rb") as wav:
        frames, offset = wav.getnframes(), header.tell()
        if (wav.getframerate() != RATE or wav.getnchannels() != 1 or wav.getsampwidth() != 2
                or wav.getcomptype() != "NONE" or frames <= 0 or offset + frames * 2 > os.fstat(fd).st_size):
            raise ComparisonError(AUDIO_ERROR)
    return fd, offset, _ranges(rows, frames, only)


def _extractor(fd):
    import sherpa_onnx
    # Sherpa opens the installed model twice. Darwin /dev/fd would share
    # the first read's EOF, so use the pinned file's volume and inode.
    info = os.fstat(fd)
    path = f"/.vol/{info.st_dev}/{info.st_ino}" if sys.platform == "darwin" else f"/proc/self/fd/{fd}"
    if not os.path.samestat(info, os.stat(path)):
        raise ComparisonError(MODEL_ERROR)
    config = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=path, num_threads=2, provider="cpu")
    if not config.validate():
        raise ComparisonError(MODEL_ERROR)
    return sherpa_onnx.SpeakerEmbeddingExtractor(config)


def _profile(model, audio, speaker):
    import numpy as np
    fd, offset, voices = audio
    vectors, total = [], 0
    for start, count in _windows(voices[speaker]):
        raw = os.pread(fd, count * 2, offset + start * 2)
        if len(raw) != count * 2:
            raise ComparisonError(AUDIO_ERROR)
        samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
        # Reject silence, DC, short impulses and heavy clipping.
        blocks = samples[:count // 1600 * 1600].reshape(-1, 1600)
        if np.mean(blocks.std(axis=1) > 0.005) < 0.5 or np.mean(np.abs(samples) >= 0.999) > 0.02:
            continue
        stream = model.create_stream()
        stream.accept_waveform(RATE, samples)
        stream.input_finished()
        if not model.is_ready(stream):
            continue
        vector = np.array(model.compute(stream), dtype=np.float64)
        norm = np.linalg.norm(vector)
        if vector.ndim != 1 or not 2 <= vector.size <= 4096 or not math.isfinite(norm) or norm < 1e-8:
            return None
        vector /= norm
        if any(other @ vector < CONSISTENCY for other in vectors):
            return None
        vectors.append(vector)
        total += count
    if len(vectors) < 2 or total < 5 * RATE:
        return None
    center = np.sum(vectors, axis=0)
    return center / np.linalg.norm(center), vectors


def _match(model, reference, speaker, target):
    if speaker not in reference[2] or not target[2]:
        return None
    anchor = _profile(model, reference, speaker)
    if anchor is None:
        return None
    center, samples = anchor
    scores = []
    # Include already named speakers: omitting a rival can manufacture a lead.
    for key in target[2]:
        profile = _profile(model, target, key)
        if profile is None:
            return None
        candidate, clips = profile
        weakest = min(min(clip @ center for clip in clips), min(clip @ candidate for clip in samples))
        scores.append((candidate @ center, weakest, key))
    scores.sort(reverse=True)
    best, weakest, key = scores[0]
    if best < MATCH or weakest < SAMPLE_MATCH or (len(scores) > 1 and best - scores[1][0] < MARGIN):
        return None
    return key


def compare(root: Path, target: Path) -> str | None:
    failure = DATA_ERROR
    try:
        request = _request(root, target)
        with ExitStack() as stack:
            base = _library(stack, root)
            meetings = _open(stack, base, "meetings")
            ref = _open(stack, meetings, request["referenceID"])
            dst = _open(stack, meetings, target.name)
            if os.path.samestat(os.fstat(ref), os.fstat(dst)):
                raise ComparisonError(DATA_ERROR)
            source_rows = _segments(stack, ref, request["referenceSHA256"])
            target_rows = _segments(stack, dst, request["targetSHA256"])
            failure = AUDIO_ERROR
            speaker = request["referenceSpeaker"]
            source = _audio(stack, ref, source_rows, speaker)
            destination = _audio(stack, dst, target_rows)
            failure = MODEL_ERROR
            cache = _open(stack, base, "cache")
            models = _open(stack, cache, "speakers")
            weights = _open(stack, models, "nemo_en_titanet_small.onnx", 256 * 1024 * 1024)
            return _match(_extractor(weights), source, speaker, destination)
    except ComparisonError:
        raise
    except Exception:
        # Never pass parser text, paths, provider exceptions or model data to stdout.
        raise ComparisonError(failure) from None
