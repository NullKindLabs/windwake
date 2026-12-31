import os
import stat
import sys
import tempfile
import threading
import time
import wave
from array import array
from pathlib import Path

import pytest

from windwake_desktop.core.speech import (
    Quiet,
    SpeechError,
    SpeechService,
    find_engine,
    find_model,
    sanitized_subprocess_env,
)
from windwake_desktop.core.types import Cancel
from windwake_desktop.platform import audio
from windwake_desktop.platform.audio import LinuxRecorder, create_recorder

posix_only = pytest.mark.skipif(sys.platform == "win32", reason="the stand-in for whisper-cli needs a POSIX shebang")


FAKE_WHISPER = r'''
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
record = os.environ.get("WINDWAKE_TEST_RECORD_FILE")
model = args[args.index("-m") + 1]
audio = args[args.index("-f") + 1]
language = args[args.index("-l") + 1]
mode = os.environ.get("WINDWAKE_FAKE_MODE", "ok")
if record:
    Path(record).write_text(json.dumps({
        "argv": args,
        "model": model,
        "audio_exists": os.path.isfile(audio),
        "language": language,
        "secret_in_env": any(k.endswith("API_KEY") for k in os.environ),
        "cwd": os.getcwd(),
    }), encoding="utf-8")
if mode == "fail":
    sys.stderr.write("boom secret sk-test-1234567890abcdef\n")
    sys.exit(3)
if mode == "sleep":
    import time
    for _ in range(100):
        time.sleep(0.05)
print({"empty": " [BLANK_AUDIO] (music)", "sound": " [door closes] Open the Calculator."}.get(mode, " open calculator"))
'''


class FakeRecorder:
    available = True
    description = "Fake test microphone"

    def __init__(self, fail=False):
        self.started = False
        self.stopped = False
        self.aborted = False
        self.fail = fail
        self.path = None

    def start(self, path: Path) -> None:
        if self.fail:
            raise SpeechError("no device")
        self.started = True
        self.path = path
        path.write_bytes(b"RIFF" + b"\x00" * 40 + b"\x00" * 320)

    def new_sound(self) -> bytes:
        return b""

    def stop(self) -> None:
        self.stopped = True

    def abort(self) -> None:
        self.aborted = True
        if self.path is not None and self.path.exists():
            self.path.unlink()


@pytest.fixture
def fixture_engine(tmp_path, monkeypatch):
    script = tmp_path / "whisper-cli"
    script.write_text("#!" + sys.executable + "\n" + FAKE_WHISPER, encoding="utf-8")
    script.chmod(script.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    model = tmp_path / "ggml-test.bin"
    model.write_bytes(b"model-bytes")
    record = tmp_path / "record.json"
    monkeypatch.setenv("WINDWAKE_TEST_RECORD_FILE", str(record))
    return script, model, record


def make_service(fixture_engine, recorder=None):
    script, model, record = fixture_engine
    rec = recorder or FakeRecorder()
    service = SpeechService(
        engine_path=str(script),
        model_path=str(model),
        language="en",
        recorder_factory=lambda: rec,
        env={"PATH": os.environ.get("PATH", "")},
    )
    return service, rec, record


@posix_only
def test_find_engine_and_model_and_status(tmp_path, monkeypatch):
    script = tmp_path / "whisper-cli"
    script.write_text("#!/bin/sh\nexit 0\n")
    script.chmod(0o755)
    assert find_engine(str(script), env={}) == str(script)
    assert find_engine("", env={"PATH": str(tmp_path)}) == str(script)
    # A directory or non-executable file is not an engine.
    assert find_engine(str(tmp_path), env={}) is None
    noexec = tmp_path / "noexec"
    noexec.write_text("x")
    noexec.chmod(0o644)
    assert find_engine(str(noexec), env={}) is None
    model = tmp_path / "ggml.bin"
    model.write_bytes(b"x")
    assert find_model(str(model), env={}) == str(model)
    # Single model under WINDWAKE_HOME/models is auto-detected.
    monkeypatch.setenv("WINDWAKE_HOME", str(tmp_path / "home"))
    models = tmp_path / "home" / "models"
    models.mkdir(parents=True)
    (models / "ggml-small.bin").write_bytes(b"m")
    assert find_model("", env={}) == str(models / "ggml-small.bin")
    (models / "ggml-large.bin").write_bytes(b"m")
    assert find_model("", env={}) is None

    service = SpeechService(engine_path="", model_path="", env={"PATH": ""})
    status = service.status()
    assert status["ready"] is False and status["state"] == "needs_setup"
    with pytest.raises(SpeechError):
        service.start_recording()


@posix_only
def test_full_recording_transcription_and_privacy(fixture_engine, monkeypatch, tmp_path):
    monkeypatch.setenv("OPENCODE_API_KEY", "sk-should-not-leak-123456")
    service, rec, record = make_service(fixture_engine)
    status = service.status()
    assert status["ready"] is True and status["state"] == "ready"
    assert status["model_name"] == "ggml-test.bin"
    service.start_recording()
    assert service.is_recording
    assert service.elapsed_seconds() >= 0
    active_wav = service._path
    assert active_wav is not None and active_wav.is_file()
    active_dir = active_wav.parent
    assert (active_dir.stat().st_mode & 0o777) == 0o700
    text = service.stop_recording_and_transcribe()
    assert text == "open calculator"
    assert rec.stopped is True
    # Temporary WAV and its private directory are gone.
    assert not active_wav.exists()
    assert not active_dir.exists()
    assert service.is_recording is False
    import json

    data = json.loads(record.read_text())
    assert data["audio_exists"] is True
    assert data["argv"][0] == "-m" and data["model"].endswith("ggml-test.bin")
    assert "-nt" in data["argv"]
    assert data["language"] == "en"
    assert data["secret_in_env"] is False
    # The helper's working directory is its own private temp directory.
    assert data["cwd"] != str(Path.cwd())


@posix_only
def test_failure_empty_output_and_secret_redaction(fixture_engine, monkeypatch, tmp_path):
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path))
    service, rec, record = make_service(fixture_engine)
    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "fail")
    service.start_recording()
    with pytest.raises(SpeechError) as info:
        service.stop_recording_and_transcribe()
    message = str(info.value)
    assert "Local transcription failed" in message
    assert "sk-test-1234567890abcdef" not in message
    assert "<redacted>" in message
    # The sound is gone even on error.
    assert not list(Path(tempfile.gettempdir()).glob("windwake-speech-*"))
    # What whisper writes for a noise is no request.
    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "empty")
    service.start_recording()
    with pytest.raises(SpeechError) as info2:
        service.stop_recording_and_transcribe()
    assert "No words" in str(info2.value)
    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "sound")
    service.start_recording()
    assert service.stop_recording_and_transcribe() == "Open the Calculator."


@posix_only
def test_cancel_and_timeout_paths(fixture_engine, monkeypatch, tmp_path):
    service, rec, record = make_service(fixture_engine)
    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "sleep")
    cancel = Cancel()
    service.start_recording()
    threading.Timer(0.25, cancel.set).start()
    began = time.monotonic()
    with pytest.raises(SpeechError, match="cancelled"):
        service.stop_recording_and_transcribe(cancel)
    assert time.monotonic() - began < 2
    monkeypatch.setattr(SpeechService, "TRANSCRIPTION_TIME", 0.2)
    service.start_recording()
    with pytest.raises(SpeechError, match="too long"):
        service.stop_recording_and_transcribe()
    # cancel while recording aborts and removes temp files.
    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "ok")
    service.start_recording()
    directory = service._path.parent
    service.cancel_recording()
    assert rec.aborted is True
    assert service.is_recording is False
    assert not directory.exists()


@posix_only
def test_recorder_start_failure_and_missing_audio(fixture_engine):
    failing = FakeRecorder(fail=True)
    service, _, _ = make_service(fixture_engine, recorder=failing)
    with pytest.raises(SpeechError) as info:
        service.start_recording()
    assert "Could not start the microphone" in str(info.value)
    assert service.is_recording is False

    class EmptyRecorder(FakeRecorder):
        def start(self, path: Path) -> None:
            self.path = path
            path.write_bytes(b"")

    service2, _, _ = make_service(fixture_engine, recorder=EmptyRecorder())
    service2.start_recording()
    with pytest.raises(SpeechError) as info2:
        service2.stop_recording_and_transcribe()
    assert "No audio was captured" in str(info2.value)


def test_sanitized_env_strips_credentials(monkeypatch):
    monkeypatch.setenv("OPENCODE_API_KEY", "secret1")
    monkeypatch.setenv("OPENAI_API_KEY", "secret2")
    monkeypatch.setenv("WINDWAKE_CLOUD_API_KEY", "secret3")
    monkeypatch.setenv("MY_TOKEN", "secret4")
    monkeypatch.setenv("SAFE_VAR", "visible")
    env = sanitized_subprocess_env()
    assert "OPENCODE_API_KEY" not in env and "OPENAI_API_KEY" not in env
    assert "WINDWAKE_CLOUD_API_KEY" not in env and "MY_TOKEN" not in env
    assert env["SAFE_VAR"] == "visible"
    env2 = sanitized_subprocess_env({"EXTRA": "1"})
    assert env2["EXTRA"] == "1"


def tone(seconds, level):
    return array("h", [level if i % 16 < 8 else -level for i in range(int(seconds * 16000))]).tobytes()


def feed(*pieces):
    """When the talking counts as finished: (seconds, level) pieces heard 0.15 s at a time."""
    quiet, at = Quiet(), 0.0
    for seconds, level in pieces:
        for _ in range(round(seconds / 0.15)):
            quiet.hear(tone(0.15, level))
            at += 0.15
            if quiet.is_over or quiet.heard_nothing:
                return ("over" if quiet.is_over else "nothing"), round(at, 1)
    return None, round(at, 1)


def test_a_pause_ends_the_recording():
    assert feed((0.6, 30), (1.5, 3000), (3, 30)) == ("over", 3.3)
    # A short pause for thinking does not, in a loud room neither, and a knock is no speech.
    assert feed((1.5, 3000), (0.9, 30), (1.5, 3000), (0.9, 30))[0] is None
    assert feed((0.9, 300), (1.5, 3000), (3, 300))[0] == "over"
    assert feed((0.15, 9000), (3, 30))[0] is None
    assert feed((12, 30))[0] == "nothing"


def test_status_is_looked_up_once(monkeypatch):
    looked = []
    service = SpeechService(env={"PATH": ""}, recorder_factory=lambda: looked.append(1) or FakeRecorder())
    for _ in range(5):
        service.status()
    assert looked == [1]
    service.configure("", "", "en")
    assert service.status()["language"] == "en" and len(looked) == 2


@posix_only
def test_linux_recorder_grows_ends_and_tells_what_went_wrong(tmp_path, monkeypatch):
    """With a stand-in for parecord: a sound file that grows until it is interrupted."""
    tool = tmp_path / "parecord"
    tool.write_text(
        f"#!{sys.executable}\n"
        "import os, sys, time\n"
        "if os.environ.get('WINDWAKE_FAKE_MODE') == 'fail': sys.exit('Connection refused')\n"
        "f = open(sys.argv[-1], 'wb', buffering=0)\n"
        "f.write(b'RIFF' + bytes(40))\n"
        "try:\n"
        "    while True: f.write(b'\\x01\\x02' * 800); time.sleep(0.02)\n"
        "except KeyboardInterrupt: f.write(b'the end')\n"
    )
    tool.chmod(0o755)
    monkeypatch.setattr(audio.shutil, "which", lambda name: str(tool) if name == "parecord" else None)
    recorder = LinuxRecorder()
    wav = tmp_path / "speech.wav"
    recorder.start(wav)
    deadline = time.monotonic() + 5
    heard = b""
    while len(heard) < 4000 and time.monotonic() < deadline:
        heard += recorder.new_sound()
        time.sleep(0.02)
    assert heard[:4] == b"\x01\x02\x01\x02" and recorder.problem is None
    recorder.stop()
    assert wav.read_bytes().endswith(b"the end")

    monkeypatch.setenv("WINDWAKE_FAKE_MODE", "fail")
    recorder = LinuxRecorder()
    recorder.start(wav)
    while recorder.problem is None and time.monotonic() < deadline:
        time.sleep(0.02)
    assert recorder.problem == "Connection refused"
    with pytest.raises(SpeechError):
        recorder.stop()


@pytest.mark.skipif(sys.platform == "win32", reason="Linux tools")
def test_real_microphone_when_wanted(tmp_path):
    recorder = create_recorder()
    if not recorder.available:
        with pytest.raises(SpeechError):
            recorder.start(tmp_path / "none.wav")
        return
    if os.environ.get("WINDWAKE_TEST_REAL_AUDIO") != "1":
        pytest.skip("set WINDWAKE_TEST_REAL_AUDIO=1 to use the real sound server")
    recorder.start(tmp_path / "sample.wav")
    time.sleep(0.5)
    recorder.stop()
    with wave.open(str(tmp_path / "sample.wav"), "rb") as file:
        assert (file.getnchannels(), file.getframerate(), file.getsampwidth()) == (1, 16000, 2)
