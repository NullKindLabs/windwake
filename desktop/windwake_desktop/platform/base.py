"""Platform adapter interfaces and capability reporting."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Optional, Protocol

from ..core.policy import is_blocked
from ..core.types import AgentKey, AgentStep, Cancel, Problem, ScreenState


@dataclass(frozen=True)
class Capability:
    id: str
    title: str
    status: str  # ready | limited | needs_permission | unavailable
    detail: str
    backend: str = ""
    remediation: str = ""

    @property
    def is_ready(self) -> bool:
        return self.status == "ready"

    @property
    def is_available(self) -> bool:
        return self.status in ("ready", "limited")


# Outside a browser these keys do something else, or close the wrong thing.
_BROWSER_KEYS = frozenset({AgentKey.CLOSE_TAB, AgentKey.REOPEN_TAB, AgentKey.BACK, AgentKey.FORWARD, AgentKey.RELOAD})


def check_quick_key(key: Optional[AgentKey], app: str, is_browser: bool) -> None:
    """Whether a key the user named may be pressed in the app in front."""
    if key is None:
        raise Problem("That key is not available.")
    if is_blocked(app):
        raise Problem(f"{app} is off limits to the agent.")
    if key in _BROWSER_KEYS and not is_browser:
        raise Problem(f"That works in a browser, and {app} is in front.")


class DesktopAdapter(Protocol):
    @property
    def platform_key(self) -> str: ...

    @property
    def display_name(self) -> str: ...

    def installed_apps(self) -> list[str]: ...

    def refresh_installed_apps(self) -> None: ...

    def resolve_app(self, name: str) -> Optional[str]: ...

    def history_candidates(self) -> list[tuple[Path, str]]: ...

    def observe(self) -> ScreenState: ...

    def perform(self, step: AgentStep, screen: ScreenState) -> None:
        """One step. Raises Uncertain when it may have happened without anyone being able to tell."""

    def begin(self, cancel: Cancel) -> None:
        """A new task starts: forget what the last one was about."""

    def note_front(self) -> None:
        """Remembers the app in front, just before a window of Windwake covers it. Must not take long."""

    def bring_to_front(self, app: str) -> bool:
        """Whether a window of the app is there; if so, it is now in front. Never waits for one."""

    def quick(self, step: AgentStep) -> None:
        """Presses a key the user named, in the app they are in."""

    def capabilities(self) -> list[Capability]: ...

    def shutdown(self) -> None: ...
