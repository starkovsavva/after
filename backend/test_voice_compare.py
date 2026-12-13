"""Generated mono tones and a stand-in for only Sherpa's embedding boundary."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch
import wave

import numpy as np

import engine
import voice_compare as voice


def turn(key, start, end, **fields):
    return dict(speaker=key, start=start, end=end, text="private invented utterance", **fields)


def tone(path, levels):
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, voice.RATE, 0, "NONE", ""))
        signal = np.sin(np.arange(voice.RATE * 4) * (2 * np.pi * 200 / voice.RATE))
        for level in levels:
            wav.writeframes(np.rint(level * signal).astype("<i2").tobytes())


def transcript(directory, rows):
    raw = json.dumps({"segments": rows}, indent=2).encode() + b"\n"
    (directory / "transcript.json").write_bytes(raw)
    return hashlib.sha256(raw).hexdigest()


class Embeddings:
    def __init__(self):
        self.vectors = {4000: [2, 0], 8000: [0.9, 0.2], 12000: [0, 3]}
        self.calls = []
        self.on_compute = None

    def create_stream(self):
        return self

    def accept_waveform(self, rate, samples):
        if rate != 16000 or len(samples) > 4 * rate:
            raise AssertionError("Unbounded audio")
        self.calls.append(round(float(np.max(np.abs(samples))) * 32768))

    def input_finished(self):
        pass

    def is_ready(self, _):
        return True

    def compute(self, _):
        if self.on_compute:
            self.on_compute()
        return self.vectors[self.calls[-1]]


class VoiceComparisonTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.weights = self.root / "cache/speakers/nemo_en_titanet_small.onnx"
        self.weights.parent.mkdir(parents=True)
        self.weights.write_bytes(b"stand-in weights")
        self.reference = self.root / "meetings/reference"
        self.target = self.root / "meetings/current"
        self.reference.mkdir(parents=True)
        self.target.mkdir()
        tone(self.reference / "audio.wav", [4000, 4000])
        tone(self.target / "audio.wav", [8000, 8000, 12000, 12000])
        self.anchor = [turn("speaker_0", 0, 4), turn("speaker_0", 4, 8)]
        self.rows = [turn("speaker_2", 0, 4), turn("speaker_2", 4, 8),
                     turn("speaker_1", 8, 12), turn("speaker_1", 12, 16)]
        self.request = {"referenceID": self.reference.name, "referenceSpeaker": "speaker_0",
                        "referenceSHA256": transcript(self.reference, self.anchor),
                        "targetSHA256": transcript(self.target, self.rows)}
        self.model = Embeddings()

        def config(model, num_threads, provider):
            self.assertEqual((num_threads, provider), (2, "cpu"))
            self.assertEqual(Path(model).read_bytes(), b"stand-in weights")
            return types.SimpleNamespace(validate=lambda: True)

        module = types.SimpleNamespace(SpeakerEmbeddingExtractorConfig=config, SpeakerEmbeddingExtractor=lambda _: self.model)
        self.enterContext(patch.dict(sys.modules, {"sherpa_onnx": module}))

    def run_command(self):
        output = io.StringIO()
        mask = os.umask(0o077)
        try:
            with patch.dict(os.environ, POSLE_JOB_SETTINGS=json.dumps({"voiceComparison": self.request})), \
                 patch.object(engine, "PROTOCOL", output), patch.object(sys, "argv", self.arguments):
                engine.main()
        finally:
            os.umask(mask)
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        result = json.loads(lines[0])
        self.assertEqual(set(result), {"event", "voiceMatch"})
        self.assertEqual(result["event"], "done")
        return result["voiceMatch"]

    @property
    def arguments(self):
        return [str(Path(engine.__file__)), "voice-compare", "--root", str(self.root), "--meeting", str(self.target)]

    def test_cli_only_reports_key_without_touching_files_or_loading_settings(self):
        (self.root / "settings.json").write_text("intentionally invalid")
        (self.target / "meta.json").write_text('{"speakerNames":{"speaker_1":"Already named"}}')
        before = {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()}
        self.assertEqual(self.run_command(), "speaker_2")
        self.assertEqual(self.model.calls, [4000, 4000, 8000, 8000, 12000, 12000])
        self.assertEqual(before, {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()})
        self.model.vectors[12000] = [0.95, 0.3]
        self.assertIsNone(self.run_command(), "A named competitor must still veto a close call")

    def test_confidence_margin_and_mixed_speakers(self):
        self.model.vectors[8000] = [0.76, 0.65]
        self.assertIsNone(self.run_command())
        self.model.vectors[8000] = [1, 0]
        self.model.vectors[12000] = [0.90, 0.43]
        self.assertIsNone(self.run_command())
        self.model.vectors[12000] = [0, 1]
        tone(self.target / "audio.wav", [8000, 12000, 12000, 12000])
        self.assertIsNone(self.run_command())
        for vector in ([0, 0], [float("nan"), 1], [1, float("inf")]):
            self.model.vectors[4000] = vector
            self.assertIsNone(self.run_command())

    def test_exact_evidence_and_all_competitors_are_required(self):
        for invalid in (dict(overlap=True), dict(overlap=0), dict(timingApproximate=True),
                        dict(_approximateTiming=True), dict(text=" "), dict(speaker="unknown"), dict(speaker="self")):
            with self.subTest(fields=invalid):
                rows = self.rows[:3] + [dict(self.rows[3], **invalid)]
                self.request["targetSHA256"] = transcript(self.target, rows)
                self.assertIsNone(self.run_command())
        self.request["targetSHA256"] = transcript(self.target, self.rows + [turn("unknown", 1, 1.1)])
        self.assertIsNone(self.run_command())
        self.request["targetSHA256"] = transcript(self.target, [turn("unknown", 0, 13)] + self.rows)
        self.assertIsNone(self.run_command())
        self.request["targetSHA256"] = transcript(self.target, [turn("speaker_2", 0, 8), turn("self", 8, 12), turn("unknown", 12, 16)])
        self.assertEqual(self.run_command(), "speaker_2")
        self.request["referenceSHA256"] = transcript(self.reference, [turn("speaker_0", 0, 2)])
        self.assertIsNone(self.run_command())

    def test_no_guess_from_silence_clipping_or_too_many_voices(self):
        for level in (0, 20, 32767):
            tone(self.target / "audio.wav", [level, level, 12000, 12000])
            self.assertIsNone(self.run_command())
        tone(self.target / "audio.wav", [8000] * 20)
        rows = [turn(f"speaker_{i}", 8 * i, 8 * (i + 1)) for i in range(voice.MAX_SPEAKERS + 1)]
        self.request["targetSHA256"] = transcript(self.target, rows)
        self.model.calls.clear()
        self.assertIsNone(self.run_command())
        self.assertEqual(self.model.calls, [])

    def test_scope_hash_and_label_validation_precede_inference(self):
        for key, value in (("referenceID", "../reference"), ("referenceID", "current"), ("referenceSpeaker", "self"),
                           ("referenceSpeaker", "unknown"), ("referenceSpeaker", "speaker_1234567"),
                           ("referenceSHA256", "0" * 64), ("targetSHA256", "F" * 64), ("targetSHA256", "0" * 64)):
            with self.subTest(field=key), patch.dict(self.request, {key: value}), self.assertRaises(voice.ComparisonError):
                self.run_command()
        self.target = self.root / "meetings" / ".." / "current"
        with self.assertRaises(voice.ComparisonError):
            self.run_command()
        self.assertEqual(self.model.calls, [])

    def test_refuses_symlinks_without_reading_through_them(self):
        for entry in (self.root / "meetings", self.reference, self.target, self.reference / "transcript.json",
                      self.target / "audio.wav", self.root / "cache", self.weights):
            moved = entry.with_name(entry.name + "-fixture")
            entry.rename(moved)
            entry.symlink_to(moved)
            try:
                with self.subTest(path=entry.name), self.assertRaises(voice.ComparisonError):
                    self.run_command()
            finally:
                entry.unlink()
                moved.rename(entry)
        self.assertEqual(self.model.calls, [])

    def test_strict_wav_format_and_bounded_transcript(self):
        for channels, width, rate in ((2, 2, 16000), (1, 1, 16000), (1, 2, 8000)):
            with wave.open(str(self.target / "audio.wav"), "wb") as wav:
                wav.setparams((channels, width, rate, 0, "NONE", ""))
                wav.writeframes(bytes(channels * width * rate))
            with self.subTest(format=(channels, width, rate)), self.assertRaisesRegex(voice.ComparisonError, voice.AUDIO_ERROR):
                self.run_command()
        with (self.target / "transcript.json").open("wb") as oversized:
            oversized.truncate(voice.MAX_TRANSCRIPT + 1)
        with self.assertRaisesRegex(voice.ComparisonError, voice.DATA_ERROR):
            self.run_command()
        self.assertEqual(self.model.calls, [])

    def test_invalid_times_and_keys_are_never_reported(self):
        for invalid in (dict(start=-1), dict(start=True), dict(end=float("nan")), dict(speaker="private name")):
            self.request["targetSHA256"] = transcript(self.target, [dict(self.rows[0], **invalid)] + self.rows[1:])
            with self.subTest(field=invalid), self.assertRaisesRegex(voice.ComparisonError, voice.DATA_ERROR):
                self.run_command()
        self.assertEqual(self.model.calls, [])

    def test_replaced_transcript_or_audio_invalidates_inflight_match(self):
        for name in ("transcript.json", "audio.wav"):
            path = self.target / name
            def replace():
                self.model.on_compute = None
                replacement = self.target / "new"
                replacement.write_bytes(path.read_bytes())
                replacement.replace(path)
            self.model.on_compute = replace
            with self.subTest(name=name), self.assertRaisesRegex(voice.ComparisonError, voice.DATA_ERROR):
                self.run_command()

    def test_missing_model_and_broken_audio_are_explicit_read_only_errors(self):
        self.weights.unlink()
        with self.assertRaisesRegex(voice.ComparisonError, voice.MODEL_ERROR):
            self.run_command()
        audio = self.reference / "audio.wav"
        audio.write_bytes(audio.read_bytes()[:-1])
        with self.assertRaisesRegex(voice.ComparisonError, voice.AUDIO_ERROR):
            self.run_command()
        audio.unlink()
        process = subprocess.run([sys.executable, "-B", *self.arguments], capture_output=True, text=True, timeout=10,
                                 env={"POSLE_JOB_SETTINGS": json.dumps({"voiceComparison": self.request})})
        self.assertEqual(process.returncode, 1)
        self.assertEqual(json.loads(process.stdout), {"event": "error", "message": voice.AUDIO_ERROR})
        self.assertFalse(audio.exists() or self.weights.exists())

    def test_parser_and_extractor_errors_do_not_disclose_input(self):
        def fail():
            raise RuntimeError("private invented utterance")
        self.model.on_compute = fail
        with self.assertRaises(voice.ComparisonError) as error:
            self.run_command()
        self.assertEqual(str(error.exception), voice.MODEL_ERROR)
        path = self.target / "transcript.json"
        path.write_bytes(b"private invented utterance")
        self.request["targetSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        with self.assertRaises(voice.ComparisonError) as error:
            self.run_command()
        self.assertEqual(str(error.exception), voice.DATA_ERROR)


if __name__ == "__main__":
    unittest.main()
