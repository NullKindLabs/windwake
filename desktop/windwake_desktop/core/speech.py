"""Local speech-to-text using an external whisper.cpp CLI.

No audio leaves this computer. Microphone capture only runs while explicitly
started, ends by itself when the user stops talking, writes a private temporary
WAV, and deletes it after transcription.
No model weights are bundled or downloaded automatically.
"""

from __future__ import annotations

import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from array import array
from pathlib import Path
from typing import Any, Callable, Optional

from .privacy import sanitized_excerpt
from .storage import app_data_dir
from .types import Cancel, Problem


class SpeechError(Problem):
    pass


_SECRET_ENV_FRAGMENTS = ("API_KEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "AUTHORIZATION", "COOKIE")


def sanitized_subprocess_env(extra: Optional[dict[str, str]] = None) -> dict[str, str]:
    """Copy the environment without cloud credentials for local helper tools."""
    env: dict[str, str] = {}
    for key, value in os.environ.items():
        upper = key.upper()
        if any(fragment in upper for fragment in _SECRET_ENV_FRAGMENTS):
            continue
        env[key] = value
    if extra:
        env.update(extra)
    return env


def _is_executable_file(path: Path) -> bool:
    try:
        if not path.is_file():
            return False
        if sys.platform == "win32":
            return path.suffix.lower() in (".exe", ".com", ".bat", ".cmd")
        return os.access(path, os.X_OK)
    except OSError:
        return False


def find_engine(configured: str = "", env: Optional[dict[str, str]] = None) -> Optional[str]:
    env = env if env is not None else dict(os.environ)
    candidates: list[str] = []
    env_engine = (env.get("WINDWAKE_SPEECH_ENGINE") or "").strip()
    if env_engine:
        candidates.append(env_engine)
    if configured.strip():
        candidates.append(configured.strip())
    for name in ("whisper-cli", "whisper-cli.exe"):
        found = shutil.which(name, path=env.get("PATH"))
        if found:
            candidates.append(found)
    for raw in candidates:
        path = Path(raw).expanduser()
        if _is_executable_file(path):
            return str(path)
    return None


def find_model(configured: str = "", env: Optional[dict[str, str]] = None) -> Optional[str]:
    env = env if env is not None else dict(os.environ)
    env_model = (env.get("WINDWAKE_SPEECH_MODEL") or "").strip()
    if env_model:
        path = Path(env_model).expanduser()
        if path.is_file():
            return str(path)
    if configured.strip():
        path = Path(configured.strip()).expanduser()
        if path.is_file():
            return str(path)
    # Convenience: a single ggml/whisper .bin model kept in Windwake's data folder.
    models_dir = app_data_dir() / "models"
    try:
        bins = sorted(p for p in models_dir.glob("*.bin") if p.is_file())
        if len(bins) == 1:
            return str(bins[0])
    except OSError:
        pass
    return None


# What whisper writes for a sound that is no speech: "[BLANK_AUDIO]", "(music)", "*sighs*".
_NO_SPEECH = re.compile(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]")


class Quiet:
    """Hears in the level of the sound when somebody has finished talking."""

    PAUSE = 1.2  # seconds of silence after speech; shorter ones are for thinking
    NOTHING = 10.0  # seconds without any speech

    def __init__(self) -> None:
        self._floor = 400.0  # how loud the room is; learned from its quietest moment
        self._speech = 0.0
        self._silence = 0.0

    def hear(self, sound: bytes, rate: int = 16000) -> None:
        """`sound` is what has been recorded since the last call: 16 bit, one channel."""
        samples = array("h", sound[: len(sound) // 2 * 2])
        if not samples:
            return
        some = samples[::8]
        level = (sum(v * v for v in some) / len(some)) ** 0.5
        seconds = len(samples) / rate
        self._floor = min(self._floor, max(level, 40.0))
        if level > max(250.0, self._floor * 3):
            self._speech += seconds
            self._silence = 0.0
        else:
            self._silence += seconds

    @property
    def is_over(self) -> bool:
        return self._speech >= 0.25 and self._silence >= self.PAUSE

    @property
    def heard_nothing(self) -> bool:
        return self._speech < 0.25 and self._silence >= self.NOTHING


class SpeechService:
    """Finds local engine/model, records on demand, transcribes locally."""

    MAX_RECORDING_SECONDS = 30.0
    TRANSCRIPTION_TIME = 120.0

    def __init__(
        self,
        engine_path: str = "",
        model_path: str = "",
        language: str = "auto",
        recorder_factory: Optional[Callable[[], Any]] = None,
        env: Optional[dict[str, str]] = None,
    ) -> None:
        self._recorder_factory = recorder_factory
        self._env = env if env is not None else dict(os.environ)
        self._lock = threading.RLock()
        self._recorder: Any = None
        self._path: Optional[Path] = None
        self._started_at = 0.0
        self._quiet = Quiet()
        self.configure(engine_path, model_path, language)

    # Configuration and capabilities ----------------------------------------
    def configure(self, engine_path: str = "", model_path: str = "", language: str = "auto") -> None:
        self._configured_engine = engine_path or ""
        self._configured_model = model_path or ""
        self.language = (language or "auto").strip() or "auto"
        self.forget_status()

    def forget_status(self) -> None:
        """The next `status` looks for the engine, the model and the microphone again."""
        self._status: Optional[dict[str, Any]] = None

    def status(self) -> dict[str, Any]:
        """What is there. Looked up once: the windows ask for it all the time."""
        status = self._status
        if status is None:
            status = self._status = self._look_up()
        return dict(status)

    def _look_up(self) -> dict[str, Any]:
        engine = find_engine(self._configured_engine, self._env)
        model = find_model(self._configured_model, self._env)
        try:
            recorder = self._make_recorder()
            microphone, description = bool(recorder.available), str(recorder.description)
        except Exception:
            microphone, description = False, ""
        if engine and model:
            state, detail = "ready", "Local transcription is ready. Audio stays on this computer."
        elif engine:
            state = "needs_model"
            detail = "A whisper.cpp engine was found. Choose a ggml model file in Settings → Voice."
        elif model:
            state = "needs_engine"
            detail = "A model file was found. Install whisper.cpp or choose the whisper-cli executable."
        else:
            state = "needs_setup"
            detail = "Local speech is not set up. Install whisper.cpp and choose a model; typing works without it."
        return {
            "state": state,
            "detail": detail,
            "engine_path": engine or "",
            "engine_found": bool(engine),
            "model_path": model or "",
            "model_found": bool(model),
            "ready": bool(engine and model),
            "microphone_available": microphone,
            "microphone": description,
            "language": self.language,
            "model_name": Path(model).name if model else "",
        }

    def _make_recorder(self) -> Any:
        if self._recorder_factory is not None:
            return self._recorder_factory()
        from ..platform.audio import create_recorder

        return create_recorder()

    # Recording --------------------------------------------------------------
    @property
    def is_recording(self) -> bool:
        return self._recorder is not None

    def start_recording(self) -> None:
        """Returns at once. When the microphone turns out not to work, `problem` says so."""
        if not self.status()["ready"]:
            self.forget_status()
            if not self.status()["ready"]:
                raise SpeechError(self.status()["detail"])
        with self._lock:
            if self._recorder is not None:
                return
            recorder = self._make_recorder()
            if not recorder.available:
                raise SpeechError("No microphone capture tool is available. Install PipeWire (pw-record) or ALSA (arecord).")
            directory = Path(tempfile.mkdtemp(prefix="windwake-speech-"))  # readable by this user only
            try:
                recorder.start(directory / "speech.wav")
            except Exception as exc:
                shutil.rmtree(directory, ignore_errors=True)
                raise SpeechError(f"Could not start the microphone: {exc}") from exc
            self._recorder, self._path = recorder, directory / "speech.wav"
            self._started_at = time.monotonic()
            self._quiet = Quiet()

    def elapsed_seconds(self) -> float:
        return time.monotonic() - self._started_at if self._recorder is not None else 0.0

    @property
    def problem(self) -> str:
        return getattr(self._recorder, "problem", None) or ""

    def listen_on(self) -> str:
        """Hears what has come in since the last call: "" to go on, "over" when the user has finished, or "nothing"."""
        recorder = self._recorder
        if recorder is None:
            return ""
        self._quiet.hear(recorder.new_sound())
        if self._quiet.is_over or self.elapsed_seconds() >= self.MAX_RECORDING_SECONDS:
            return "over"
        return "nothing" if self._quiet.heard_nothing else ""

    def _take_recorder(self) -> tuple[Any, Optional[Path]]:
        with self._lock:
            recorder, path = self._recorder, self._path
            self._recorder = self._path = None
            return recorder, path

    def cancel_recording(self) -> None:
        recorder, path = self._take_recorder()
        if recorder is None or path is None:
            return
        try:
            recorder.abort()
        finally:
            shutil.rmtree(path.parent, ignore_errors=True)

    def stop_recording_and_transcribe(self, cancel: Optional[Cancel] = None) -> str:
        recorder, path = self._take_recorder()
        if recorder is None or path is None:
            raise SpeechError("The microphone is not recording.")
        try:
            try:
                recorder.stop()
            except Exception as exc:
                raise SpeechError(f"Recording failed: {exc}") from exc
            return self.transcribe_file(path, cancel)
        finally:
            shutil.rmtree(path.parent, ignore_errors=True)  # the sound never outlives this call

    # Transcription ----------------------------------------------------------
    def transcribe_file(self, wav_path: Path, cancel: Optional[Cancel] = None) -> str:
        cancel = cancel or Cancel()
        status = self.status()
        if not status["ready"]:
            raise SpeechError(status["detail"])
        if not wav_path.is_file() or wav_path.stat().st_size <= 44:
            raise SpeechError("No audio was captured. Check the microphone and try again.")
        threads = max(4, min(8, (os.cpu_count() or 4) // 2))
        argv = [status["engine_path"], "-m", status["model_path"], "-f", str(wav_path), "-l", self.language, "-nt", "-t", str(threads)]
        try:
            proc = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=sanitized_subprocess_env(),
                cwd=str(wav_path.parent),
                start_new_session=sys.platform != "win32",
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
        except OSError as exc:
            raise SpeechError(f"Could not run the local transcription engine: {exc}") from exc
        try:
            with cancel.stopping(lambda: self._end(proc)):
                said, errors = proc.communicate(timeout=self.TRANSCRIPTION_TIME)
        except subprocess.TimeoutExpired:
            raise SpeechError("Local transcription took too long and was stopped.") from None
        finally:
            if proc.poll() is None:
                self._end(proc)
                proc.communicate()
        if cancel.is_set():
            raise SpeechError("Transcription cancelled.")
        if proc.returncode != 0:
            excerpt = sanitized_excerpt(errors or said, 240)
            raise SpeechError("Local transcription failed." + (f" {excerpt}" if excerpt else ""))
        text = " ".join(_NO_SPEECH.sub(" ", said.decode("utf-8", errors="replace")).split())[:2000]
        if not any(ch.isalnum() for ch in text):
            raise SpeechError("No words were heard. Try speaking again.")
        return text

    @staticmethod
    def _end(proc: "subprocess.Popen[bytes]") -> None:
        try:
            if sys.platform != "win32":
                os.killpg(proc.pid, signal.SIGKILL)  # it only reads one file, so there is nothing to tidy up
            else:
                proc.kill()
        except OSError:
            pass
