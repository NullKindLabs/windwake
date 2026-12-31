"""What needs no model: a few words that mean one key, "open Files", a web search, a percentage.

The small form of `QuickCommand.swift`, `Local.swift` and `Percentage.swift`. Only what cannot mean anything
else is taken; everything else goes to the agent.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from decimal import Decimal
from typing import Optional, Sequence

from .intake import WebSearch
from .policy import resolve_app
from .types import AgentKey, AgentStep, Problem


@dataclass(frozen=True)
class LocalCommand:
    step: AgentStep
    label: str  # in the list of steps
    said: str  # once it has worked


# --- Keys -------------------------------------------------------------------------------------------

_KEYS: dict[AgentKey, tuple[str, str]] = {  # what is said, and what is shown
    AgentKey.COPY: ("copy|copy selection", "Pressed Copy"),
    AgentKey.PASTE: ("paste|paste here", "Pressed Paste"),
    AgentKey.CUT: ("cut|cut selection", "Pressed Cut"),
    AgentKey.UNDO: ("undo|undo last change", "Pressed Undo"),
    AgentKey.REDO: ("redo", "Pressed Redo"),
    AgentKey.SELECT_ALL: ("select all|select everything", "Pressed Select All"),
    AgentKey.SAVE: ("save|save file|save document", "Pressed Save"),
    AgentKey.NEW_TAB: ("new tab|open new tab|open tab", "New tab"),
    AgentKey.CLOSE_TAB: ("close tab|close current tab", "Pressed Close Tab"),
    AgentKey.REOPEN_TAB: ("reopen tab|reopen closed tab|reopen last tab|open closed tab", "Pressed Reopen Tab"),
    AgentKey.NEXT_TAB: ("next tab|go to next tab|switch to next tab", "Next tab"),
    AgentKey.PREVIOUS_TAB: ("previous tab|last tab|go to previous tab|switch to previous tab", "Previous tab"),
    AgentKey.BACK: ("go back|back|previous page|go to previous page", "Back"),
    AgentKey.FORWARD: ("go forward|forward", "Forward"),
    AgentKey.RELOAD: ("reload|refresh|reload page|refresh page|reload tab|refresh tab", "Reloading"),
    AgentKey.FIND: ("find|find on page|find in page", "Pressed Find"),
    AgentKey.PAGE_UP: ("scroll up|page up|scroll up page", "Up"),
    AgentKey.PAGE_DOWN: ("scroll down|page down|scroll|scroll down page", "Down"),
    AgentKey.TOP: ("scroll to top|go to top|scroll all way up", "Top"),
    AgentKey.BOTTOM: ("scroll to bottom|go to bottom|scroll all way down", "Bottom"),
    AgentKey.ZOOM_IN: ("zoom in", "Zoom in"),
    AgentKey.ZOOM_OUT: ("zoom out", "Zoom out"),
    AgentKey.ACTUAL_SIZE: ("reset zoom|actual size", "Actual size"),
    AgentKey.NEW: ("new window|open new window", "New window"),
    AgentKey.VOLUME_UP: ("volume up|louder|turn up volume|turn volume up|increase volume", "Louder"),
    AgentKey.VOLUME_DOWN: (
        "volume down|quieter|turn down volume|turn volume down|decrease volume|lower volume", "Quieter",
    ),
    AgentKey.NEXT_TRACK: ("next track|next song|skip song|skip track", "Next track"),
    AgentKey.PREVIOUS_TRACK: ("previous track|previous song", "Previous track"),
}
_PHRASES = {phrase: key for key, (phrases, _) in _KEYS.items() for phrase in phrases.split("|")}
_SMALL = frozenset("please the a this that it now just okay ok um uh my one".split())


def quick_key(text: str) -> Optional[AgentKey]:
    """"Please go to the next tab", but not "copy the title into a note"."""
    if len(text) > 60 or "?" in text and not text.lower().startswith("c"):
        return None
    said = re.findall(r"[^\W_]+(?:'[^\W_]+)*", text.lower().replace("’", "'"))
    while said[:2] in (["can", "you"], ["could", "you"]):
        said = said[2:]
    return _PHRASES.get(" ".join(word for word in said if word not in _SMALL))


# --- Apps and searches ------------------------------------------------------------------------------

_POLITE = r"(?:(?:please|kindly|(?:could|can|would|will)\s+you)(?:\s*,\s*|\s+))*"
_OPEN_RE = re.compile(_POLITE + r"(?:open|launch|start)\s+(.+?)(?:\s*,?\s+please)?[\s.!?]*", re.IGNORECASE)
_SEARCH_RE = re.compile(_POLITE + r"(?:search\s+the\s+web\s+for|search\s+for|google)\s+(\S.*)", re.IGNORECASE)


def local_command(text: str, installed_apps: Sequence[str] = ()) -> Optional[LocalCommand]:
    text = text.strip()
    key = quick_key(text)
    if key is not None:
        shown = _KEYS[key][1]
        return LocalCommand(AgentStep.press(key), shown, shown + ".")
    if match := _SEARCH_RE.fullmatch(text):
        try:
            query = WebSearch.validate_query(match.group(1))
        except Problem:
            return None
        said = f"The search for “{query}” is in your browser."
        return LocalCommand(AgentStep.search(query), f"Search the web for “{query}”", said)
    # Only one installed app that is called exactly so. "Open Files and find my letter" is a task.
    if match := _OPEN_RE.fullmatch(text):
        app = resolve_app(match.group(1), installed_apps)
        if app is not None:
            return LocalCommand(AgentStep.open(app), f"Open {app}", f"{app} is open.")
    return None


# --- Percentages --------------------------------------------------------------------------------------

_NUMBER = r"([+-]?(?:[0-9]{1,3}(?:,[0-9]{3}){1,4}|[0-9]{1,15})(?:\.[0-9]{1,6})?)"
_PERCENT_RE = re.compile(
    rf"(?:(?:i need to calculate how much|calculate|what is|what's|how much is|find) )?{_NUMBER} *(?:%|percent) of {_NUMBER}(?: is)?[?.!]?"
)


@dataclass(frozen=True)
class Percentage:
    expression: str
    result: str


def parse_percentage(text: str) -> Optional[Percentage]:
    match = _PERCENT_RE.fullmatch(" ".join(text.lower().split()))
    if match is None:
        return None
    rate, amount = (Decimal(number.replace(",", "")) for number in match.groups())
    return Percentage(f"{_plain(rate)}% of {_plain(amount)}", _plain(rate * amount / 100))


def _plain(value: Decimal) -> str:
    text = format(value, "f")
    return (text.rstrip("0").rstrip(".") if "." in text else text) or "0"
