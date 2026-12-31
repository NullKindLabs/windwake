"""The microphone: PipeWire/PulseAudio/ALSA tools on Linux, WinMM on Windows.

A recorder writes 16 kHz mono 16 bit WAV into the private folder `SpeechService` gives it, and only while the
user has started it. `start` returns at once; `problem` says what went wrong afterwards.
"""

from __future__ import annotations

import ctypes
import os
import shutil
import signal
import subprocess
import sys
import threading
import wave
from pathlib import Path
from typing import Any, Optional

from ..core.speech import SpeechError, sanitized_subprocess_env

_TOOLS: tuple[tuple[str, str, tuple[str, ...]], ...] = (
    ("parecord", "PulseAudio/PipeWire (parecord)", ("--file-format=wav", "--rate=16000", "--channels=1", "--channel-map=mono", "--latency-msec=60")),
    ("pw-record", "PipeWire (pw-record)", ("--rate=16000", "--channels=1", "--channel-map=mono", "--format=s16")),
    ("arecord", "ALSA (arecord)", ("-q", "-f", "S16_LE", "-r", "16000", "-c", "1", "-t", "wav")),
)


class LinuxRecorder:
    """Records with the first of the usual tools that is installed; never through a shell."""

    def __init__(self) -> None:
        found = ((path, label, args) for name, label, args in _TOOLS if (path := shutil.which(name)))
        self._tool: Optional[tuple[str, str, tuple[str, ...]]] = next(found, None)
        self._process: Optional[subprocess.Popen[bytes]] = None
        self._output: Optional[Path] = None
        self._read_to = 44  # after the header of the file

    @property
    def available(self) -> bool:
        return self._tool is not None

    @property
    def description(self) -> str:
        return self._tool[1] if self._tool else "No microphone capture tool (install pipewire-bin or alsa-utils)"

    def start(self, output: Path) -> None:
        if self._tool is None:
            raise SpeechError("No microphone capture tool is available (install pipewire-bin or alsa-utils).")
        path, _, args = self._tool
        self._output = output
        with open(output.with_suffix(".log"), "wb") as log:
            self._process = subprocess.Popen(
                [path, *args, str(output)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=log,
                env=sanitized_subprocess_env(),
                start_new_session=True,
            )

    @property
    def problem(self) -> Optional[str]:
        """Without a sound server or a device the tool ends by itself."""
        if self._process is None or self._output is None or self._process.poll() is None:
            return None
        try:
            said = " ".join(self._output.with_suffix(".log").read_text(errors="replace").split())[:180]
        except OSError:
            said = ""
        return said or "The microphone could not be opened."

    def new_sound(self) -> bytes:
        try:
            with open(self._output or "", "rb") as file:
                file.seek(self._read_to)
                sound = file.read(16000 * 2 * 30)
        except OSError:
            return b""
        self._read_to += len(sound)
        return sound

    def _end(self) -> None:
        process, self._process = self._process, None
        if process is None:
            return
        for sent, patience in ((signal.SIGINT, 1.5), (signal.SIGKILL, 1.0)):  # after SIGINT it completes the file
            try:
                if process.poll() is None:
                    os.killpg(process.pid, sent)
                process.wait(timeout=patience)
                return
            except (OSError, subprocess.TimeoutExpired):
                continue

    def stop(self) -> None:
        problem = self.problem
        self._end()
        if problem and self._read_to <= 44:
            raise SpeechError(problem)

    def abort(self) -> None:
        self._end()


# --- Windows WinMM recorder --------------------------------------------------

if sys.platform == "win32":  # pragma: no cover - exercised on Windows CI
    from ctypes import wintypes

    _WAVE_MAPPER = 0xFFFFFFFF
    _WAVE_FORMAT_PCM = 1
    _CALLBACK_EVENT = 0x00050000
    _WHDR_DONE = 0x00000001

    class _WAVEFORMATEX(ctypes.Structure):
        _fields_ = [
            ("wFormatTag", wintypes.WORD),
            ("nChannels", wintypes.WORD),
            ("nSamplesPerSec", wintypes.DWORD),
            ("nAvgBytesPerSec", wintypes.DWORD),
            ("nBlockAlign", wintypes.WORD),
            ("wBitsPerSample", wintypes.WORD),
            ("cbSize", wintypes.WORD),
        ]

    class _WAVEHDR(ctypes.Structure):
        _fields_ = [
            ("lpData", ctypes.c_char_p),
            ("dwBufferLength", wintypes.DWORD),
            ("dwBytesRecorded", wintypes.DWORD),
            ("dwUser", ctypes.c_void_p),
            ("dwFlags", wintypes.DWORD),
            ("dwLoops", wintypes.DWORD),
            ("lpNext", ctypes.c_void_p),
            ("reserved", ctypes.c_void_p),
        ]


class WindowsRecorder:  # pragma: no cover - Windows only
    """Records with waveIn (WinMM). Windows sets an event whenever a piece of 0.1 s is there."""

    RATE = 16000
    PIECE = 3200  # bytes
    PIECES = 8

    def __init__(self) -> None:
        self._output: Optional[Path] = None
        self._thread: Optional[threading.Thread] = None
        self._is_ending = False
        self._sound = bytearray()
        self._read_to = 0
        self._event: Optional[int] = None
        self.problem: Optional[str] = None
        try:
            self._winmm: Any = ctypes.WinDLL("winmm") if sys.platform == "win32" else None
        except OSError:
            self._winmm = None

    @property
    def available(self) -> bool:
        return self._winmm is not None and int(self._winmm.waveInGetNumDevs()) > 0

    @property
    def description(self) -> str:
        return "Windows microphone (WinMM)" if self.available else "No recording device found"

    def start(self, output: Path) -> None:
        if not self.available:
            raise SpeechError("No microphone recording device is available.")
        self._output = output
        create = ctypes.windll.kernel32.CreateEventW
        create.restype = ctypes.c_void_p
        self._event = create(None, False, False, None)
        self._thread = threading.Thread(target=self._run, name="windwake-audio", daemon=True)
        self._thread.start()

    def _run(self) -> None:
        try:
            self._record()
        except SpeechError as problem:
            self.problem = str(problem)
        except Exception as exc:
            self.problem = f"The microphone could not be used ({type(exc).__name__})."
        finally:
            event, self._event = self._event, None
            ctypes.windll.kernel32.CloseHandle(ctypes.c_void_p(event))

    def _record(self) -> None:
        winmm, kernel32 = self._winmm, ctypes.windll.kernel32
        handle, size = ctypes.c_void_p(), ctypes.sizeof(_WAVEHDR)

        def check(code: int) -> None:
            if code != 0:
                raise SpeechError(f"The microphone could not be opened (WinMM error {code}). Check that apps may use it.")

        form = _WAVEFORMATEX(_WAVE_FORMAT_PCM, 1, self.RATE, self.RATE * 2, 2, 16, 0)
        event = ctypes.c_void_p(self._event)
        check(winmm.waveInOpen(ctypes.byref(handle), ctypes.c_uint(_WAVE_MAPPER), ctypes.byref(form), event, None, _CALLBACK_EVENT))
        buffers = [ctypes.create_string_buffer(self.PIECE) for _ in range(self.PIECES)]
        headers = [_WAVEHDR(ctypes.cast(buffer, ctypes.c_char_p), self.PIECE) for buffer in buffers]
        at = 0  # they are filled one after another

        def collect(more: bool) -> None:
            nonlocal at
            while headers[at].dwFlags & _WHDR_DONE:
                header = headers[at]
                self._sound += buffers[at].raw[: header.dwBytesRecorded]
                header.dwFlags &= ~_WHDR_DONE
                header.dwBytesRecorded = 0
                at = (at + 1) % self.PIECES
                if more:
                    check(winmm.waveInAddBuffer(handle, ctypes.byref(header), size))

        try:
            for header in headers:
                check(winmm.waveInPrepareHeader(handle, ctypes.byref(header), size))
                check(winmm.waveInAddBuffer(handle, ctypes.byref(header), size))
            check(winmm.waveInStart(handle))
            while not self._is_ending:
                kernel32.WaitForSingleObject(event, 1000)
                collect(more=True)
        finally:
            winmm.waveInReset(handle)  # hands back every buffer, the one in use with what it has
            collect(more=False)
            for header in headers:
                winmm.waveInUnprepareHeader(handle, ctypes.byref(header), size)
            winmm.waveInClose(handle)

    def new_sound(self) -> bytes:
        sound = bytes(self._sound[self._read_to :])
        self._read_to += len(sound)
        return sound

    def _end(self) -> None:
        self._is_ending = True
        if self._thread is not None:
            if self._event is not None:
                ctypes.windll.kernel32.SetEvent(ctypes.c_void_p(self._event))
            self._thread.join(timeout=3.0)
            self._thread = None

    def stop(self) -> None:
        self._end()
        if self.problem and not self._sound:
            raise SpeechError(self.problem)
        with wave.open(str(self._output), "wb") as file:
            file.setnchannels(1)
            file.setsampwidth(2)
            file.setframerate(self.RATE)
            file.writeframes(bytes(self._sound))

    def abort(self) -> None:
        self._end()


def create_recorder():
    if sys.platform == "win32":
        return WindowsRecorder()
    return LinuxRecorder()
