"""What both adapters decide before they touch the system. Runs everywhere, with stand-ins for the system."""

import ast
import re
import types
from pathlib import Path

import pytest

from windwake_desktop.core.types import AgentKey, AgentStep, Problem, ScreenState, Uncertain
from windwake_desktop.platform import linux, windows
from windwake_desktop.platform.base import check_quick_key
from windwake_desktop.platform.keys import EVDEV_CHORDS, X11_CHORDS

NOWHERE = ScreenState(app="Desktop", window="", lines=())


def test_every_key_has_its_chord_on_every_system():
    for table in (X11_CHORDS, EVDEV_CHORDS, windows.WindowsDesktopAdapter._CHORDS):
        assert set(table) == set(AgentKey)
    # The uiautomation package types "^t" as two characters. Only braces hold a key.
    for chord in windows.WindowsDesktopAdapter._CHORDS.values():
        assert re.fullmatch(r"(\{[A-Za-z_]+\})*[a-z0-9=-]?", chord), chord


@pytest.mark.parametrize("module", [linux, windows], ids=["linux", "windows"])
def test_an_adapter_calls_only_methods_it_has(module):
    """Most of an adapter runs only on its own system. A method that is missing should show everywhere."""
    adapter = module.LinuxDesktopAdapter if module is linux else module.WindowsDesktopAdapter
    tree = ast.parse(Path(module.__file__).read_text(encoding="utf-8"))
    body = next(node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == adapter.__name__)
    called = {
        node.func.attr
        for node in ast.walk(body)
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
        and isinstance(node.func.value, ast.Name) and node.func.value.id == "self"
    }
    set_later = {"_portal_factory"}
    assert {name for name in called - set_later if not hasattr(adapter, name)} == set()


def test_waiting_for_the_shortcut_never_wakes_the_computer():
    source = (Path(linux.__file__).parents[1] / "ui" / "hotkeys.py").read_text(encoding="utf-8")
    assert "0 if x11.XPending(display) else None)" in source and "0.25)" not in source


def test_a_key_the_user_named_goes_only_where_it_means_that():
    check_quick_key(AgentKey.UNDO, "Notes", False)
    check_quick_key(AgentKey.BACK, "Firefox", True)
    with pytest.raises(Problem, match="in a browser"):
        check_quick_key(AgentKey.CLOSE_TAB, "Notes", False)
    with pytest.raises(Problem, match="off limits"):
        check_quick_key(AgentKey.PASTE, "Terminal", False)


class Catalog:
    entry = types.SimpleNamespace(desktop_id="org.gnome.TextEditor", startup_wm_class="", argv=("/usr/bin/gnome-text-editor",))

    def resolve(self, name):
        return "Text Editor" if name.lower() == "text editor" else None

    def get(self, name):
        return self.entry if name == "Text Editor" else None


def linux_adapter(monkeypatch, windows_there):
    adapter = linux.LinuxDesktopAdapter(catalog=Catalog(), x11=types.SimpleNamespace(available=False), portals=None)
    started = []
    monkeypatch.setattr(adapter, "_candidates", lambda: list(windows_there))
    monkeypatch.setattr(adapter, "_ensure_active", lambda pid, frame: True)
    process = types.SimpleNamespace(pid=77, code=None, poll=lambda: process.code)
    monkeypatch.setattr(adapter, "_spawn", lambda argv, problem: started.append(argv) or process)
    return adapter, started, process


def window(pid, name, active=False, blocked=False):
    return {"pid": pid, "name": name, "frames": [object()], "active": active, "blocked": blocked, "title": "", "app": None}


def test_linux_switches_to_an_app_that_is_open_and_never_claims_one_that_is_not(monkeypatch):
    there = []
    adapter, started, process = linux_adapter(monkeypatch, there)
    adapter.perform(AgentStep.open("Text Editor"), NOWHERE)
    assert started == [["/usr/bin/gnome-text-editor"]]
    assert adapter.bring_to_front("Text Editor") is False
    there.append(window(5, "Text Editor"))
    assert adapter.bring_to_front("Text Editor") is True and adapter._preferred_pid == 5
    adapter.perform(AgentStep.open("Text Editor"), NOWHERE)
    assert len(started) == 1
    # A program that ends with an error did not open.
    there.clear()
    adapter.perform(AgentStep.open("Text Editor"), NOWHERE)
    process.code = 1
    with pytest.raises(Problem, match="did not open"):
        adapter.bring_to_front("Text Editor")


def test_linux_never_presses_a_control_a_second_time(monkeypatch):
    adapter, _, _ = linux_adapter(monkeypatch, [])

    class Button:
        def get_n_actions(self):
            return 1

        def get_action_name(self, _index):
            return "click"

        def do_action(self, _index):
            raise TimeoutError("no reply from the app")

    adapter._x11 = types.SimpleNamespace(available=True, click_abs=lambda *_: pytest.fail("clicked once more"))
    ref = types.SimpleNamespace(accessible=Button())
    with pytest.raises(Uncertain):
        adapter._press_control(window(5, "Text Editor"), ref)


def test_linux_quick_key_needs_to_know_the_app(monkeypatch):
    there = [window(5, "Notes"), window(6, "Firefox")]
    adapter, _, _ = linux_adapter(monkeypatch, there)
    pressed = []
    monkeypatch.setattr(adapter, "_press_key_on_target", lambda pid, frame, key: pressed.append((pid, key)))
    with pytest.raises(Problem, match="cannot tell"):
        adapter.quick(AgentStep.press(AgentKey.UNDO))
    adapter._preferred_pid = 6
    adapter.quick(AgentStep.press(AgentKey.RELOAD))
    there.append(window(7, "Terminal", active=True, blocked=True))
    with pytest.raises(Problem, match="off limits"):
        adapter.quick(AgentStep.press(AgentKey.PASTE))
    assert pressed == [(6, AgentKey.RELOAD)]


def test_windows_never_presses_a_control_in_a_second_way():
    adapter = windows.WindowsDesktopAdapter()
    tried = []

    class Pattern:
        def Invoke(self, waitTime):  # noqa: N802
            tried.append("invoke")
            raise OSError("the call was cancelled")

        def __getattr__(self, name):
            return lambda waitTime: tried.append(name)

    names = ("InvokePattern", "SelectionItemPattern", "TogglePattern", "ExpandCollapsePattern", "LegacyIAccessiblePattern")
    auto = types.SimpleNamespace(PatternId=types.SimpleNamespace(**{name: name for name in names}))
    with pytest.raises(Uncertain):
        adapter._click_control(auto, types.SimpleNamespace(GetPattern=lambda _id: Pattern()))
    assert tried == ["invoke"]


def test_windows_says_when_a_step_may_have_happened():
    executor = windows._UiaExecutor()
    executor._thread, executor._auto = types.SimpleNamespace(is_alive=lambda: True), object()
    with pytest.raises(Uncertain):
        executor.submit(lambda auto: None, timeout=0.01, acts=True)
    with pytest.raises(Problem) as looked:
        executor.submit(lambda auto: None, timeout=0.01)
    assert not isinstance(looked.value, Uncertain)


def test_windows_typing_stops_and_a_new_line_does_not_send():
    adapter = windows.WindowsDesktopAdapter()
    typed = []

    def type_char(char, _mode):
        typed.append(char)
        if char == "b":
            adapter._cancel.set()

    auto = types.SimpleNamespace(SendUnicodeChar=type_char, SendKeys=lambda keys, waitTime: typed.append(keys))
    with pytest.raises(Problem, match="Stopped"):
        adapter._type_text_via_keys(auto, "a\nbc")
    assert typed == ["a", "{Shift}{Enter}", "b"]
