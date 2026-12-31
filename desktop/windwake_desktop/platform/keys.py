"""Which keys make up each AgentKey on Linux. One table, two ways to name a key."""

from __future__ import annotations

from ..core.types import AgentKey

# X11 keysym name -> Linux evdev code (used by the XDG RemoteDesktop portal).
EVDEV = {
    "Escape": 1, "0": 11, "minus": 12, "equal": 13, "Tab": 15, "r": 19, "t": 20, "Return": 28, "Control_L": 29,
    "a": 30, "s": 31, "f": 33, "l": 38, "Shift_L": 42, "z": 44, "x": 45, "c": 46, "v": 47, "n": 49, "w": 17,
    "Alt_L": 56, "Home": 102, "Up": 103, "Prior": 104, "Left": 105, "Right": 106, "End": 107, "Down": 108,
    "Next": 109, "XF86AudioLowerVolume": 114, "XF86AudioRaiseVolume": 115, "XF86AudioNext": 163, "XF86AudioPrev": 165,
}

X11_CHORDS: dict[AgentKey, tuple[str, ...]] = {
    AgentKey.ENTER: ("Return",),
    AgentKey.ESCAPE: ("Escape",),
    AgentKey.TAB: ("Tab",),
    AgentKey.UP: ("Up",),
    AgentKey.DOWN: ("Down",),
    AgentKey.LEFT: ("Left",),
    AgentKey.RIGHT: ("Right",),
    AgentKey.PAGE_UP: ("Prior",),
    AgentKey.PAGE_DOWN: ("Next",),
    AgentKey.HOME: ("Home",),
    AgentKey.END: ("End",),
    AgentKey.TOP: ("Control_L", "Home"),
    AgentKey.BOTTOM: ("Control_L", "End"),
    AgentKey.NEW_TAB: ("Control_L", "t"),
    AgentKey.CLOSE_TAB: ("Control_L", "w"),
    AgentKey.REOPEN_TAB: ("Control_L", "Shift_L", "t"),
    AgentKey.NEXT_TAB: ("Control_L", "Next"),
    AgentKey.PREVIOUS_TAB: ("Control_L", "Prior"),
    AgentKey.FIND: ("Control_L", "f"),
    AgentKey.RELOAD: ("Control_L", "r"),
    AgentKey.BACK: ("Alt_L", "Left"),
    AgentKey.FORWARD: ("Alt_L", "Right"),
    AgentKey.ADDRESS: ("Control_L", "l"),
    AgentKey.NEW: ("Control_L", "n"),
    AgentKey.COPY: ("Control_L", "c"),
    AgentKey.PASTE: ("Control_L", "v"),
    AgentKey.CUT: ("Control_L", "x"),
    AgentKey.UNDO: ("Control_L", "z"),
    AgentKey.REDO: ("Control_L", "Shift_L", "z"),
    AgentKey.SELECT_ALL: ("Control_L", "a"),
    AgentKey.SAVE: ("Control_L", "s"),
    AgentKey.ZOOM_IN: ("Control_L", "equal"),
    AgentKey.ZOOM_OUT: ("Control_L", "minus"),
    AgentKey.ACTUAL_SIZE: ("Control_L", "0"),
    AgentKey.VOLUME_UP: ("XF86AudioRaiseVolume",),
    AgentKey.VOLUME_DOWN: ("XF86AudioLowerVolume",),
    AgentKey.NEXT_TRACK: ("XF86AudioNext",),
    AgentKey.PREVIOUS_TRACK: ("XF86AudioPrev",),
}
EVDEV_CHORDS = {key: tuple(EVDEV[name] for name in chord) for key, chord in X11_CHORDS.items()}
