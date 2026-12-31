from dataclasses import replace

from windwake_desktop.core.policy import (
    COMPOSED,
    NOT_ASKED,
    AgentPolicy,
    Approvals,
    apps_named,
    comes_from_goal,
    is_blocked,
    is_blocked_executable,
    is_private,
    is_risky,
    resolve_app,
    words,
)
from windwake_desktop.core.sites import KnownSite
from windwake_desktop.core.task_phase import ActivitySource, ApprovalDetails, PhaseKind, TaskPhase, classify_stopped
from windwake_desktop.core.types import AgentKey, AgentStep, ControlKind, ScreenControl, ScreenState

CALC = ScreenState(
    app="Calculator",
    window="Calculator",
    lines=(
        ScreenControl(1, ControlKind.BUTTON, "1"),
        ScreenControl(2, ControlKind.BUTTON, "Delete"),
        ScreenControl(3, ControlKind.BUTTON, "Send"),
        ScreenControl(4, ControlKind.BUTTON, "Buy now"),
        ScreenControl(5, ControlKind.FIELD, "Search", value="cats"),
        ScreenControl(6, ControlKind.FIELD, "Password", is_secure=True),
        ScreenControl(7, ControlKind.BUTTON, ""),
        ScreenControl(8, ControlKind.LINK, "A very long documentation link title that opens a page"),
    ),
)


def test_blocked_apps_and_executables():
    for name in ("Terminal", "Command Prompt", "PowerShell", "1Password", "System Settings", "Windwake", "KeePassXC"):
        assert is_blocked(name), name
    assert is_blocked("cmd.exe")
    assert not is_blocked("Firefox")
    assert not is_blocked("Calculator")
    assert not is_blocked("Files")
    assert is_blocked_executable("C:\\Windows\\System32\\cmd.exe")
    assert is_blocked_executable("/usr/bin/gnome-terminal-server")
    for name in ("ptyxis", "foot", "gnome-terminal-", "wt.exe", "mmc.exe", "wsl.exe", "Bitwarden (Beta)", "kwalletd6"):
        assert is_blocked_executable(name), name
    for name in ("msedge.exe", "football", "gnome-text-edit", "consolation"):
        assert not is_blocked_executable(name), name


def test_words_risky_and_goal_words():
    assert words("Hello, World! 42") == ["hello", "world", "42"]
    assert is_risky("Send message")
    assert is_risky("Sign in")
    assert not is_risky("Cancel")
    assert comes_from_goal("weather in Paris", "find the weather in Paris")
    assert not comes_from_goal("my password", "find the weather")


def test_private_hosts():
    for host in ("localhost", "printer.local", "10.1.2.3", "127.0.0.1", "192.168.1.4", "172.20.1.2", "intranet", "::1"):
        assert is_private(host), host
    for host in ("example.com", "8.8.8.8", "172.32.0.1"):
        assert not is_private(host), host


def test_app_resolution_and_safe_names():
    installed = ["Firefox", "Google Chrome", "Files", "Calculator"]
    assert resolve_app("chrome", installed) == "Google Chrome"
    assert resolve_app("Google Chrome", installed) == "Google Chrome"
    assert resolve_app("terminal", installed + ["Terminal"]) is None
    assert resolve_app("Firefox; rm -rf /", installed) is None
    assert resolve_app("--help", installed) is None
    assert resolve_app("not installed", installed) is None
    assert resolve_app("calcuator", installed) is None
    assert set(apps_named("open Calculator and check Files", installed)) == {"Calculator", "Files"}
    assert apps_named("open Windwake and Terminal", ["Windwake", "Terminal"]) == []
    assert resolve_app("vs code", ["Visual Studio Code"]) == "Visual Studio Code"


def test_url_rules():
    known = [KnownSite("https://ci.example.com/team/jobs", "CI jobs", 5), KnownSite("http://home.lan/dash", "Home", 3)]
    screen = ScreenState(app="Firefox", window="", is_browser=True, lines=())

    def judge(url, goal):
        return AgentPolicy.judge(AgentStep.go_to(url), screen, goal, {"Firefox"}, known)

    def decide(url, goal="work"):
        return AgentPolicy.decide(AgentStep.go_to(url), screen, goal, {"Firefox"}, known)[0]

    assert judge("https://example.com/docs", "open https://example.com/docs")[0] == "allow"
    assert judge("https://example.com/docs", "find docs") == ("confirm", "You did not name this address in your request.")
    assert judge("http://example.com/", "open example.com")[0] == "refuse"
    assert judge("http://printer.local/status", "open printer.local")[0] == "allow"
    # The user's own pages, and plain addresses on the same site.
    assert judge("https://ci.example.com/team/jobs", "work")[0] == "allow"
    assert judge("https://ci.example.com/other", "work")[0] == "allow"
    assert judge("https://ci.example.com/other?token=1", "work")[0] == "confirm"
    # By default a plain address is just opened. One that could carry text away, or act, is not, and nobody is asked.
    assert decide("https://example.com/docs") == "allow"
    assert decide("https://ci.example.com/other?token=1") == "refuse"
    assert decide("https://ci.example.com/logout") == "refuse"
    for bad in ("file:///etc/passwd", "https://user:pw@example.com/", "https://[bad"):
        assert decide(bad, "open") == "refuse"


def test_off_limits_and_impossible_steps():
    granted = {"Calculator"}

    def verdict(step, goal="x", screen=CALC, granted=granted):
        return AgentPolicy.decide(step, screen, goal, granted)[0]

    assert verdict(AgentStep.open("Terminal"), "open terminal") == "refuse"
    assert verdict(AgentStep.click(6), "click password") == "refuse"
    assert verdict(AgentStep.type_into(6, "secret"), "type secret") == "refuse"
    assert "(password, off limits)" in CALC.rendered
    assert verdict(AgentStep.type_into(5, "a\nb"), "a") == "refuse"
    assert verdict(AgentStep.type_into(1, "x")) == "refuse"
    assert verdict(AgentStep.click(99)) == "refuse"
    bash = ScreenState(app="Terminal", window="", lines=CALC.lines)
    assert verdict(AgentStep.press(AgentKey.TAB), screen=bash, granted={"Terminal"}) == "refuse"
    # An app that is not part of the task is not shown to the model, so it cannot act in it either.
    assert verdict(AgentStep.click(1), "do it", granted=set()) == "refuse"
    assert verdict(AgentStep.wait(), granted=set()) == "allow"


def test_everyday_questions_are_off_until_wanted():
    every = Approvals.all()

    def reason(step, goal="x", granted=("Calculator",), approvals=every):
        kind, why = AgentPolicy.decide(step, CALC, goal, set(granted), approvals=approvals)
        assert kind in ("allow", "confirm")
        return why if kind == "confirm" else None

    cases = {
        AgentStep.click(7): "This control has no name.",
        AgentStep.click(3): "This may be hard to undo.",
        AgentStep.press(AgentKey.ENTER): "Return may submit or send something.",
        AgentStep.press(AgentKey.CLOSE_TAB): "This closes a tab.",
        AgentStep.type_into(5, "other", submit=True): "Return may send this text.",
    }
    for step, why in cases.items():
        assert reason(step) == why
        assert reason(step, "send it", approvals=Approvals()) is None
    assert reason(AgentStep.click(1), granted=()) == "First action in Calculator."
    # A long link is a title: it only opens a page. A search the user asked for is what they asked for.
    assert reason(AgentStep.click(8)) is None
    assert reason(AgentStep.type_into(5, "cats", submit=True), "look for cats") is None


def test_paying_always_asks_and_the_rest_only_when_nobody_wanted_it():
    def reason(control_id, goal):
        return AgentPolicy.decide(AgentStep.click(control_id), CALC, goal, {"Calculator"})[1]

    for goal in ("press 1", "click buy now", "buy it, do not ask me"):
        assert reason(4, goal) == "This may spend money."
    assert reason(2, "press 1") == NOT_ASKED and reason(3, "press 1") == NOT_ASKED
    assert reason(2, "delete it") == "" and reason(3, "tell Sam I am late") == ""
    assert reason(2, "don't delete it") == NOT_ASKED
    assert reason(3, "tell me what is on this page") == NOT_ASKED
    off = Approvals(everyday=False, serious=False)
    assert AgentPolicy.decide(AgentStep.click(4), CALC, "x", {"Calculator"}, approvals=off)[0] == "allow"


def test_what_a_request_wants():
    for goal in ("send it", "wish her luck", "let Sam know I am late", "reply that I agree", "write to Lee", "say hi to Sam"):
        assert AgentPolicy.wants_to_send(goal), goal
    for goal in ("tell me the price", "open the blog post", "do not send it", "say what is next to the button", "how to say no"):
        assert not AgentPolicy.wants_to_send(goal), goal


PAGE = ScreenState(
    app="Firefox",
    window="Example",
    is_browser=True,
    lines=(
        ScreenControl(1, ControlKind.FIELD, "Search products"),
        ScreenControl(2, ControlKind.FIELD, "Your phone"),
        ScreenControl(3, ControlKind.AREA, "Message", value="hello"),
        ScreenControl(4, ControlKind.BUTTON, "Send"),
        "Order AB12CD34EF56GH78",
    ),
)


def test_typing_asks_only_when_something_private_or_unwanted_would_go():
    def reason(control_id, text, goal="read this page", submit=False):
        kind, why = AgentPolicy.decide(AgentStep.type_into(control_id, text, submit), PAGE, goal, {"Firefox"})
        assert kind == ("confirm" if why else "allow")
        return why

    # Words the model came up with may go into a search and into one line of a form.
    assert reason(1, "blue lamp for a desk", submit=True) == ""
    assert reason(2, "VNS") == ""
    # What belongs to the user and was not said may not.
    assert "a long number" in reason(2, "0170 1234 5678")
    assert reason(2, "0170 1234 5678", "my phone is 0170 1234 5678") == ""
    assert "an email address" in reason(1, "sam@example.com", submit=True)
    assert "a long code" in reason(1, "ZX98YW76VU54TS32", submit=True)
    assert reason(1, "AB12CD34EF56GH78", submit=True) == ""  # it stands on the page already
    assert "not from your request" in reason(3, "Some words of its own")
    assert "Return may send" in reason(3, "Some words of its own", submit=True)
    assert reason(3, "I am late", "tell Sam I am late", submit=True) == ""
    long = "Dear Sam, unfortunately the train has been delayed again this morning"
    assert reason(3, long, "tell Sam I am late", submit=True) == COMPOSED


def test_return_asks_only_where_a_message_waits():
    def reason(goal, focused):
        lines = tuple(
            replace(line, is_focused=line.id == focused) if isinstance(line, ScreenControl) else line for line in PAGE.lines
        )
        return AgentPolicy.serious_reason(AgentStep.press(AgentKey.ENTER), replace(PAGE, lines=lines), goal)

    assert "Return may send" in reason("read the page", None)
    assert reason("send the message", None) is None
    assert reason("read the page", 1) is None
    assert "Return may send" in reason("read the page", 3)
    assert reason("read the page", 4) == NOT_ASKED


def test_task_phase_mapping_and_approval_parse():
    phase = TaskPhase.needs_approval(ApprovalDetails.parse('Click “Send”', "This may be hard to undo."))
    assert phase.kind == PhaseKind.NEEDS_APPROVAL
    assert phase.badge_text == "Needs approval"
    assert phase.approval.action == "Click control"
    assert phase.approval.destination == "Send"
    assert phase.approval.reason == "This may be hard to undo."
    assert phase.source == ActivitySource.WAITING_FOR_USER
    details = ApprovalDetails.parse('Type “hello” in “Search” and press Return', "Return may send.")
    assert details.action == "Type and press Return"
    assert details.destination == "Search"
    assert details.payload == "hello"
    go = ApprovalDetails.parse("Go to https://example.com/path", "You did not name this address.")
    assert go.action == "Open web address" and go.destination == "example.com"
    unknown = ApprovalDetails.parse("Something odd", "because")
    assert unknown.action == "Something odd"
    assert classify_stopped("Stopped with Esc.").kind == PhaseKind.CANCELLED
    assert classify_stopped("Stopped.").kind == PhaseKind.CANCELLED
    assert classify_stopped("The provider rejected the key.").kind == PhaseKind.FAILED
    # Only a provider on the internet is called remote, and only while it is asked.
    assert TaskPhase.preparing(is_remote=True).source == ActivitySource.REMOTE_REQUEST
    assert TaskPhase.preparing().source == TaskPhase.acting().source == ActivitySource.LOCAL_PROCESSING
