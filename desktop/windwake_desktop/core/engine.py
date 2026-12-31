"""The task loop: look, decide, check, act.

One reply of the model may hold several steps and how the task ends (`plan.py`), and the first of them runs
while the rest still comes in. Every step is checked by `policy.py` right before it runs and against the
screen there is then (`ahead.py`). The loop has a thread of its own; the interface gets unchangeable
snapshots and answers through `respond` and `answer`. Nothing here polls: waiting is done on one condition
that Stop, Pause and every answer wake.
"""

from __future__ import annotations

import threading
import time
import uuid
from collections import deque
from dataclasses import dataclass, field, replace
from typing import Any, Callable, Iterable, Optional, Sequence, Union
from urllib.parse import urlsplit

from .ahead import Drop, is_reached, resolve, wants_answer
from .local_commands import LocalCommand
from .plan import AgentPrompt, Finish, Plan, ReplyStream, StepFormatProblem
from .policy import AgentPolicy, Approvals, is_blocked, is_risky
from .sites import subject_of
from .task_phase import ApprovalDetails, TaskPhase, classify_stopped
from .types import AgentKey, AgentStep, Cancel, ControlKind, Problem, ScreenState, Uncertain

clean = ScreenState.clean

NOWHERE = ScreenState(app="Desktop", window="")
_QUIET_KEYS = frozenset({AgentKey.TAB, AgentKey.UP, AgentKey.DOWN, AgentKey.LEFT, AgentKey.RIGHT, AgentKey.ESCAPE})
_LOADING_KEYS = frozenset({AgentKey.RELOAD, AgentKey.BACK, AgentKey.FORWARD})


class _Stopped(Exception):
    """The task was stopped or replaced; its thread ends without a word."""


# --- What the interface sees ------------------------------------------------------------------------


@dataclass(frozen=True)
class LogEntry:
    id: int
    text: str
    outcome: str = "running"  # running | done | failed | declined
    detail: str = ""


@dataclass(frozen=True)
class ApprovalRequest:
    id: int
    summary: str
    reason: str
    details: ApprovalDetails


@dataclass(frozen=True)
class TaskSnapshot:
    state: str = "idle"  # idle | thinking | acting | confirming | asking | finished | stopped
    goal: str = ""
    log: tuple[LogEntry, ...] = ()
    tokens: int = 0
    paused: bool = False
    pause_reason: str = ""
    approval: Optional[ApprovalRequest] = None
    question: Optional[str] = None
    answer: str = ""
    reason: str = ""
    active_task_id: str = ""
    max_steps: int = 30
    is_remote: bool = False  # the task text and the screen go to a provider on the internet
    privacy: str = ""  # who gets to see what, in words
    serial: int = 0  # callbacks may cross on their way to the interface; the highest number is the latest

    ACTIVE_STATES = ("thinking", "acting", "confirming", "asking")

    @property
    def is_active(self) -> bool:
        return self.state in self.ACTIVE_STATES

    @property
    def can_pause(self) -> bool:
        return not self.paused and self.state in ("thinking", "acting")

    @property
    def can_resume(self) -> bool:
        return self.paused and self.is_active

    @property
    def phase(self) -> TaskPhase:
        if self.state == "thinking" or self.state == "confirming" and self.approval is None:
            return TaskPhase.preparing(self.is_remote)
        if self.state == "acting":
            last = self.log[-1].text if self.log else "Working"
            return TaskPhase.acting(target=self._target(), detail=last)
        if self.state == "confirming" and self.approval is not None:
            return TaskPhase.needs_approval(self.approval.details)
        if self.state == "asking":
            return TaskPhase.needs_input(self.question or "")
        if self.state == "finished":
            return TaskPhase.completed(self.answer)
        if self.state == "stopped":
            return classify_stopped(self.reason)
        return TaskPhase.idle()

    def _target(self) -> Optional[str]:
        for entry in reversed(self.log):
            if entry.text.startswith("Open "):
                return entry.text[5:].strip() or None
            if entry.text.startswith("Go to "):
                return urlsplit(entry.text[6:]).hostname
        return None


@dataclass(frozen=True)
class AgentTask:
    """A request that needs a model, and what it may start with."""

    brain: Any
    granted: Sequence[str] = ()
    sites: Sequence[Any] = ()
    opening: Optional[Any] = None  # a page of the user's own that the request names
    uses_front: bool = False  # it may read the app in front although the request does not name it
    privacy: str = ""


@dataclass(frozen=True)
class Known:
    """Something that is known already, such as a sum."""

    label: str
    answer: str


Way = Union[AgentTask, LocalCommand, Known]


# --- One reply ----------------------------------------------------------------------------------------


class _Reply:
    """The steps of one reply, handed over as soon as each may run."""

    def __init__(self, pieces: Iterable[Any], shown: ScreenState, count: Callable[[int], None]) -> None:
        self.shown = shown
        self.plan: Optional[Plan] = None
        self._pieces = iter(pieces)
        self._count = count
        self._stream = ReplyStream()
        self._early: deque[AgentStep] = deque()
        self._parsed: list[AgentStep] = []
        self._splits = True
        self.taken = 0

    def next(self, may_start: Callable[[AgentStep], bool]) -> Optional[AgentStep]:
        """The next step; nil when there is no more. Raises StepFormatProblem when the reply is none."""
        while self.plan is None:
            if self._early and may_start(self._early[0]):
                self.taken += 1
                return self._early.popleft()
            piece = next(self._pieces, None)
            if piece is None:
                self.plan = AgentPrompt.parse(self._stream.text)
            elif isinstance(piece, int):
                self._count(piece)
            else:
                self._split(piece)
        if self.taken >= len(self.plan.steps):
            return None
        self.taken += 1
        return self.plan.steps[self.taken - 1]

    def _split(self, piece: str) -> None:
        for raw in self._stream.feed(piece):
            if not self._splits:
                return
            try:
                step = AgentPrompt.step(raw)
            except StepFormatProblem:
                step = None
            # Same rule as for the whole reply, so that both come to the same steps.
            if step is None or not AgentPrompt.may_follow(self._parsed, step):
                self._splits = False
                return
            self._parsed.append(step)
            self._early.append(step)

    def peek(self) -> Optional[AgentStep]:
        """The next step, as far as it is known already."""
        if self.plan is None:
            return self._early[0] if self._early else None
        return self.plan.steps[self.taken] if self.taken < len(self.plan.steps) else None

    @property
    def finish(self) -> Optional[Finish]:
        """How the task ends, once all steps have been taken."""
        return self.plan.finish if self.plan is not None and self.taken >= len(self.plan.steps) else None

    @property
    def left(self) -> int:
        return len(self.plan.steps) - self.taken if self.plan is not None else len(self._early)

    def close(self) -> None:
        close = getattr(self._pieces, "close", None)
        if close is not None:
            close()


@dataclass
class _Job:
    """One task from its start to its end. Only its own thread touches it."""

    run: int
    goal: str  # with the user's answers, as the model reads it
    words: str  # only what the user said, as the rules read it
    grant: set[str]
    brain: Any
    sites: Sequence[Any]
    cancel: Cancel
    screen: ScreenState = NOWHERE
    reply: Optional[_Reply] = None
    start_screen: ScreenState = NOWHERE  # before the first step of this reply
    history: deque[str] = field(default_factory=lambda: deque(maxlen=20))
    notes: deque[str] = field(default_factory=lambda: deque(maxlen=12))
    failures: int = 0
    attempts: dict[str, int] = field(default_factory=dict)
    unsure: set[str] = field(default_factory=set)
    seen: set[int] = field(default_factory=set)
    typed: Optional[tuple[AgentStep, ScreenState]] = None
    pages: int = 0  # how many pages this reply has already come through
    did_change: bool = True

    @property
    def visible(self) -> ScreenState:
        """What the model and the rules may see of the screen."""
        if self.screen.app in self.grant and not is_blocked(self.screen.app):
            return self.screen
        return ScreenState(
            app=self.screen.app,
            window="",
            is_browser=self.screen.is_browser,
            lines=("(hidden: this app is not part of the task; open the app you need)",),
        )


# --- The loop -------------------------------------------------------------------------------------------


class AgentLoop:
    MAX_STEPS = 30
    MAX_FAILURES = 4
    ANSWER_TIME = 180.0  # seconds; after that a question for permission counts as no

    def __init__(
        self,
        world: Any,
        on_update: Optional[Callable[[TaskSnapshot], None]] = None,
        approvals_provider: Optional[Callable[[], Approvals]] = None,
        max_steps: Optional[int] = None,
        max_failures: Optional[int] = None,
        pace: float = 1.0,
        answer_time: Optional[float] = None,
    ) -> None:
        self.world = world
        self.max_steps = max_steps or self.MAX_STEPS
        self.max_failures = max_failures or self.MAX_FAILURES
        self.approvals_provider = approvals_provider or Approvals
        self.answer_time = answer_time or self.ANSWER_TIME
        self._pace = pace  # tests make the waits for a screen shorter
        self._on_update = on_update
        self._cond = threading.Condition(threading.RLock())
        # A stopped task may still be inside a call into the system. The next one waits for that.
        self._world_lock = threading.Lock()
        self._run = 0
        self._next_request = 1
        self._cancel = Cancel()
        self._snap = TaskSnapshot(max_steps=self.max_steps)
        self._verdict: Optional[bool] = None
        self._reply_text: Optional[str] = None

    # State ----------------------------------------------------------------------------------------------
    def snapshot(self) -> TaskSnapshot:
        with self._cond:
            return self._snap

    @property
    def is_active(self) -> bool:
        return self.snapshot().is_active

    def _set(self, run: Optional[int] = None, **changes: Any) -> None:
        """Changes the snapshot, wakes whoever waits, and tells the interface."""
        with self._cond:
            if run is not None and run != self._run:
                raise _Stopped()
            snap = self._snap = replace(self._snap, **changes, serial=self._snap.serial + 1)
            self._cond.notify_all()
        if self._on_update is not None:
            self._on_update(snap)

    def _begin(self, **changes: Any) -> tuple[int, Cancel]:
        with self._cond:
            self._run += 1
            self._cancel.set()
            self._cancel = Cancel()
            self._verdict = self._reply_text = None
            fresh = vars(TaskSnapshot(max_steps=self.max_steps, active_task_id=str(uuid.uuid4()))).copy()
            del fresh["serial"]
            self._set(**{**fresh, **changes})
            return self._run, self._cancel

    # What the interface does ------------------------------------------------------------------------------
    def begin(self, goal: str, way: Callable[[], Way]) -> None:
        """Begins a task. `way` finds out how it is to be done; it runs on the task's thread, so it may read files."""
        run, cancel = self._begin(state="thinking", goal=goal)

        def work() -> None:
            found = way()
            with self._cond:
                if run != self._run:
                    raise _Stopped()
            if isinstance(found, Known):
                self._set(run, log=(LogEntry(0, found.label, "done"),), state="finished", answer=found.answer)
            elif isinstance(found, LocalCommand):
                self._do_command(_Job(run, goal, goal, set(), None, (), cancel), found)
            else:
                self._set(run, is_remote=getattr(found.brain, "is_remote", True), privacy=found.privacy)
                job = _Job(run, goal, goal, set(found.granted), found.brain, list(found.sites), cancel)
                self._work(job, found.opening, found.uses_front)

        threading.Thread(target=self._guarded, args=(run, work), name="windwake-agent", daemon=True).start()

    def _do_command(self, job: _Job, command: LocalCommand) -> None:
        """One step the user named clearly. It needs no model, and `said` is only said when it worked."""
        self._set(job.run, state="acting", log=(LogEntry(0, command.label),))
        self._world(job, lambda: self._begin_world(job))
        if command.step.kind == "press":
            self._world(job, lambda: self.world.quick(command.step))
        else:
            self._perform(job, command.step, NOWHERE)
        self._close_log(job.run, "done")
        self._set(job.run, state="finished", answer=command.said)

    def clear(self) -> None:
        self._begin(active_task_id="")

    def stop(self, reason: str = "Stopped.") -> None:
        with self._cond:
            if not self._snap.is_active:
                return
            self._run += 1
            self._cancel.set()  # ends a request that is under way
            log = self._snap.log
            if log and log[-1].outcome == "running":
                log = (*log[:-1], replace(log[-1], outcome="failed", detail="Stopped"))
            self._set(
                state="stopped", reason=reason, log=log, paused=False, pause_reason="", approval=None, question=None
            )

    def pause(self, reason: str = "Paused by the user.") -> bool:
        with self._cond:
            if not self._snap.can_pause:
                return False
            self._set(paused=True, pause_reason=reason)
        return True

    def resume(self) -> bool:
        with self._cond:
            if not self._snap.can_resume:
                return False
            self._set(paused=False, pause_reason="")
        return True

    def respond(self, approved: bool) -> None:
        with self._cond:
            if self._snap.approval is None:
                return
            self._verdict = bool(approved)
            self._set(state="thinking", approval=None)

    def answer(self, text: str) -> None:
        with self._cond:
            if self._snap.question is None:
                return
            self._reply_text = text
            self._set(state="thinking", question=None)

    # The thread -------------------------------------------------------------------------------------------
    def _guarded(self, run: int, work: Callable[[], None]) -> None:
        try:
            work()
        except _Stopped:
            pass
        except Problem as problem:
            self._fail(run, str(problem))
        except Exception as exc:  # never take the app down, and never say more than what kind it was
            self._fail(run, f"Something went wrong inside Windwake ({type(exc).__name__}), so the task was stopped.")

    def _fail(self, run: int, reason: str) -> None:
        try:
            self._close_log(run, "failed", reason)
            self._set(run, state="stopped", reason=reason, paused=False, pause_reason="", approval=None, question=None)
        except _Stopped:
            pass

    def _checkpoint(self, job: _Job) -> bool:
        """Holds while paused and ends a stopped task. True when it held, so the screen may be another."""
        with self._cond:
            held = False
            while job.run == self._run and self._snap.paused:
                held = True
                self._cond.wait()
            if job.run != self._run:
                raise _Stopped()
            return held

    def _nap(self, job: _Job, seconds: float) -> None:
        with self._cond:
            self._cond.wait_for(lambda: job.run != self._run or self._snap.paused, timeout=seconds * self._pace)
        self._checkpoint(job)

    def _world(self, job: _Job, call: Callable[[], Any]) -> Any:
        with self._world_lock:
            self._checkpoint(job)
            result = call()
        with self._cond:
            if job.run != self._run:
                raise _Stopped()
        return result

    def _begin_world(self, job: _Job) -> None:
        """Forgets the window of the last task and says how this one is called off."""
        begin = getattr(self.world, "begin", None)
        if begin is not None:
            begin(job.cancel)

    def _open_log(self, run: int, text: str, outcome: str = "running") -> None:
        with self._cond:
            log = self._snap.log
            self._set(run, log=(*log, LogEntry(len(log), text, outcome)))

    def _close_log(self, run: int, outcome: str, detail: str = "") -> None:
        with self._cond:
            log = self._snap.log
            if log and log[-1].outcome == "running":
                self._set(run, log=(*log[:-1], replace(log[-1], outcome=outcome, detail=detail)))

    # Questions to the user ------------------------------------------------------------------------------------
    def _confirm(self, job: _Job, summary: str, reason: str) -> bool:
        """The user's yes. No answer in time counts as no, so that no task waits forever."""
        with self._cond:
            self._verdict = None
            request = ApprovalRequest(self._next_request, summary, reason, ApprovalDetails.parse(summary, reason))
            self._next_request += 1
            self._set(job.run, state="confirming", approval=request)
            self._cond.wait_for(lambda: job.run != self._run or self._verdict is not None, timeout=self.answer_time)
            if job.run != self._run:
                raise _Stopped()
            if self._verdict:
                return True
            said_no = self._verdict is False
            self._set(job.run, state="thinking", approval=None)
        self._open_log(job.run, summary, "declined")
        who = "The user declined" if said_no else "The user was not there to allow it, so it was not done"
        job.history.append(f"{who}: {summary}")
        self._failed(job, "Stopped after several declined steps.")
        return False

    def _ask(self, job: _Job, question: str) -> None:
        with self._cond:
            self._reply_text = None
            self._set(job.run, state="asking", question=question)
            self._cond.wait_for(lambda: job.run != self._run or self._reply_text is not None, timeout=self.answer_time)
            if job.run != self._run:
                raise _Stopped()
            reply = self._reply_text
        if reply is None:
            raise Problem(f"Stopped, because this was not answered: {question}")
        job.history.append("You asked: " + question)
        job.words += "\n" + reply
        job.goal += f'\nUser\'s answer to "{clean(question, 200)}": {reply}'

    def _failed(self, job: _Job, reason: str) -> None:
        job.failures += 1
        if job.failures >= self.max_failures:
            raise Problem(reason)

    # The work ---------------------------------------------------------------------------------------------------
    def _work(self, job: _Job, opening: Optional[Any], uses_front: bool) -> None:
        prepare = getattr(job.brain, "prepare", None)
        if prepare is not None:  # the connection is made while the screen is read
            threading.Thread(target=prepare, name="windwake-connect", daemon=True).start()
        self._world(job, lambda: self._begin_world(job))
        if opening is not None:
            self._open_site(job, opening)
        else:
            job.screen = self._world(job, self.world.observe)
            if uses_front and not is_blocked(job.screen.app):
                job.grant.add(job.screen.app)
        done = 0
        while True:
            step = self._next_step(job)
            if step is None:
                continue
            if step.kind == "answer":
                return self._set(job.run, state="finished", answer=step.text or "")
            if done >= self.max_steps:
                raise Problem(f"Stopped after {self.max_steps} steps without finishing.")
            if step.kind == "ask":
                self._drop_reply(job)
                self._ask(job, step.text or "")
                continue
            allowed = self._allowed(job, step)
            if allowed is not None and self._checkpoint(job):  # the user may have done something meanwhile
                allowed = self._still_meant(job, allowed)
            if allowed is None:
                self._drop_reply(job)
                continue
            done += 1
            self._act(job, allowed)

    def _open_site(self, job: _Job, site: Any) -> None:
        """A page of the user's own that the request names: opened while nothing has been asked yet."""
        step = AgentStep.go_to(site.url)
        self._set(job.run, state="acting")
        self._open_log(job.run, f"Open {clean(site.title, 60)}")
        try:
            self._perform(job, step, NOWHERE)
        except Problem as problem:
            self._close_log(job.run, "failed", str(problem))
            job.history.append(f"FAILED: opening {site.address}")
            job.screen = self._world(job, self.world.observe)
            return
        self._close_log(job.run, "done")
        self._settle(job, step, NOWHERE)
        if job.screen.is_browser and not is_blocked(job.screen.app):
            job.grant.add(job.screen.app)
        subject = subject_of(job.goal)
        called = clean(subject[0] if subject else site.title, 80)
        job.history.append(
            f'Opened "{called}". It is the page in SCREEN now, whatever name it shows there (speech may be misheard). '
            "This part is done: go on with the rest of GOAL on this page."
        )

    # The next step -----------------------------------------------------------------------------------------------
    def _next_step(self, job: _Job) -> Optional[AgentStep]:
        """The next step as it is to run on this screen. Nil when it has to be asked for again."""
        if self._checkpoint(job):
            job.screen = self._world(job, self.world.observe)  # the user may have done something meanwhile
        if job.reply is None:
            self._set(job.run, state="thinking")
            shown = job.visible
            prompt = AgentPrompt.user(job.goal, job.history, job.notes, shown, job.sites)
            job.reply = _Reply(self._pieces(job, prompt), shown, lambda used: self._add_tokens(job, used))
            job.start_screen, job.pages = shown, 0
        reply = job.reply
        try:
            step = reply.next(lambda step: self._may_start_early(job, step))
        except StepFormatProblem as problem:
            job.history.append(f"Invalid {'end of the reply' if reply.taken else 'step'}: {problem}")
            self._drop_reply(job)
            self._failed(job, str(problem))
            return None
        if self._checkpoint(job):
            job.screen = self._world(job, self.world.observe)
        if reply.plan is not None and reply.plan.note:
            job.notes.append("NOTE: " + reply.plan.note)
            reply.plan = replace(reply.plan, note=None)
        if step is None:
            job.reply = None
            finish = reply.finish
            if finish is not None and not wants_answer(job.words) and self._shows(job, finish):
                return AgentStep.answer(finish.say)
            return None
        if step.kind in ("answer", "ask", "wait", "open", "search", "url"):
            return step
        found = resolve(step, reply.shown, job.visible)
        if isinstance(found, AgentStep):
            return found
        reason = found if isinstance(found, Drop) else "it did not appear"
        more = f", and {reply.left} more after it" if reply.left else ""
        job.history.append(f"Not done: {step.summary(reply.shown)}{more}, because {reason}")
        self._drop_reply(job)
        if reply.taken == 1:  # a whole reply for nothing
            self._failed(job, f"{step.summary(reply.shown)} was not possible: {reason}.")
        return None

    def _shows(self, job: _Job, finish: Finish) -> bool:
        """Waits a moment for the screen to show that it worked."""
        end = time.monotonic() + 1.5 * self._pace
        while not is_reached(finish, job.start_screen, job.visible, job.words):
            if time.monotonic() > end:
                return False
            self._nap(job, 0.15)
            job.screen = self._world(job, self.world.observe)
        return True

    def _pieces(self, job: _Job, prompt: str) -> Iterable[Any]:
        """The reply as it comes in. Asking changes nothing on the computer, so a dropped line may be tried again."""
        for attempt in (0, 1):
            has_text = False
            try:
                for piece in job.brain.stream(AgentPrompt.SYSTEM, prompt, job.cancel):
                    has_text = has_text or isinstance(piece, str)
                    yield piece
                return
            except Problem as problem:
                if job.run != self._run:
                    raise _Stopped() from None
                if attempt or has_text or not getattr(problem, "may_pass", False):
                    raise
            self._nap(job, 0.4)

    def _drop_reply(self, job: _Job) -> None:
        if job.reply is not None:
            job.reply.close()
            job.reply = None

    def _add_tokens(self, job: _Job, used: int) -> None:
        with self._cond:
            self._set(job.run, tokens=self._snap.tokens + max(0, used))

    def _may_start_early(self, job: _Job, step: AgentStep) -> bool:
        """Whether a step may run although the rest of the reply is not known: only what nobody would ask about
        and what is easily taken back. Everything else, buttons included, waits for the whole reply."""
        if self.snapshot().paused:
            return False
        screen = job.visible
        found = step if step.goes_away else resolve(step, job.reply.shown if job.reply else screen, screen)
        if not isinstance(found, AgentStep) or found.kind == "type" and found.submit:
            return False
        control = screen.control(found.control_id)
        if found.kind == "click" and (
            control is None
            or is_risky(control.label)
            or not control.accepts_text and control.kind not in (ControlKind.TAB, ControlKind.LINK, ControlKind.ITEM)
        ):
            return False
        if found.kind == "press" and found.key not in _QUIET_KEYS or found.kind == "wait":
            return False
        return AgentPolicy.decide(found, screen, job.words, job.grant, job.sites, self.approvals_provider())[0] == "allow"

    # May it run? ---------------------------------------------------------------------------------------------------
    def _allowed(self, job: _Job, step: AgentStep) -> Optional[AgentStep]:
        """The step as it may run, by the rules and the user's yes where one is needed. No blind repetition."""
        screen = job.visible
        if step.kind == "wait":
            return step
        if step.kind == "open":
            wanted = step.app or ""
            app = None if is_blocked(wanted) else self.world.resolve_app(wanted)
            if app is None:
                reason = "is off limits to the agent" if is_blocked(wanted) else "is not installed"
                job.history.append(f"Refused: {clean(wanted, 60)} {reason}.")
                self._failed(job, f"“{clean(wanted, 60)}” {reason}.")
                return None
            step = AgentStep.open(app)
        summary = step.summary(screen)

        signature = f"{summary}|{hash(screen.rendered)}"
        tries = job.attempts.get(signature, 0)
        acts = step.kind == "click" or step.kind == "type" and step.submit or step.key == AgentKey.ENTER
        # Something that sends or deletes is not tried a second time because nothing was seen of it. When nobody
        # knows whether it worked, the user is asked (below).
        once = acts and (step.submit or step.key == AgentKey.ENTER or is_risky(summary))
        limit = 1 if once and summary not in job.unsure else 2
        if job.reply is not None and job.reply.taken == 1 and tries >= limit:
            job.history.append(f"Refused, already tried here without effect: {summary}")
            self._failed(job, f"The same step kept having no effect: {summary}")
            return None
        job.attempts[signature] = tries + 1

        # Return after typing sends what was typed.
        judged, judged_on = step, screen
        if step.key == AgentKey.ENTER and job.typed is not None and job.typed[1].app == screen.app:
            judged, judged_on = job.typed
        approvals = self.approvals_provider()
        verdict, reason = AgentPolicy.decide(judged, judged_on, job.words, job.grant, job.sites, approvals)
        if verdict == "refuse":
            job.history.append(f"Refused: {summary}. {reason}")
            self._failed(job, reason)
            return None
        if verdict == "allow" and summary in job.unsure and acts:
            verdict, reason = "confirm", "This may have worked already. Doing it again could do it twice."
        if verdict == "allow" and step.kind == "open" and approvals.everyday and step.app not in job.grant:
            verdict = "confirm"
            reason = f"Lets Windwake read {step.app} and act in it for this task. Its visible text goes to your AI provider."
        if verdict == "confirm":
            return self._still_meant(job, step) if self._confirm(job, summary, reason) else None
        return step

    def _still_meant(self, job: _Job, step: AgentStep) -> Optional[AgentStep]:
        """A yes is for what the user saw. They may have clicked or typed since, so the screen is read again."""
        if step.goes_away:
            return step
        shown = job.visible
        job.screen = self._world(job, self.world.observe)
        now = resolve(step, shown, job.visible)
        if isinstance(now, AgentStep):
            return now
        job.history.append(f"Not performed, because the screen changed while the user was busy: {step.summary(shown)}")
        return None

    # Acting ----------------------------------------------------------------------------------------------------------
    def _perform(self, job: _Job, step: AgentStep, screen: ScreenState) -> None:
        self._world(job, lambda: self.world.perform(step, screen))
        if step.kind == "open":  # starting is not being there
            self._until(job, lambda: self.world.bring_to_front(step.app), 12.0, f"{step.app} did not open.")

    def _until(self, job: _Job, holds: Callable[[], bool], limit: float, problem: str) -> None:
        end, gap = time.monotonic() + limit * self._pace, 0.05
        while not self._world(job, holds):
            if time.monotonic() > end:
                raise Problem(problem)
            self._nap(job, gap)
            gap = min(0.3, gap * 1.4)

    def _act(self, job: _Job, step: AgentStep) -> None:
        screen, before = job.visible, job.screen
        summary = step.summary(screen)
        if step.kind != "wait":
            job.typed = None
        self._set(job.run, state="acting")
        self._open_log(job.run, summary)
        try:
            if step.kind != "wait":
                self._perform(job, step, before)
        except _Stopped:
            raise
        except Problem as problem:
            self._did_fail(job, step, summary, problem)
            return
        except Exception as exc:
            self._did_fail(job, step, summary, Uncertain(f"{type(exc).__name__} while it ran."))
            return
        if step.kind == "open":
            job.grant.add(step.app or "")
        if step.kind == "type" and not step.submit:
            job.typed = (replace(step, submit=True), screen)
        # The next field of the same form needs no new look: the adapter checks that it is still the same one.
        following = job.reply.peek() if job.reply is not None else None
        if step.kind == "type" and not step.submit and following is not None and following.kind == "type" and following.control_id:
            self._close_log(job.run, "done")
            job.history.append(summary)
            return
        self._settle(job, step, before)
        if step.goes_away and (job.screen.is_browser or step.kind == "open") and not is_blocked(job.screen.app):
            job.grant.add(job.screen.app)
        self._close_log(job.run, "done")
        text = job.screen.rendered
        is_back = job.did_change and hash(text) in job.seen
        job.seen.add(hash(text))
        ending = "" if job.did_change or step.kind == "type" else " (the screen did not change)"
        if is_back:
            ending = " (back on a screen you already had: answer now with the closest you saw, or do something new)"
        job.history.append(summary + ending)
        if job.did_change:
            job.failures = 0
            if job.screen.window != before.window or job.screen.app != before.app:
                job.pages += 1
        self._check_plan(job, step)

    def _check_plan(self, job: _Job, step: AgentStep) -> None:
        """Planned steps go one page ahead at most, and not on when the step before them did nothing."""
        following = job.reply.peek() if job.reply is not None else None
        if following is None:
            return
        reason = ""
        if job.pages > 1:
            reason = "another page is on screen"
        elif not job.did_change and following.name is not None and self._should_change(job, step):
            reason = "the step before it changed nothing"
        if reason:
            job.history.append(f"Not done: {following.summary(job.reply.shown)}, because {reason}")
            self._drop_reply(job)

    def _did_fail(self, job: _Job, step: AgentStep, summary: str, problem: Problem) -> None:
        is_unsure = isinstance(problem, Uncertain)
        self._close_log(job.run, "failed", ("Not sure whether it worked. " if is_unsure else "") + str(problem))
        if is_unsure:
            job.unsure.add(summary)
            job.history.append(f"NOBODY KNOWS whether this worked, look for its result first: {summary}. {problem}")
        else:
            job.history.append(f"FAILED: {summary}. {problem}")
        self._drop_reply(job)
        self._failed(job, str(problem))
        job.screen = self._world(job, self.world.observe)

    @staticmethod
    def _should_change(job: _Job, step: AgentStep) -> bool:
        """Clicking and Return are done for what comes of them. Putting the cursor into a field is not."""
        if step.kind == "click":
            control = job.screen.control(step.control_id)
            return control is None or not control.accepts_text
        return step.goes_away or step.submit or step.kind == "press" and step.key not in _QUIET_KEYS

    def _settle(self, job: _Job, step: AgentStep, before: ScreenState) -> None:
        """Reads the screen at once, and again only while something is still to come: the step has not shown yet,
        the page is not there, or what the next step needs is missing. Short waits first, then longer ones, never
        more of them than the reading itself takes."""
        loads = step.goes_away or step.key in _LOADING_KEYS or step.kind == "wait"
        acts = loads or self._should_change(job, step)
        until_change = {"open": 1.0, "wait": 4.0}.get(step.kind, 6.0 if loads else 1.2 if acts else 0.4)
        rest = 0.4 if loads else 0.12  # it has to stay the same for so long
        began = same_since = time.monotonic()
        changed_at: Optional[float] = None
        last: Optional[str] = None
        gap = 0.04
        while True:
            started = time.monotonic()
            screen = job.screen = self._world(job, self.world.observe)
            now = time.monotonic()
            text = screen.rendered
            if text != last:
                last, same_since = text, now
            job.did_change = text != before.rendered or screen.app != before.app
            is_there = not step.goes_away or step.kind == "open" or any(
                isinstance(line, str) or not line.is_browser_ui for line in screen.lines
            )
            if job.did_change and is_there:
                changed_at = changed_at if changed_at is not None else now
                waits, can_go_on = self._looks_ahead(job)
                if can_go_on:
                    return
                # What the plan needs next may take a moment longer than the rest of the page.
                patience = (8.0 if loads else 4.0) if waits else 3.0 if loads else 1.2
                if now - changed_at > patience * self._pace:
                    return
                if not waits and (not acts or now - same_since >= rest * self._pace):
                    return
            elif step.kind == "type" and not step.submit or now - began > until_change * self._pace:
                return
            self._nap(job, gap)
            gap = min(0.4, max(gap * 1.6, now - started))

    def _looks_ahead(self, job: _Job) -> tuple[bool, bool]:
        """Whether the plan needs something that is not on screen yet, and whether it can go on now."""
        following = job.reply.peek() if job.reply is not None else None
        # A page that was just opened becomes part of the task right after this.
        screen = NOWHERE if is_blocked(job.screen.app) else job.screen
        if following is not None:
            found = resolve(following, job.reply.shown, screen)
            return found is None, isinstance(found, AgentStep)
        finish = job.reply.finish if job.reply is not None else None
        return False, finish is not None and is_reached(finish, job.start_screen, screen, job.words)
