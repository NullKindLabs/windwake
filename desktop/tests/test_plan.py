"""Reading a reply, planned steps on a new screen, and the proof that a task is done."""

import json

import pytest

from windwake_desktop.core.ahead import Drop, is_reached, resolve, wants_answer
from windwake_desktop.core.plan import AgentPrompt, Finish, ReplyStream, StepFormatProblem
from windwake_desktop.core.types import AgentKey, AgentStep, ControlKind, ScreenControl, ScreenState

BUTTON, FIELD, ITEM, LINK = ControlKind.BUTTON, ControlKind.FIELD, ControlKind.ITEM, ControlKind.LINK


def screen(*lines, app="Firefox", window="Shop"):
    return ScreenState(app=app, window=window, lines=tuple(lines), is_browser=True)


@pytest.mark.parametrize(
    "bad",
    [
        "", "[]", "hello", '{"do":"run"}', '{"do":"click"}', '{"do":"click","id":"1"}', '{"do":"click","id":true}',
        '{"do":"type","id":1}', '{"do":"type","id":1,"text":"a\\u202eb"}', '{"do":"type","id":1,"text":"x","submit":"yes"}',
        '{"do":"press","key":"undo"}', '{"do":"press","key":"cut"}', '{"do":"scroll","direction":"left"}',
        '{"do":"url","text":"javascript:alert(1)"}', '{"do":"url","text":"https://a:b@example.com"}', '{"do":"answer"}',
        '{"do":"wait"}{"do":"answer","text":"x"}', '{"steps":[]}', json.dumps({"steps": [{"do": "wait"}] * 9}),
    ],
)
def test_only_the_listed_steps_are_read(bad):
    with pytest.raises(StepFormatProblem):
        AgentPrompt.parse(bad)


def test_what_a_reply_may_hold():
    assert AgentPrompt.parse('```json\n{"do":"wait"}\n```').steps == (AgentStep.wait(),)
    assert AgentPrompt.parse('{"do":"wait"}\n{"do":"wait"}').steps == (AgentStep.wait(),)
    plan = AgentPrompt.parse(
        '{"steps":[{"do":"url","text":"https://example.com","note":"Total 12"},{"do":"type","name":"Search","text":"a","submit":true}],'
        '"finish":{"say":"Done.","see":["Results | 12"]}}'
    )
    assert [step.kind for step in plan.steps] == ["url", "type"] and plan.steps[1].name == "Search"
    assert plan.finish == Finish("Done.", ("Results | 12",)) and plan.note == "Total 12"
    # A number belongs to the old page; what comes after it, and the end it was to bring, are left out.
    plan = AgentPrompt.parse(
        '{"steps":[{"do":"url","text":"https://example.com"},{"do":"click","id":3}],"finish":{"say":"Done.","see":["x"]}}'
    )
    assert len(plan.steps) == 1 and plan.finish is None
    # Opening something and an answer stand alone.
    assert len(AgentPrompt.parse('{"steps":[{"do":"click","id":1},{"do":"answer","text":"ok"}]}').steps) == 1


def test_steps_are_found_while_the_reply_comes_in():
    text = '```json\n{"steps": [{"do":"type","id":1,"text":"a } , ] b"} , {"do":"click","id":2}],"finish":{"say":"x"}}\n```'
    for size in (1, 7, 500):
        stream, found = ReplyStream(), []
        for at in range(0, len(text), size):
            found += stream.feed(text[at : at + size])
        assert found == [{"do": "type", "id": 1, "text": "a } , ] b"}, {"do": "click", "id": 2}]
    assert ReplyStream().feed('{"do":"click","id":1}') == []


def test_a_named_step_needs_exactly_one_harmless_thing():
    before = screen(ScreenControl(1, BUTTON, "From"))
    now = screen(
        ScreenControl(1, BUTTON, "From"), ScreenControl(2, ITEM, "Varanasi (VNS), India"), ScreenControl(3, LINK, "Paris"),
        ScreenControl(4, ITEM, "Paris"), ScreenControl(5, LINK, "Rome"), ScreenControl(6, LINK, "Rome"),
        ScreenControl(7, BUTTON, "Send"), ScreenControl(8, FIELD, "Password", is_secure=True), ScreenControl(9, FIELD, "Note"),
    )

    def named(name, kind="click", **more):
        return resolve(AgentStep(kind=kind, name=name, **more), before, now)

    assert named("Varanasi") == AgentStep.click(2)
    assert named("Paris", role="item") == AgentStep.click(4)
    assert isinstance(named("Rome"), Drop) and isinstance(named("Send"), Drop) and isinstance(named("Password"), Drop)
    assert named("Berlin") is None
    # Return is left out in a field nobody has seen, unless it is a search.
    assert named("Note", "type", text="hi", submit=True) == AgentStep.type_into(9, "hi", submit=False)


def test_a_risky_button_is_not_pressed_once_something_asks():
    before = screen(ScreenControl(1, BUTTON, "Delete"), ScreenControl(2, FIELD, "Name"))
    question = screen(ScreenControl(1, BUTTON, "Cancel"), ScreenControl(2, BUTTON, "Delete"), ScreenControl(3, FIELD, "Name"))
    assert isinstance(resolve(AgentStep.click(1), before, question), Drop)
    assert resolve(AgentStep.type_into(2, "x"), before, question) == AgentStep.type_into(3, "x")
    assert isinstance(resolve(AgentStep.type_into(2, "x"), before, screen(app="Mail")), Drop)
    assert isinstance(resolve(AgentStep.press(AgentKey.CLOSE_TAB), before, question), Drop)
    assert resolve(AgentStep.press(AgentKey.TAB), before, question) == AgentStep.press(AgentKey.TAB)


def reached(see, before, now, goal="show the open orders"):
    return is_reached(Finish("Done.", (see,)), before, now, goal)


def test_the_end_must_be_new_and_free_of_trouble():
    before = screen("Orders", "Order 7", "Waiting", "Sent 12")
    assert reached("Order 7 | Open", before, screen("Orders", "Order 7", "Open"))
    assert not reached("Order 7", before, screen("Orders", "Order 7", "Open"))  # it was there before
    assert not reached("Open", before, screen("Orders", "Order 7", "Not open"))
    assert not reached("Open", before, screen("Orders", "Order 7", "Open", "An error occurred"))
    assert not reached("Order 7 | Open", before, screen("Order 7", "a", "b", "c", "Open"))  # of another row
    assert not reached("Open", before, screen("Open", ScreenControl(1, BUTTON, "OK"), ScreenControl(2, BUTTON, "Cancel")))
    assert not reached("Sent", before, screen("Orders", "Order 7", "Waiting", "Sent 13"), "send it")
    assert reached("Inbox", before, ScreenState(app="Mail", window="Inbox", lines=()))


def test_what_still_stands_in_the_field_was_not_sent():
    field = ScreenControl(1, FIELD, "Message")
    before = screen(field)
    draft = screen(ScreenControl(1, FIELD, "Message", value="I am late"))
    assert not reached("I am late", before, draft, "tell Sam I am late")
    assert reached("I am late", before, screen(field, "I am late"), "tell Sam I am late")


@pytest.mark.parametrize("goal,wanted", [
    ("what is the weather", True), ("find me a cheap lamp", True), ("open the page and tell me the price", True),
    ("is it raining?", True), ("open Files", False), ("search for blue lamps", False), ("and then summarise it", True),
])
def test_questions_are_answered_and_not_foretold(goal, wanted):
    assert wants_answer(goal) is wanted
