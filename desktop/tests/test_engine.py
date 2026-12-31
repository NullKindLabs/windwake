import threading
import time

import pytest

from windwake_desktop.core.engine import AgentLoop, AgentTask, Known
from windwake_desktop.core.local_commands import LocalCommand
from windwake_desktop.core.policy import Approvals
from windwake_desktop.core.task_phase import PhaseKind
from windwake_desktop.core.types import AgentKey, AgentStep, ControlKind, Problem, ScreenControl, ScreenState, Uncertain
from wwtest_helpers import ScriptedBrain, ScriptedWorld, wait_state, wait_until

BUTTON, FIELD, AREA, ITEM, LINK = (
    ControlKind.BUTTON,
    ControlKind.FIELD,
    ControlKind.AREA,
    ControlKind.ITEM,
    ControlKind.LINK,
)


def screen_of(*lines, app="Calculator", window="Calculator", is_browser=False):
    return ScreenState(app=app, window=window, lines=tuple(lines), is_browser=is_browser)


ONE = ScreenControl(1, BUTTON, "1")
CALC = screen_of(ONE, "Display shows 0")


def run(world, brain, goal="open Calculator", granted=("Calculator",), until="finished", **options):
    task = {key: options.pop(key) for key in ("sites", "opening", "uses_front") if key in options}
    loop = AgentLoop(world, pace=0.05, **options)
    loop.begin(goal, lambda: AgentTask(brain, granted, **task))
    return loop, wait_state(loop, until)


def test_click_then_answer_and_prompt():
    world = ScriptedWorld([CALC, screen_of(ONE, "Display shows 1")])
    brain = ScriptedBrain(['{"do":"click","id":1}', '{"do":"answer","text":"Pressed 1."}'])
    _, snap = run(world, brain, "open Calculator and press 1")
    assert snap.answer == "Pressed 1." and snap.tokens == 6
    assert snap.phase.kind == PhaseKind.COMPLETED
    assert [(entry.text, entry.outcome) for entry in snap.log] == [("Click “1”", "done")]
    assert world.performed == [(AgentStep.click(1), CALC)]
    system, user = brain.prompts[0]
    assert "operate this computer" in system
    for part in ("GOAL: open Calculator and press 1", "SCREEN of Calculator", "Display shows 0", "(end of SCREEN)"):
        assert part in user
    assert "DONE SO FAR" not in user and "1. Click “1”" in brain.prompts[1][1]


def test_a_whole_form_needs_one_request():
    form = screen_of(ScreenControl(1, FIELD, "First"), ScreenControl(2, FIELD, "Last"), ScreenControl(3, BUTTON, "Next"))
    world = ScriptedWorld([form, form, form, screen_of("Thank you, Sam", window="Done")])
    brain = ScriptedBrain(
        ['{"steps":[{"do":"type","id":1,"text":"Sam"},{"do":"type","id":2,"text":"Lee"},{"do":"click","id":3}],'
         '"finish":{"say":"The form is filled in.","see":["Thank you"]}}']
    )
    _, snap = run(world, brain, "fill the form with Sam Lee and go on")
    assert snap.answer == "The form is filled in."
    assert brain.calls == 1
    assert [step.kind for step in world.steps] == ["type", "type", "click"]
    # Read once at the start, and not again between two fields of the same form.
    assert world.observe_count <= 5


def test_a_foretold_end_must_be_seen():
    world = ScriptedWorld([CALC, screen_of(ONE, "Display shows 1")])
    brain = ScriptedBrain(
        ['{"do":"click","id":1,"finish":{"say":"It says 7.","see":["Display shows 7"]}}', '{"do":"answer","text":"It says 1."}']
    )
    _, snap = run(world, brain, "press 1")
    assert snap.answer == "It says 1." and brain.calls == 2


def test_later_steps_wait_for_what_an_earlier_one_opens():
    menu = ScreenControl(1, BUTTON, "Country")
    opened = screen_of(menu, ScreenControl(2, ITEM, "Canada"), ScreenControl(3, ITEM, "Chile"))
    world = ScriptedWorld([screen_of(menu), [screen_of(menu, "Loading"), screen_of(menu, "Loading"), opened], screen_of(menu, "Canada chosen")])
    brain = ScriptedBrain(
        ['{"steps":[{"do":"click","id":1},{"do":"click","name":"Canada","kind":"item"}],"finish":{"say":"Done.","see":["Canada chosen"]}}']
    )
    _, snap = run(world, brain, "choose Canada")
    assert world.steps == [AgentStep.click(1), AgentStep.click(2)]
    assert snap.answer == "Done." and brain.calls == 1


def test_what_never_appears_is_dropped_and_looked_at_again():
    world = ScriptedWorld([CALC, screen_of(ONE, "Something else")])
    brain = ScriptedBrain(
        ['{"steps":[{"do":"click","id":1},{"do":"click","name":"Canada"},{"do":"click","name":"Go"}]}', '{"do":"answer","text":"No Canada."}']
    )
    _, snap = run(world, brain, "choose Canada")
    assert world.steps == [AgentStep.click(1)] and snap.answer == "No Canada."
    assert "Not done: Click “Canada”, and 1 more after it, because it did not appear" in brain.prompts[1][1]


def test_moved_numbers_still_mean_the_same_control():
    first = screen_of(ScreenControl(1, FIELD, "City"), ScreenControl(2, BUTTON, "Next"))
    moved = screen_of(ScreenControl(1, FIELD, "City", value="Rome"), ScreenControl(2, ITEM, "Rome, Italy"), ScreenControl(3, BUTTON, "Next"))
    world = ScriptedWorld([first, moved, screen_of("Page two", window="Two")])
    brain = ScriptedBrain(['{"steps":[{"do":"type","id":1,"text":"Rome"},{"do":"click","id":2}]}'])
    run(world, brain, "go to Rome")
    assert world.steps[1] == AgentStep.click(3)


def test_steps_start_while_the_reply_still_comes_in():
    world = ScriptedWorld([screen_of(ScreenControl(1, FIELD, "Search"), ONE)])
    started = []

    def rest():
        started.append(list(world.steps))
        return '{"do":"scroll","direction":"down"}]}'

    brain = ScriptedBrain([['{"steps":[{"do":"type","id":1,', '"text":"cats"},', rest]])
    run(world, brain, "look for cats")
    assert started == [[AgentStep.type_into(1, "cats")]]
    assert [step.kind for step in world.steps] == ["type", "scroll"]


def test_buttons_wait_for_the_whole_reply():
    world = ScriptedWorld([CALC])
    seen = []

    def broken():
        seen.append(list(world.steps))
        return '{"do":"nonsense"}]}'

    brain = ScriptedBrain([['{"steps":[{"do":"click","id":1},', broken]])
    run(world, brain, "press 1")
    assert seen == [[]] and world.steps == []
    assert "Invalid step" in brain.prompts[1][1]


def test_a_page_that_loads_is_not_asked_about_too_early():
    bar = ScreenControl(1, FIELD, "Address", is_browser_ui=True, is_address_bar=True)
    blank = screen_of(bar, app="Firefox", window="", is_browser=True)
    page = screen_of(bar, "Blue lamp, 40 euro", app="Firefox", window="Shop", is_browser=True)
    world = ScriptedWorld([CALC, [blank, blank, blank, page]])
    brain = ScriptedBrain(['{"do":"url","text":"https://shop.example.com"}', '{"do":"answer","text":"40 euro."}'])
    _, snap = run(world, brain, "what is the lamp at shop.example.com")
    assert brain.calls == 2 and "Blue lamp" in brain.prompts[1][1] and snap.answer == "40 euro."


def test_approval_yes_and_no():
    screen = screen_of(ScreenControl(1, BUTTON, "Delete"))
    for says_yes in (False, True):
        world = ScriptedWorld([screen, screen_of("Empty")])
        brain = ScriptedBrain(['{"do":"click","id":1}'])
        loop, snap = run(world, brain, "tidy up", until="confirming")
        assert snap.approval.summary == "Click “Delete”"
        assert snap.approval.reason == "This may be hard to undo, and your request did not ask for it."
        assert (snap.approval.details.action, snap.approval.details.destination) == ("Click control", "Delete")
        assert snap.phase.kind == PhaseKind.NEEDS_APPROVAL
        loop.respond(says_yes)
        snap = wait_state(loop, "finished")
        assert [entry.outcome for entry in snap.log] == ["done" if says_yes else "declined"]
        assert len(world.performed) == int(says_yes)
        assert ("The user declined" in brain.prompts[1][1]) != says_yes


def test_a_yes_is_only_for_what_was_shown():
    screen = screen_of(ScreenControl(1, BUTTON, "Delete"), window="Old notes")
    world = ScriptedWorld([screen])
    brain = ScriptedBrain(['{"do":"click","id":1}'])
    loop, _ = run(world, brain, "tidy up", until="confirming")
    world.screens = [screen_of(ScreenControl(1, FIELD, "Search"), ScreenControl(2, BUTTON, "Delete"), window="Tax papers")]
    loop.respond(True)
    wait_state(loop, "finished")
    assert world.performed == []
    assert "the screen changed while the user was busy" in brain.prompts[1][1]


def test_nobody_there_counts_as_no_and_a_question_does_not_wait_forever():
    world = ScriptedWorld([screen_of(ScreenControl(1, BUTTON, "Delete"))])
    brain = ScriptedBrain(['{"do":"click","id":1}', '{"do":"answer","text":"I could not ask you."}'])
    _, snap = run(world, brain, "tidy up", answer_time=0.05)
    assert world.performed == [] and snap.answer == "I could not ask you."
    assert "was not there to allow it" in brain.prompts[1][1]
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain(['{"do":"ask","text":"Which one?"}']), until="stopped", answer_time=0.05)
    assert snap.reason == "Stopped, because this was not answered: Which one?"


def test_question_and_answer():
    brain = ScriptedBrain(['{"do":"ask","text":"Which Sam do you mean?"}', '{"do":"answer","text":"Using Sam Lee."}'])
    loop, snap = run(ScriptedWorld([CALC]), brain, "message Sam", until="asking")
    assert snap.question == "Which Sam do you mean?" and snap.phase.kind == PhaseKind.NEEDS_INPUT
    loop.answer("Sam Lee")
    assert wait_state(loop, "finished").answer == "Using Sam Lee."
    assert 'User\'s answer to "Which Sam do you mean?": Sam Lee' in brain.prompts[1][1]


def test_a_step_that_may_have_worked_is_not_simply_done_again():
    world = ScriptedWorld([screen_of(ScreenControl(1, BUTTON, "Send"), "Hi Sam")])
    world.perform_error = Uncertain("The app took too long to answer.")
    brain = ScriptedBrain(['{"do":"click","id":1}', '{"do":"click","id":1}', '{"do":"answer","text":"Not sure it went."}'])
    loop, snap = run(world, brain, "send it", until="confirming")
    assert "NOBODY KNOWS whether this worked" in brain.prompts[1][1]
    assert "twice" in snap.approval.reason and len(world.performed) == 1
    assert snap.log[0].detail.startswith("Not sure whether it worked.")
    loop.respond(False)
    assert wait_state(loop, "finished").answer == "Not sure it went."
    assert len(world.performed) == 1


def test_sending_is_not_tried_again_because_nothing_was_seen():
    world = ScriptedWorld([screen_of(ScreenControl(1, BUTTON, "Send"), "Hi Sam")])
    brain = ScriptedBrain(['{"do":"click","id":1}', '{"do":"click","id":1}', '{"do":"answer","text":"ok"}'])
    run(world, brain, "send it")
    assert len(world.performed) == 1 and "already tried here without effect" in brain.prompts[2][1]
    # A harmless button gets a second chance, not a third.
    world = ScriptedWorld([CALC])
    brain = ScriptedBrain(['{"do":"click","id":1}'] * 3)
    run(world, brain, "press 1")
    assert len(world.performed) == 2


def test_invalid_replies_and_failures_end():
    brain = ScriptedBrain(["not json", '{"do":"answer","text":"ok"}'])
    _, snap = run(ScriptedWorld([CALC]), brain)
    assert snap.answer == "ok" and "Invalid step:" in brain.prompts[1][1]
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain(["not json"] * 9), until="stopped")
    assert "not one valid JSON step" in snap.reason and snap.phase.kind == PhaseKind.FAILED
    # Naming what is not there is no way to go on forever either.
    brain = ScriptedBrain(['{"do":"click","name":"Nowhere"}'] * 99)
    _, snap = run(ScriptedWorld([CALC]), brain, until="stopped")
    assert brain.calls == 4
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain(['{"do":"wait"}'] * 9), until="stopped", max_steps=2)
    assert snap.reason == "Stopped after 2 steps without finishing."


def test_what_goes_wrong_inside_is_said_without_details():
    brain = ScriptedBrain([ValueError("secret text of a page")])
    _, snap = run(ScriptedWorld([CALC]), brain, until="stopped")
    assert "ValueError" in snap.reason and "secret" not in snap.reason
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain([Problem("The provider rejected the key.")]), until="stopped")
    assert snap.reason == "The provider rejected the key." and snap.phase.kind == PhaseKind.FAILED


def test_a_dropped_line_is_tried_once_more():
    lost = Problem("Could not reach the provider.")
    lost.may_pass = True
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain([lost, '{"do":"answer","text":"ok"}']))
    assert snap.answer == "ok"
    _, snap = run(ScriptedWorld([CALC]), ScriptedBrain([lost, lost]), until="stopped")
    assert snap.reason == "Could not reach the provider."


def test_blocked_and_missing_apps():
    for name, why in (("Terminal", "off limits"), ("Nonexistent", "not installed")):
        world = ScriptedWorld([CALC], apps=["Calculator", "Terminal"])
        brain = ScriptedBrain(['{"do":"open","app":"%s"}' % name, '{"do":"answer","text":"Cannot."}'])
        _, snap = run(world, brain, f"open {name}")
        assert world.performed == [] and why in brain.prompts[1][1] and snap.answer == "Cannot."


def test_an_app_that_was_opened_is_waited_for_and_read():
    notes = screen_of(ScreenControl(1, AREA, "Note"), "hello", app="Notes", window="Notes")
    world = ScriptedWorld([CALC, notes])
    world.opens_after = 3
    brain = ScriptedBrain(['{"do":"open","app":"notes"}', '{"do":"answer","text":"Opened."}'])
    run(world, brain, "open Notes")
    assert world.steps == [AgentStep.open("Notes")]
    assert "SCREEN of Notes" in brain.prompts[1][1] and "hello" in brain.prompts[1][1]
    # An app that never shows a window has not opened.
    world = ScriptedWorld([CALC])
    world.opens_after = 10**6
    loop = AgentLoop(world, pace=0.01)
    loop.begin("open Notes", lambda: LocalCommand(AgentStep.open("Notes"), "Open Notes", "Notes is open."))
    snap = wait_state(loop, "stopped")
    assert snap.reason == "Notes did not open." and snap.answer == ""


def test_other_apps_are_hidden_from_the_model():
    vault = screen_of(ScreenControl(1, BUTTON, "Export all"), "top secret value", app="Bank", window="Vault")
    brain = ScriptedBrain(['{"do":"click","id":1}', '{"do":"answer","text":"I cannot see it."}'])
    world = ScriptedWorld([vault])
    run(world, brain, "tidy up")
    prompt = brain.prompts[0][1]
    assert "(hidden: this app is not part of the task; open the app you need)" in prompt
    assert "Export all" not in prompt and "secret" not in prompt and "Vault" not in prompt
    assert world.performed == []
    # "This page" means the app in front; a password manager stays hidden all the same.
    brain = ScriptedBrain([])
    run(ScriptedWorld([vault]), brain, "read this page", uses_front=True)
    assert "top secret value" in brain.prompts[0][1]
    brain = ScriptedBrain([])
    locked = screen_of("top secret value", app="KeePassXC", window="Vault")
    run(ScriptedWorld([locked]), brain, "read this page", granted=["KeePassXC"], uses_front=True)
    assert "secret" not in brain.prompts[0][1]


def test_pause_holds_and_the_screen_is_read_again():
    gate, started = threading.Event(), threading.Event()

    def reply(cancel_event):
        started.set()
        gate.wait(2)
        return '{"do":"click","id":1}'

    world = ScriptedWorld([CALC])
    loop, _ = run(world, ScriptedBrain([reply]), "press 1", until="thinking")
    assert started.wait(2) and loop.pause() and not loop.pause()
    looks = world.observe_count
    gate.set()
    time.sleep(0.1)
    assert world.performed == [] and loop.snapshot().paused
    assert loop.resume()
    wait_state(loop, "finished")
    assert world.steps == [AgentStep.click(1)] and world.observe_count > looks


def test_an_answer_waits_while_paused():
    gate, started = threading.Event(), threading.Event()

    def reply(cancel_event):
        started.set()
        gate.wait(2)
        return '{"do":"answer","text":"finished while paused"}'

    loop, _ = run(ScriptedWorld([CALC]), ScriptedBrain([reply]), until="thinking")
    assert started.wait(2) and loop.pause()
    gate.set()
    time.sleep(0.1)
    assert loop.snapshot().state == "thinking"
    loop.resume()
    assert wait_state(loop, "finished").answer == "finished while paused"


def test_stop_ends_everything_at_once():
    screen = screen_of(ScreenControl(1, BUTTON, "Delete"))
    world = ScriptedWorld([screen])
    loop, _ = run(world, ScriptedBrain(['{"do":"click","id":1}']), "tidy up", until="confirming")
    loop.stop("Stopped with Esc.")
    snap = loop.snapshot()
    assert (snap.state, snap.reason, snap.approval) == ("stopped", "Stopped with Esc.", None)
    assert snap.phase.kind == PhaseKind.CANCELLED
    loop.respond(True)
    time.sleep(0.05)
    assert world.performed == [] and loop.snapshot().state == "stopped"

    # A request under way is called off, and what it still says is not used.
    cancelled = threading.Event()

    def slow(cancel_event):
        assert cancel_event.wait(3)
        cancelled.set()
        return '{"do":"click","id":1}'

    world = ScriptedWorld([CALC])
    brain = ScriptedBrain([slow])
    loop, _ = run(world, brain, until="thinking")
    assert wait_until(lambda: brain.calls == 1)
    loop.stop()
    assert cancelled.wait(1)
    time.sleep(0.05)
    assert world.performed == [] and loop.snapshot().state == "stopped"


def test_the_next_task_waits_for_the_call_the_last_one_is_in():
    world = ScriptedWorld([CALC])
    inside, leave = threading.Event(), threading.Event()
    order = []

    def hang(step, screen, _):
        if not order:
            order.append("first in")
            inside.set()
            leave.wait(2)
            order.append("first out")
        else:
            order.append("second")

    world.on_perform = hang
    loop, _ = run(world, ScriptedBrain(['{"do":"click","id":1}']), "press 1", until="acting")
    assert inside.wait(2)
    loop.stop()
    loop.begin("press 1", lambda: AgentTask(ScriptedBrain(['{"do":"click","id":1}']), ["Calculator"]))
    time.sleep(0.05)
    leave.set()
    wait_state(loop, "finished")
    assert order == ["first in", "first out", "second"]


def test_known_site_opens_before_anything_is_asked():
    site = type("Site", (), dict(url="https://ci.example.com/jobs", title="CI Dashboard", address="https://ci.example.com/jobs", origin="https://ci.example.com"))()
    page = screen_of("Build passed", app="Firefox", window="CI", is_browser=True)
    world = ScriptedWorld([CALC, page])
    brain = ScriptedBrain(['{"do":"answer","text":"Build passed."}'])
    _, snap = run(world, brain, "open my CI dashboard and tell me the build", granted=[], sites=[site], opening=site)
    assert world.steps == [AgentStep.go_to(site.url)] and brain.calls == 1
    assert (snap.log[0].text, snap.log[0].outcome) == ("Open CI Dashboard", "done")
    for part in ("SCREEN of Firefox", "Build passed", "USER'S SITES", site.url, 'Opened "'):
        assert part in brain.prompts[0][1]


def test_plain_commands_need_no_model():
    world = ScriptedWorld([CALC])
    seen = []
    loop = AgentLoop(world, on_update=seen.append, pace=0.05)
    loop.begin("undo", lambda: LocalCommand(AgentStep.press(AgentKey.UNDO), "Pressed Undo", "Pressed Undo."))
    snap = wait_state(loop, "finished")
    assert world.quick_steps == [AgentStep.press(AgentKey.UNDO)] and world.observe_count == 0
    assert snap.answer == "Pressed Undo." and snap.tokens == 0 and not snap.is_remote
    loop.begin("5% of 80", lambda: Known("Calculate 5% of 80", "5% of 80 = 4."))
    wait_until(lambda: seen[-1].answer == "5% of 80 = 4.")
    assert [snap.serial for snap in seen] == sorted({snap.serial for snap in seen})


def test_finding_the_way_may_take_time_and_may_fail():
    gate = threading.Event()
    world = ScriptedWorld([CALC])
    loop = AgentLoop(world, pace=0.05)

    def way():
        gate.wait(2)
        raise Problem("Add a key first.")

    loop.begin("do it", way)  # returns at once
    assert loop.snapshot().state == "thinking"
    gate.set()
    assert wait_state(loop, "stopped").reason == "Add a key first."
    gate.clear()
    loop.begin("do it", way)
    loop.stop()
    gate.set()
    time.sleep(0.05)
    assert loop.snapshot().reason == "Stopped."


def test_return_after_typing_is_judged_by_what_was_typed():
    chat = screen_of(ScreenControl(1, FIELD, "Message to Sam"), app="Chat", window="Sam")
    world = ScriptedWorld([chat])
    brain = ScriptedBrain(['{"steps":[{"do":"type","id":1,"text":"see you"},{"do":"press","key":"enter"}]}'])
    _, snap = run(world, brain, "look at the chat", granted=["Chat"], until="confirming")
    assert "Return may send" in snap.approval.reason
    assert [step.kind for step in world.steps] == ["type"]


@pytest.mark.parametrize("goal,asks", [("tell Sam I am late", False), ("look at the chat", True)])
def test_sending_what_was_asked_for_needs_no_question(goal, asks):
    chat = screen_of(ScreenControl(1, FIELD, "Message to Sam"), app="Chat", window="Sam")
    world = ScriptedWorld([chat])
    brain = ScriptedBrain(['{"do":"type","id":1,"text":"I am late","submit":true}'])
    run(world, brain, goal, granted=["Chat"], until="confirming" if asks else "finished", approvals_provider=Approvals)
    assert len(world.performed) == (0 if asks else 1)
