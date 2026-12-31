"""What a planned step means on the screen there is now, and whether the end that was foretold is there.

The small form of `PlanAhead.swift`. The model has not seen this screen, so only what cannot do harm runs
without a new look: one thing that bears the name, in the same app. Whatever sends, pays, deletes, saves
or agrees goes back to the model, which then sees the screen first.
"""

from __future__ import annotations

import re
from typing import Optional, Union

from .plan import Finish
from .policy import AgentPolicy, is_message, is_risky, is_search_field, words
from .types import AgentKey, AgentStep, ControlKind, ScreenControl, ScreenState

LOOK_FIRST = "the screen has to be looked at first"


class Drop(str):
    """Why a planned step does not run."""


Found = Union[AgentStep, Drop, None]  # None: not there yet, it may still come


def resolve(step: AgentStep, shown: ScreenState, screen: ScreenState) -> Found:
    """`step` as it is to run on `screen`, when it was made for `shown`."""
    is_seen = screen is shown or screen.has_same_controls(shown)
    if step.name is not None:
        return _named(step, screen, is_seen)
    if is_seen or step.kind == "scroll":
        return step
    if step.kind == "press":
        if step.key == AgentKey.CLOSE_TAB or step.key == AgentKey.ENTER and not _enters_harmlessly(screen):
            return Drop(LOOK_FIRST)
        return step
    if step.kind not in ("click", "type"):
        return Drop(LOOK_FIRST)
    if screen.app != shown.app:
        return Drop("another app is in front")
    # Typing into a form or opening a list moves the numbers; the control that was meant is the same one.
    old = shown.control(step.control_id)
    now = _counterpart(old, shown, screen) if old is not None else None
    if old is None or now is None:
        return Drop("it is not there any more")
    # The same button may mean something else once a question is in front of it.
    if is_risky(old.label) and (screen.window != shown.window or asks(screen, shown)):
        return Drop(LOOK_FIRST)
    return AgentStep(kind=step.kind, control_id=now.id, text=step.text, submit=step.submit)


def _counterpart(old: ScreenControl, shown: ScreenState, screen: ScreenState) -> Optional[ScreenControl]:
    def alike(state: ScreenState) -> list[ScreenControl]:
        return [c for c in state.controls if c.kind == old.kind and c.label == old.label and c.is_secure == old.is_secure]

    before, now = alike(shown), alike(screen)
    return now[before.index(old)] if len(before) == len(now) else None


def _named(step: AgentStep, screen: ScreenState, is_seen: bool) -> Found:
    types = step.kind == "type"
    wanted = words(step.name or "")
    if not wanted:
        return Drop("it has no name")
    named = [
        (c, words(c.label)) for c in screen.controls if not c.is_browser_ui and (c.accepts_text or not types)
    ]
    # The same words first, then what begins with them: "Varanasi (VNS), India" for "Varanasi".
    found = [c for c, own in named if own == wanted] or [c for c, own in named if own[: len(wanted)] == wanted]
    if len(found) > 1 and step.role is not None:
        found = [c for c in found if c.kind.value == step.role] or found
    if not found:
        return None
    if len(found) > 1:
        return Drop(f"several things are called “{ScreenState.clean(step.name or '', 60)}”")
    control = found[0]
    if control.is_secure:
        return Drop("password fields are off limits")
    if not types and not control.accepts_text and is_risky(control.label) and not is_seen:
        return Drop(LOOK_FIRST)
    # Return in a field nobody has seen could send something.
    submit = step.submit and (is_search_field(control) or is_seen)
    return AgentStep(kind=step.kind, control_id=control.id, text=step.text, submit=submit)


def _enters_harmlessly(screen: ScreenState) -> bool:
    """Return picks the first entry of a list or starts a search; in a message it would send."""
    return any(
        c.is_focused and c.kind == ControlKind.FIELD and not c.is_secure and not is_message(c) for c in screen.controls
    )


# --- The end ----------------------------------------------------------------------------------------

_ANSWERS = frozenset(
    ("ok", "cancel", "yes", "no", "close", "dismiss", "got it", "accept", "allow", "agree", "continue", "not now",
     "don't allow", "confirm")
)
_TROUBLES = frozenset(
    "error failed failure unable invalid required denied expired oops wrong unavailable couldn't cannot can't unsaved".split()
)
_DENIALS = frozenset(
    "not no never nothing none isn't wasn't weren't aren't hasn't haven't didn't doesn't don't won't nor without un "
    "before until pending".split()
)
_QUESTIONS = frozenset(
    "what what's which who whose when where why how is are does do did was were should".split()
)
_TELLING = frozenset(
    "summarize summarise explain compare read count cheapest best price check describe report list recommend".split()
)


def _plain(text: str) -> list[str]:
    return re.findall(r"[^\W\d_']+(?:'[^\W\d_]+)?", text.lower().replace("’", "'"))


def asks(screen: ScreenState, before: ScreenState) -> bool:
    """A question came up that was not there before."""

    def buttons(state: ScreenState) -> set[str]:
        kinds = (ControlKind.BUTTON, ControlKind.LINK)
        return {c.label.lower().strip() for c in state.controls if c.kind in kinds and not c.is_browser_ui} & _ANSWERS

    return bool(buttons(screen) - buttons(before))


def wants_answer(goal: str) -> bool:
    """The user wants to know something. That is answered from the screen, never foretold."""
    if "?" in goal:
        return True
    for clause in re.split(r"[.;,!\n]", goal):
        said = _plain(clause)
        while said and said[0] in ("and", "then", "also", "please", "so", "okay", "ok", "hey"):
            said.pop(0)
        if said and said[0] in _QUESTIONS or any(word in _TELLING for word in said):
            return True
        for word, following in zip(said, said[1:]):
            if word in ("find", "get", "give", "let", "tell") and following == "me":
                return True
            if following in _QUESTIONS and word in ("me", "out", "and", "see", "then", "tell"):
                return True
    return False


class _Told:
    """A text as the proof of an end looks at it."""

    def __init__(self, text: str) -> None:
        self.words = words(text)
        self.plain = set(_plain(text))
        self.without_numbers = [w for w in self.words if not any(ch.isdigit() for ch in w)]
        self.has_number = len(self.without_numbers) < len(self.words)

    def tells(self, part: "_Told") -> bool:
        """"Not sent" holds the word "sent" too, and does not tell it."""
        size = len(part.words)
        holds = any(self.words[i : i + size] == part.words for i in range(len(self.words) - size + 1))
        return holds and size > 0 and (self.plain & _DENIALS) <= part.plain


def is_reached(finish: Finish, before: ScreenState, now: ScreenState, goal: str) -> bool:
    """True only when the screen itself shows that it worked: the words are there now and were not before the
    steps, and nothing went wrong or asks something."""
    if wants_answer(goal) or asks(now, before):
        return False
    told, old = [_Told(t) for t in now.texts], [_Told(t) for t in before.texts]
    old_words = {tuple(t.words) for t in old}
    old_kinds = {tuple(t.without_numbers) for t in old}
    is_new = [tuple(t.words) not in old_words for t in told]
    if any(new and len(t.plain) < 40 and t.plain & _TROUBLES for new, t in zip(is_new, told)):
        return False
    sends = AgentPolicy.wants_to_send(goal)
    title, old_title = _Told(now.window), _Told(before.window)
    has_new_title = title.without_numbers != old_title.without_numbers  # "Inbox (13)" after "Inbox (12)" is the same page

    def is_shown(index: int) -> bool:
        line = now.lines[index]
        if not isinstance(line, ScreenControl):
            return True
        # What still stands in a field has not been sent.
        return not (sends and line.accepts_text) and (not line.is_browser_ui or line.is_address_bar)

    shown = [index for index in range(len(told)) if is_shown(index)]

    def proves(see: str) -> bool:
        pieces = [piece for piece in map(_Told, see.split("|")) if piece.words]
        ends: Optional[dict[int, bool]] = None  # the lines the pieces so far can end on, and whether one is new
        by_title = False
        for piece in pieces:
            if title.tells(piece) and (has_new_title or not sends and piece.has_number and not old_title.tells(piece)):
                by_title = True
                continue
            # "Sent 13" after "Sent 12" says nothing about "Sent": something else counted on.
            spots = {
                i: is_new[i] and (piece.has_number or tuple(told[i].without_numbers) not in old_kinds)
                for i in shown
                if told[i].tells(piece)
            }
            if ends is not None:  # The state of one row does not prove anything about another.
                spots = {
                    i: new or any(ends.get(j, False) for j in range(i - 2, i + 1))
                    for i, new in spots.items()
                    if any(j in ends for j in range(i - 2, i + 1))
                }
            if not spots:
                return False
            ends = spots
        if not pieces or not (by_title or ends is not None and any(ends.values())):
            return False
        # Of a message, only what was nowhere before speaks: there may be others that were sent.
        return not sends or has_new_title or not all(any(line.tells(piece) for line in old) for piece in pieces)

    return any(proves(see) for see in finish.see)
