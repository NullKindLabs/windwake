import pytest

from windwake_desktop.core.local_commands import _KEYS, local_command, parse_percentage, quick_key
from windwake_desktop.core.task_phase import ApprovalDetails
from windwake_desktop.core.types import MODEL_KEYS, AgentKey, AgentStep

INSTALLED = ["Calculator", "Files", "Firefox", "Google Chrome", "Terminal"]


def test_percentage_examples():
    for text, expression, result in (
        ("What is 12.5% of 8,500?", "12.5% of 8500", "1062.5"),
        ("calculate 15 percent of 8500", "15% of 8500", "1275"),
        ("how much is 20% of 50?", "20% of 50", "10"),
        ("what is 0.1% of 3", "0.1% of 3", "0.003"),
        ("0% of 10", "0% of 10", "0"),
        ("200% of 1000", "200% of 1000", "2000"),
    ):
        found = parse_percentage(text)
        assert (found.expression, found.result) == (expression, result)
    # What asks for more than the number is a task: it must not count as done with the number alone.
    for text in ("what is the weather", "what is 12% of", "what is 12% of 50 plus 3", "what is 5% of 80 and open Calculator"):
        assert parse_percentage(text) is None


@pytest.mark.parametrize("said,key", [
    ("undo", AgentKey.UNDO), ("Scroll down.", AgentKey.PAGE_DOWN), ("please go to the next tab", AgentKey.NEXT_TAB),
    ("Could you scroll down the page?", AgentKey.PAGE_DOWN), ("ok reload this page now", AgentKey.RELOAD),
    ("Turn the volume up", AgentKey.VOLUME_UP), ("select all", AgentKey.SELECT_ALL), ("save it", AgentKey.SAVE),
    ("copy the title into a note", None), ("undo?", None), ("don't undo", None), ("go back to the start and read it", None),
    ("scroll sideways", None), ("save the report as a PDF", None), ("", None),
])
def test_a_few_words_mean_one_key(said, key):
    assert quick_key(said) is key


def test_every_key_only_the_user_may_press_can_be_said():
    assert set(AgentKey) - MODEL_KEYS <= set(_KEYS)


def test_open_and_search():
    def step(text):
        found = local_command(text, INSTALLED)
        return found and found.step

    assert step("Open Calculator") == step("could you please open calculator?") == AgentStep.open("Calculator")
    assert step("please launch chrome") == AgentStep.open("Google Chrome")
    # Anything else in the sentence, a name that is not installed or one that is off limits is no plain command.
    for text in ("don't open Calculator", "open Terminal", "open ../../bin/sh", "open unknownapp", "open Files and find my letter"):
        assert step(text) is None, text
    assert step("search for C++ & Swift") == AgentStep.search("C++ & Swift")
    assert step("Google SwiftUI") == AgentStep.search("SwiftUI")
    assert step("search the web for ") is None and step("search for cats\nand dogs") is None
    assert step("click Save") is None


def test_approval_details_quotes():
    d = ApprovalDetails.parse('Click “Save”', "This may be hard to undo.")
    assert d.destination == "Save"
    d2 = ApprovalDetails.parse('Type “a” and “b” in “Note”', "Return may send.")
    assert d2.action == "Type text" and d2.payload == "a” and “b" and d2.destination == "Note"
