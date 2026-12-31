"""What may come in: typed requests, answers and transcripts, and the one address a web search goes to.

A spoken "yes" is never consent; what needs a yes is allowed on screen.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from urllib.parse import quote

from .types import InputBlocked, Problem, has_bidi_or_control

MAX_INPUT_LENGTH = 1000

_STOP = re.compile(r"(?:(?:hey )?(?:wind ?wake|open ?fall) )?(?:stop|cancel|never ?mind|cancel that|stop it|stop that)(?: (?:wind ?wake|open ?fall))?")
_CONSENT = frozenset({"yes", "approve", "approve and run once", "run remaining steps", "confirm", "allow", "go ahead"})


@dataclass(frozen=True)
class Heard:
    kind: str  # nothing | stop | consent | blocked | request
    text: str = ""


def canonical_phrase(text: str) -> str:
    """Lower case, without punctuation and "please"."""
    said = re.findall(r"\w+(?:'\w+)*", text.lower().replace("’", "'"))
    return " ".join(word for word in said if word != "please")


def heard(text: str) -> Heard:
    """What a finished transcript is."""
    phrase = canonical_phrase(text)
    if not phrase:
        return Heard("nothing")
    if _STOP.fullmatch(phrase):
        return Heard("stop")
    if phrase in _CONSENT:
        return Heard("consent", "A spoken yes does not allow a step. Press Allow or Don't allow.")
    try:
        return Heard("request", validate_typed_request(text))
    except InputBlocked as problem:
        return Heard("blocked", str(problem))


class WebSearch:
    @staticmethod
    def validate_query(raw: str) -> str:
        if has_bidi_or_control(raw):
            raise Problem("Search query contains unsupported characters.")
        query = raw.strip(" ")
        if not query:
            raise Problem("Enter a search query.")
        if len(query) > 256:
            raise Problem("Search query must be 256 characters or fewer.")
        return query

    @classmethod
    def url_for(cls, query: str) -> str:
        return "https://www.google.com/search?q=" + quote(cls.validate_query(query), safe="-._~")


def _checked(text: str, limit: int, empty: str) -> str:
    text = text.strip()
    if not text:
        raise InputBlocked(empty)
    if len(text) > limit:
        raise InputBlocked(f"Keep it under {limit} characters.")
    if has_bidi_or_control(text):
        raise InputBlocked("Line breaks and hidden control characters are not possible here.")
    return text


def validate_typed_request(text: str) -> str:
    return _checked(text, MAX_INPUT_LENGTH, "Enter a request.")


def validate_answer(text: str) -> str:
    return _checked(text, 2000, "Type an answer.")
