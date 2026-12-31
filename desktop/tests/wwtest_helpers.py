import threading
import time
from typing import Callable, Optional

from windwake_desktop.core.engine import AgentLoop, TaskSnapshot
from windwake_desktop.core.intake import WebSearch
from windwake_desktop.core.types import AgentStep, ScreenControl, ScreenState


def wait_until(predicate: Callable[[], bool], timeout: float = 4.0, interval: float = 0.01) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(interval)
    return predicate()


class ScriptedWorld:
    """Shows one screen after another: the next one after each step. A list stands for a screen that is still
    loading: every look sees the next of its pictures."""

    def __init__(self, screens=None, apps=None):
        self.screens = list(screens or [ScreenState(app="Calculator", window="Calculator", lines=(ScreenControl(1, "button", "1"),))])
        self.apps = list(apps or ["Calculator", "Notes", "TextEdit", "Firefox", "Files"])
        self.performed: list[tuple[AgentStep, ScreenState]] = []
        self.quick_steps: list[AgentStep] = []
        self.perform_error: Optional[Exception] = None
        self.on_perform = None
        self.observe_count = 0
        self.opens_after = 0  # how often an app is asked for before its window is there
        self._frame = (0, 0)

    @property
    def steps(self):
        return [step for step, _ in self.performed]

    def begin(self, cancel):
        self.cancel = cancel

    def resolve_app(self, name):
        return next((app for app in self.apps if app.lower() == name.lower()), None)

    def bring_to_front(self, name):
        self.opens_after -= 1
        return self.opens_after < 0

    def observe(self):
        self.observe_count += 1
        index = min(len(self.performed), len(self.screens) - 1)
        screen = self.screens[index]
        if isinstance(screen, list):
            at = self._frame[1] if self._frame[0] == index else 0
            self._frame = (index, at + 1)
            return screen[min(at, len(screen) - 1)]
        return screen

    def quick(self, step):
        self.quick_steps.append(step)
        if self.perform_error:
            raise self.perform_error

    def perform(self, step, screen):
        self.performed.append((step, screen))
        if self.on_perform:
            self.on_perform(step, screen, self)
        if self.perform_error:
            error, self.perform_error = self.perform_error, None
            raise error


class ScriptedBrain:
    """Plays its replies in order. A list is a reply that comes in pieces."""

    def __init__(self, replies):
        self.replies = list(replies)
        self.prompts: list[tuple[str, str]] = []

    @property
    def calls(self):
        return len(self.prompts)

    def stream(self, system, user, cancel_event=None):
        self.prompts.append((system, user))
        item = self.replies.pop(0) if self.replies else '{"do":"answer","text":"done"}'
        if callable(item):
            item = item(cancel_event)
        if isinstance(item, Exception):
            raise item
        for piece in item if isinstance(item, list) else [item]:
            yield piece() if callable(piece) else piece
        yield 3


def wait_state(loop: AgentLoop, states, timeout: float = 4.0) -> TaskSnapshot:
    if isinstance(states, str):
        states = (states,)
    ok = wait_until(lambda: loop.snapshot().state in states, timeout=timeout)
    assert ok, f"timed out waiting for {states}; latest={loop.snapshot()}"
    return loop.snapshot()


class StubAdapter:
    """In-memory DESKTOP adapter used by controller/UI tests (never OS calls)."""

    def __init__(self, apps=None, screens=None):
        self.apps = list(apps if apps is not None else ["Calculator", "Files", "Firefox"])
        self.screens = list(screens or [])
        self.launched: list[str] = []
        self.opened_urls: list[str] = []
        self.performed: list[AgentStep] = []
        self.quick_steps: list[AgentStep] = []
        self.launch_error = None
        self.open_error = None
        self.caps = None
        self.platform_key = "stub"
        self.display_name = "Stub"
        self.observe_calls = 0
        self.success_after_perform = True

    def installed_apps(self):
        return list(self.apps)

    def refresh_installed_apps(self):
        pass

    def resolve_app(self, name):
        from windwake_desktop.core.policy import resolve_app

        return resolve_app(name, self.apps)

    def history_candidates(self):
        return []

    def observe(self):
        self.observe_calls += 1
        if self.screens:
            return self.screens[min(self.observe_calls - 1, len(self.screens) - 1)]
        return ScreenState(app="Desktop", window="", lines=("(no app window is open for this task yet; open the app you need)",))

    def perform(self, step, screen):
        if step.kind == "open":
            if self.launch_error:
                raise self.launch_error
            self.launched.append(step.app)
            return
        if step.kind in ("url", "search"):
            if self.open_error:
                raise self.open_error
            self.opened_urls.append(step.url or WebSearch.url_for(step.text))
        self.performed.append(step)
        if self.screens:
            # Advance to the next scripted screen after each action.
            self._screen_index = getattr(self, "_screen_index", 0) + 1
            self.observe_calls = min(self._screen_index, len(self.screens) - 1)

    def begin(self, cancel):
        pass

    def note_front(self):
        pass

    def bring_to_front(self, name):
        return True

    def quick(self, step):
        self.quick_steps.append(step)

    def capabilities(self):
        from windwake_desktop.platform.base import Capability

        if self.caps is not None:
            return list(self.caps)
        return [
            Capability("control", "Desktop observation & control", "ready", "Stub adapter ready.", backend="Stub"),
            Capability("input", "Keyboard & pointer input", "ready", "Stub input ready.", backend="Stub"),
            Capability("observation", "Screen observation scope", "ready", "Accessibility only; no screenshots or background collection.", backend="Accessibility tree only"),
            Capability("hotkey", "Global hotkey", "ready", "Stub hotkey.", backend="Stub"),
        ]

    def shutdown(self):
        pass


class StubRecorder:
    available = True
    description = "Stub microphone"

    def start(self, path):
        self.path = path
        path.write_bytes(b"RIFF" + b"\x00" * 40 + b"\x00" * 160)

    def stop(self):
        return self.path

    def abort(self):
        try:
            self.path.unlink()
        except Exception:
            pass


class FakeSpeech:
    """SpeechService without sound: `heard` is what `listen_on` says next, `next_transcript` what was spoken."""

    MAX_RECORDING_SECONDS = 30.0

    def __init__(self, ready=True, next_transcript="open calculator"):
        self.ready = ready
        self.next_transcript = next_transcript
        self.next_error = None
        self.heard = ""
        self.problem = ""
        self.configured = ("/fake/whisper-cli", "/fake/ggml.bin", "en") if ready else ("", "", "en")
        self.recording = False
        self.cancelled_count = 0

    def configure(self, engine_path="", model_path="", language="auto"):
        self.configured = (engine_path, model_path, language)
        self.ready = bool(engine_path.strip() and model_path.strip())

    def forget_status(self):
        pass

    def status(self):
        engine, model, language = self.configured
        return {
            "state": "ready" if self.ready else "needs_setup",
            "detail": "Local transcription is ready." if self.ready else "Local speech is not set up; typing works without it.",
            "engine_path": engine,
            "engine_found": self.ready,
            "model_path": model,
            "model_found": self.ready,
            "ready": self.ready,
            "microphone_available": True,
            "microphone": "Stub microphone",
            "language": language,
            "model_name": "ggml-fake.bin" if self.ready else "",
        }

    @property
    def is_recording(self):
        return self.recording

    def start_recording(self):
        from windwake_desktop.core.speech import SpeechError

        if not self.ready:
            raise SpeechError(self.status()["detail"])
        self.recording = True
        self.heard = ""

    def listen_on(self):
        return self.heard

    def elapsed_seconds(self):
        return 0.4 if self.recording else 0.0

    def stop_recording_and_transcribe(self, cancel=None):
        from windwake_desktop.core.speech import SpeechError

        self.recording = False
        if self.next_error:
            raise SpeechError(self.next_error)
        return self.next_transcript

    def cancel_recording(self):
        self.recording = False
        self.cancelled_count += 1


def pump_until(app, predicate, timeout=4.0, interval=0.01):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        app.processEvents()
        if predicate():
            return True
        time.sleep(interval)
    app.processEvents()
    return predicate()
