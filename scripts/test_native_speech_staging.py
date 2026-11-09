"""Exercise the backend copied into the native bundle without models or a network."""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import textwrap
import unittest

PROJECT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(os.name == "posix", "The native speech backend requires Unix")
class NativeSpeechStagingTests(unittest.TestCase):
    def test_packaged_backend_can_complete_the_offline_speech_check(self):
        # Use the native build's actual resource copy, rather than a second file
        # catalogue which could pass while the installed application is broken.
        command = next(
            line for line in (PROJECT / "scripts/build.sh").read_text().splitlines()
            if line.startswith('cp "$PROJECT/backend/engine.py"')
        )
        with tempfile.TemporaryDirectory(prefix="after-native-speech-package-") as temporary:
            app = Path(temporary) / "After.app"
            backend = app / "Contents/Resources/backend"
            backend.mkdir(parents=True)
            arguments = [
                token.replace("$PROJECT", str(PROJECT)).replace("$APP", str(app))
                for token in shlex.split(command)
            ]
            subprocess.run(arguments, check=True, capture_output=True, text=True)
            probe = textwrap.dedent('''\
                import io
                import json
                from pathlib import Path
                import sys
                import wave

                # -I excludes the checkout and ambient PYTHONPATH. Every local
                # import, including deferred check imports, must come from bundle.
                package = Path(sys.argv[1])
                sys.path.insert(0, str(package))
                import engine

                events = []
                selected = {"format": "onnx", "path": "/synthetic/model"}
                def select(root, *, allow_download):
                    assert allow_download is False
                    events.append("select")
                    return selected

                class Adapter:
                    def __init__(self, model, root):
                        assert model == selected
                        events.append("open")
                    def transcribe(self, audio, progress):
                        with wave.open(str(audio)) as pcm:
                            assert pcm.readframes(16000) == b"\\0\\0" * 16000
                        events.append("decode")
                        return []
                    def close(self):
                        events.append("close")

                def render(*arguments):
                    with wave.open(str(arguments[-1]), "wb") as output:
                        output.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                        output.writeframes(b"\\0\\0" * 16000)

                engine.resolve_asr = select
                engine.ASRAdapter = Adapter
                engine.ffmpeg = render
                engine.PROTOCOL = io.StringIO()
                engine.check_local(package)
                assert events == ["select", "open", "decode", "close"], events
                assert json.loads(engine.PROTOCOL.getvalue()) == {
                    "event": "done", "localInferenceVerified": True,
                    "mediaVerified": True, "diarizationVerified": False,
                }
            ''')
            result = subprocess.run(
                [sys.executable, "-B", "-I", "-c", probe, str(backend)],
                env={"POSLE_JOB_SETTINGS": '{"speechMode":"local","diarization":false,"asrModelPath":"/synthetic/model"}'},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
