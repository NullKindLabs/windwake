"""Portable data types shared by the engine, adapters and UI.

This module deliberately has no UI and no OS imports. It mirrors the macOS
`OpenfallCore.AgentTypes` behaviour closely enough that policy decisions and
prompt text stay familiar across platforms.
"""

from __future__ import annotations

import re
import threading
from contextlib import contextmanager
from dataclasses import dataclass, field
from enum import Enum
from functools import cached_property
from typing import Callable, Iterator, Optional, Sequence, Union
from urllib.parse import urlsplit

_UNCLEAN = re.compile(r'[\x00-\x1f\x7f-\x9f"]')
# Marks that change the direction of text and can make it read as something else.
BIDI_CODES = frozenset({0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A)})


class Problem(Exception):
    """A user-facing problem with a task step, observation or provider call."""


class Uncertain(Problem):
    """A step was sent and nobody knows whether it worked. It must not simply be done again."""


class InputBlocked(Problem):
    """A request/transcript that cannot be accepted."""


class Cancel(threading.Event):
    """Calls off what is under way. Whoever waits inside the system names a way to be woken, so nobody has to
    look again and again whether it was set."""

    def __init__(self) -> None:
        super().__init__()
        self._stops: list[Callable[[], None]] = []

    def set(self) -> None:
        super().set()
        for stop in list(self._stops):
            stop()

    @contextmanager
    def stopping(self, stop: Callable[[], None]) -> Iterator[None]:
        """`stop` runs the moment this is set, from the thread that sets it."""
        self._stops.append(stop)
        try:
            if self.is_set():
                stop()
            yield
        finally:
            self._stops.remove(stop)


class ControlKind(str, Enum):
    BUTTON = "button"
    LINK = "link"
    FIELD = "field"
    AREA = "area"
    CHECKBOX = "checkbox"
    RADIO = "radio"
    MENU = "menu"
    TAB = "tab"
    ITEM = "item"


@dataclass(frozen=True)
class ScreenControl:
    id: int
    kind: ControlKind
    label: str
    value: str = ""
    is_secure: bool = False
    is_address_bar: bool = False
    is_browser_ui: bool = False
    is_search: bool = False
    is_focused: bool = False

    @property
    def accepts_text(self) -> bool:
        return self.kind in (ControlKind.FIELD, ControlKind.AREA)


ScreenLine = Union[ScreenControl, str]


@dataclass(frozen=True)
class ScreenState:
    app: str
    window: str
    lines: tuple[ScreenLine, ...] = field(default_factory=tuple)
    is_browser: bool = False
    in_view: Optional[tuple[int, int]] = None

    MAX_CHARACTERS = 18_000

    @cached_property
    def controls(self) -> tuple[ScreenControl, ...]:
        return tuple(line for line in self.lines if isinstance(line, ScreenControl))

    def control(self, control_id: Optional[int]) -> Optional[ScreenControl]:
        return next((c for c in self.controls if c.id == control_id), None)

    @cached_property
    def texts(self) -> tuple[str, ...]:
        """Every line as plain text, controls with what stands in them."""
        return tuple(
            f"{line.label} {line.value}" if isinstance(line, ScreenControl) else line for line in self.lines
        )

    @property
    def page_text(self) -> str:
        return " ".join(self.texts)

    def has_same_controls(self, other: "ScreenState") -> bool:
        if self.app != other.app or self.window != other.window:
            return False
        mine, theirs = self.controls, other.controls
        if len(mine) != len(theirs):
            return False
        return all(
            a.id == b.id
            and a.kind == b.kind
            and a.label == b.label
            and a.is_secure == b.is_secure
            for a, b in zip(mine, theirs)
        )

    @cached_property
    def rendered(self) -> str:
        """The screen as the model reads it. Values of password fields never appear."""
        text, is_cut = self._page(self.lines)
        if is_cut and self.in_view is not None and self.in_view[0] > 0:
            text = "(more above, scroll up to see it)\n" + self._page(self.lines[self.in_view[0] :])[0]
        return text or "(nothing readable)"

    @classmethod
    def _page(cls, lines: Sequence[ScreenLine]) -> tuple[str, bool]:
        rows: list[str] = []
        size = 0
        for row in cls._rows(lines):
            if size + len(row) > cls.MAX_CHARACTERS:
                rows.append("(more below, scroll to see it)\n")
                return "".join(rows), True
            rows.append(row + "\n")
            size += len(row) + 1
        return "".join(rows), False

    @classmethod
    def _rows(cls, lines: Sequence[ScreenLine]) -> Iterator[str]:
        """Short texts that follow each other share a row."""
        text = ""
        for line in lines:
            if isinstance(line, str) and text and len(text) + len(line) < 280:
                text += " " + line
                continue
            if text:
                yield "- " + cls.clean(text, 300)
            text = line if isinstance(line, str) else ""
            if isinstance(line, ScreenControl):
                yield cls._control_row(line)
        if text:
            yield "- " + cls.clean(text, 300)

    @staticmethod
    def _control_row(control: ScreenControl) -> str:
        row = f'[{control.id}] {control.kind.value} "{ScreenState.clean(control.label, 100)}"'
        if control.is_address_bar:
            row += " (address bar)"
        if control.is_search:
            row += " (search field)"
        if control.is_secure:
            row += " (password, off limits)"
        elif control.value:
            row += f' = "{ScreenState.clean(control.value, 120)}"'
        return row

    @staticmethod
    def clean(text: str, limit: int) -> str:
        """One line without control characters, double quotes or runs of spaces."""
        flat = " ".join(_UNCLEAN.sub(" ", text).split())
        return flat if len(flat) <= limit else flat[: max(0, limit - 1)] + "…"


class AgentKey(str, Enum):
    ENTER = "enter"
    ESCAPE = "escape"
    TAB = "tab"
    UP = "up"
    DOWN = "down"
    LEFT = "left"
    RIGHT = "right"
    NEW_TAB = "newTab"
    CLOSE_TAB = "closeTab"
    FIND = "find"
    RELOAD = "reload"
    BACK = "back"
    ADDRESS = "address"
    NEW = "new"
    PAGE_UP = "pageUp"
    PAGE_DOWN = "pageDown"
    HOME = "home"
    END = "end"
    # Only for what the user says themselves ("undo"), never offered to a model.
    COPY = "copy"
    PASTE = "paste"
    CUT = "cut"
    UNDO = "undo"
    REDO = "redo"
    SELECT_ALL = "selectAll"
    SAVE = "save"
    REOPEN_TAB = "reopenTab"
    NEXT_TAB = "nextTab"
    PREVIOUS_TAB = "previousTab"
    FORWARD = "forward"
    TOP = "top"
    BOTTOM = "bottom"
    ZOOM_IN = "zoomIn"
    ZOOM_OUT = "zoomOut"
    ACTUAL_SIZE = "actualSize"
    VOLUME_UP = "volumeUp"
    VOLUME_DOWN = "volumeDown"
    NEXT_TRACK = "nextTrack"
    PREVIOUS_TRACK = "previousTrack"

    @classmethod
    def from_value(cls, value: str) -> Optional["AgentKey"]:
        """The key a model may press."""
        return next((key for key in cls if key.value == value and key in MODEL_KEYS), None)

    @property
    def is_media(self) -> bool:
        """Belongs to the computer and not to the app in front."""
        return self in MEDIA_KEYS


MEDIA_KEYS = frozenset(
    {AgentKey.VOLUME_UP, AgentKey.VOLUME_DOWN, AgentKey.NEXT_TRACK, AgentKey.PREVIOUS_TRACK}
)
MODEL_KEYS = frozenset(list(AgentKey)[: list(AgentKey).index(AgentKey.COPY)])


@dataclass(frozen=True)
class AgentStep:
    kind: str
    app: Optional[str] = None
    text: Optional[str] = None
    url: Optional[str] = None
    control_id: Optional[int] = None
    submit: bool = False
    key: Optional[AgentKey] = None
    direction: Optional[str] = None
    # Instead of an id: what a control will be called that is not on screen yet, and what kind it is.
    name: Optional[str] = None
    role: Optional[str] = None

    # Constructors -----------------------------------------------------------
    @classmethod
    def open(cls, app: str) -> "AgentStep":
        return cls(kind="open", app=app)

    @classmethod
    def search(cls, query: str) -> "AgentStep":
        return cls(kind="search", text=query)

    @classmethod
    def go_to(cls, url: str) -> "AgentStep":
        return cls(kind="url", url=url)

    @classmethod
    def click(cls, control_id: int) -> "AgentStep":
        return cls(kind="click", control_id=control_id)

    @classmethod
    def type_into(cls, control_id: int, text: str, submit: bool = False) -> "AgentStep":
        return cls(kind="type", control_id=control_id, text=text, submit=submit)

    @classmethod
    def press(cls, key: AgentKey) -> "AgentStep":
        return cls(kind="press", key=key)

    @classmethod
    def scroll(cls, direction: str) -> "AgentStep":
        return cls(kind="scroll", direction=direction)

    @classmethod
    def wait(cls) -> "AgentStep":
        return cls(kind="wait")

    @classmethod
    def answer(cls, text: str) -> "AgentStep":
        return cls(kind="answer", text=text)

    @classmethod
    def ask(cls, text: str) -> "AgentStep":
        return cls(kind="ask", text=text)

    @property
    def goes_away(self) -> bool:
        """Leads to another app or page, so numbers of the present screen mean nothing after it."""
        return self.kind in ("open", "search", "url")

    @property
    def can_follow(self) -> bool:
        """May come after another step in the same reply."""
        return self.kind in ("click", "type", "press", "scroll")

    def summary(self, screen: ScreenState) -> str:
        def name(control_id: Optional[int]) -> str:
            if control_id is None:
                return f"“{ScreenState.clean(self.name or '', 60)}”"
            control = screen.control(control_id)
            if control is None:
                return f"control {control_id}"
            label = ScreenState.clean(control.label, 60)
            return f"“{label}”" if label else f"unlabeled {control.kind.value}"

        if self.kind == "open":
            return f"Open {self.app}"
        if self.kind == "search":
            return f"Search the web for “{self.text}”"
        if self.kind == "url":
            return f"Go to {self.url}"
        if self.kind == "click":
            return f"Click {name(self.control_id)}"
        if self.kind == "type":
            label = ScreenState.clean(self.text or "", 80)
            suffix = " and press Return" if self.submit else ""
            return f"Type “{label}” in {name(self.control_id)}{suffix}"
        if self.kind == "press":
            return f"Press {self.key.value if self.key else '?'}"
        if self.kind == "scroll":
            return f"Scroll {self.direction}"
        if self.kind == "wait":
            return "Wait for the screen"
        if self.kind in ("answer", "ask"):
            return self.text or ""
        return self.kind


def validate_url_text(text: str) -> str:
    """Validate an absolute http(s) URL and return it unchanged.

    Raises Problem for non-http(s), credential-bearing, whitespace/control or
    hostless addresses. Used before any URL reaches an OS opener.
    """
    if not isinstance(text, str):
        raise Problem("The address is not text.")
    if len(text) > 2048:
        raise Problem("The address is too long.")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in text):
        raise Problem("The address contains control characters.")
    if any(ch.isspace() for ch in text):
        raise Problem("The address contains spaces.")
    try:
        parts = urlsplit(text)
    except ValueError as exc:
        raise Problem("That web address is not valid.") from exc
    if parts.scheme.lower() not in ("http", "https"):
        raise Problem("\"url\" needs a full https address.")
    if not parts.hostname:
        raise Problem("\"url\" needs a full https address.")
    try:
        _ = parts.port
    except ValueError as exc:
        raise Problem("That web address has an invalid port.") from exc
    if parts.username is not None or parts.password is not None:
        raise Problem("Web addresses cannot contain a user name or password.")
    # Reject non-ASCII hostnames (IDNA is left to the browser's own address bar).
    try:
        parts.hostname.encode("ascii")
    except UnicodeEncodeError as exc:
        raise Problem("Use a plain ASCII host name in web addresses.") from exc
    return text


def has_bidi_or_control(text: str, allow_newline: bool = False) -> bool:
    for ch in text:
        code = ord(ch)
        if ch in "\n\r":
            if not allow_newline:
                return True
        elif code < 0x20 or 0x7F <= code <= 0x9F or code in BIDI_CODES:
            return True
    return False
