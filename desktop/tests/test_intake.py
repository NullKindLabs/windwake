import pytest

from windwake_desktop.core.intake import WebSearch, canonical_phrase, heard, validate_answer, validate_typed_request
from windwake_desktop.core.types import InputBlocked, Problem


def test_a_transcript_is_a_stop_a_request_or_nothing():
    for said in ("stop", "Stop, Windwake!", "wind wake stop", "Never mind.", "Please cancel that."):
        assert heard(said).kind == "stop", said
    assert heard("Stop the music and open Notes").kind == "request"
    assert heard(" Open Firefox. ") .text == "Open Firefox."
    assert heard("  ").kind == heard("...").kind == "nothing"
    assert heard("open\u202enotes").kind == heard("x" * 1001).kind == "blocked"


def test_a_spoken_yes_is_never_consent():
    for said in ("yes", "Approve", "Confirm.", "go ahead", "run remaining steps"):
        assert heard(said).kind == "consent", said


def test_web_search_validation_and_fixed_url():
    assert WebSearch.url_for("C++ & Swift") == "https://www.google.com/search?q=C%2B%2B%20%26%20Swift"
    for bad in ("", "x" * 257, "cats\nand dogs", "cats\u202edogs"):
        with pytest.raises(Problem):
            WebSearch.validate_query(bad)


def test_typed_request_and_answer_validation():
    assert validate_typed_request("  open Notes  ") == "open Notes"
    for bad in ("", "   ", "open\nnotes", "open\u200fnotes", "x" * 1001):
        with pytest.raises(InputBlocked):
            validate_typed_request(bad)
    assert validate_answer(" Sam Lee ") == "Sam Lee"
    for bad in ("", "a\nb", "a\x01b", "x" * 2001):
        with pytest.raises(InputBlocked):
            validate_answer(bad)


def test_canonical_phrase():
    assert canonical_phrase("  Please, STOP, windwake!  ") == "stop windwake"
