"""What a step needs before it runs, decided in code and never by the model.

The rules are those of the macOS app (`AgentPolicy.swift`, `Approvals.swift`). Every step goes through
`AgentPolicy.decide` right before it runs. There is no step for a shell or a script, so nothing a model
says can become a command.
"""

from __future__ import annotations

import ipaddress
import re
import string
from dataclasses import dataclass
from typing import Iterable, Optional, Sequence
from urllib.parse import urlsplit

from .types import AgentKey, AgentStep, BIDI_CODES, ControlKind, ScreenControl, ScreenState


def _set(text: str) -> frozenset[str]:
    return frozenset(text.split())


def _names(text: str) -> frozenset[str]:
    return frozenset(name.strip() for name in text.split(",") if name.strip())


# --- Off limits: terminals, password managers, system settings, Windwake itself ------------------

BLOCKED_APPS = _names(
    """
    terminal, iterm, iterm2, warp, ghostty, kitty, alacritty, wezterm, hyper, tabby, rio, foot, script editor,
    automator, openfall, windwake, system settings, settings, control panel, windows security, task manager,
    registry editor, credential manager, microsoft store, computer management, local security policy,
    group policy editor, services, event viewer, device manager, user account control,
    command prompt, cmd, powershell, windows powershell, powershell ise, pwsh, git bash, wsl, ubuntu, mintty, conemu, cmder,
    console, kgx, ptyxis, konsole, yakuake, guake, tilda, xterm, uxterm, urxvt, rxvt, st, tilix, terminator, sakura,
    terminology, cool retro term, black box, blackbox, contour, deepin terminal, elementary terminal,
    gnome settings, gnome control center, gnome-control-center, kde system settings, systemsettings, system preferences,
    cinnamon settings, dconf editor, tweaks, gnome tweaks, polkit, software & updates, users and groups,
    keychain, keychain access, passwords, password manager, passwords and keys, seahorse, kwallet, kwalletmanager,
    1password, bitwarden, lastpass, dashlane, keepass, keepassx, keepassxc, enpass, nordpass, proton pass, protonpass,
    keeper, keeper password manager, roboform, secrets, buttercup, gnome secrets, padloc
    """
)

# The same by the program behind a window: a title or a name can be anything.
BLOCKED_EXECUTABLES = _names(
    """
    gnome-terminal, gnome-terminal-server, gnome-console, wezterm-gui, wezterm-mux-server, qterminal, lxterminal, lxterm,
    xfce4-terminal, mate-terminal, deepin-terminal, io.elementary.terminal, cool-retro-term, footclient, warp-terminal,
    windowsterminal, openconsole, conhost, wt, wslhost, powershell_ise, git-bash, conemu64,
    regedit, regedt32, mmc, taskmgr, control, systemsettings, systemsettings5, systempropertiesadvanced, secpol, gpedit,
    sechealthui, securityhealthsystray, consent, credentialuibroker, credwiz, winstore.app, useraccountcontrolsettings,
    gnome-tweaks, cinnamon-settings, mate-control-center, xfce4-settings-manager, unity-control-center, lxqt-config,
    polkit-gnome-authentication-agent-1, polkit-kde-authentication-agent-1, pinentry, pinentry-gtk-2, pinentry-gnome3,
    pinentry-qt, gcr-prompter, kwalletmanager5, kwalletmanager6, kwalletd5, kwalletd6, kwalletd, keeperpasswordmanager,
    1password-cli, bitwarden-desktop, keepassxc-proxy, windwake-desktop, osascript
    """
)
_BLOCKED_PARTS = ("terminal", "windwake", "openfall", "powershell", "command prompt", "password")
# "com.bitwarden.desktop", "org.gnome.Ptyxis": the last parts of such an id are the name.
_BLOCKED_IDS = ("1password", "bitwarden", "lastpass", "keepass", "dashlane", "enpass", "protonpass", "nordpass", "ptyxis")


def normalized_name(raw: str) -> str:
    return " ".join(raw.split()).lower()


def _plain(name: str) -> str:
    """Without ".exe" and what stands in brackets at the end, such as "(Beta)"."""
    lower = normalized_name(name)
    if lower.endswith(".exe"):
        lower = lower[:-4]
    return re.sub(r"\s*\([^)]*\)$", "", lower)


def is_blocked(app: str) -> bool:
    """True when an app is off limits: neither read nor controlled."""
    if not app:
        return False
    lower = normalized_name(app)
    return (
        lower in BLOCKED_APPS
        or _plain(lower) in BLOCKED_APPS
        or any(part in lower for part in _BLOCKED_PARTS)
        or any(part in lower.replace(" ", "") for part in _BLOCKED_IDS)
    )


def is_blocked_executable(executable: str) -> bool:
    if not executable:
        return False
    base = _plain(executable.replace("\\", "/").rsplit("/", 1)[-1])
    # Linux cuts a process name after 15 letters: "gnome-terminal-".
    cut = len(base) == 15 and any(name.startswith(base) for name in BLOCKED_EXECUTABLES)
    return base in BLOCKED_EXECUTABLES or cut or is_blocked(base)


# --- Words ----------------------------------------------------------------------------------------

_WORD_RE = re.compile(r"[^\W_]+", re.UNICODE)


def words(text: str) -> list[str]:
    return [w.lower() for w in _WORD_RE.findall(text)]


RISKY_WORDS = _set(
    """
    send submit post publish share reply tweet comment invite delete remove erase trash discard clear reset uninstall
    empty buy pay purchase order checkout subscribe donate book reserve confirm accept agree allow authorize approve grant
    install enable disable transfer merge deploy unsubscribe logout quit overwrite replace save download upload call join
    unfollow follow block login register continue ok yes run rerun trigger retry execute start restart stop kill rollback
    release schedule
    """
)
RISKY_PHRASES = ("sign in", "sign up", "sign out", "log in", "log out", "place order")


def is_risky(label: str) -> bool:
    """A click on this may be hard to undo or visible to others."""
    parts = words(label)
    joined = " " + " ".join(parts) + " "
    return any(p in RISKY_WORDS for p in parts) or any(f" {phrase} " in joined for phrase in RISKY_PHRASES)


FILLERS = _set("a an the of for in on to and or with vs is what how official site latest available")
SEARCH_WORDS = _set("search filter find")
MESSAGE_WORDS = _set("message comment reply chat post email")


def comes_from_goal(text: str, goal: str) -> bool:
    """True when text leaving this computer comes from the user's own request."""
    known = set(words(goal)) | FILLERS
    parts = words(text)
    return bool(parts) and all(p in known for p in parts)


# --- Addresses ------------------------------------------------------------------------------------

_ACTING_PATHS = _set(
    "logout signout login signin auth oauth oauth2 callback sso token delete remove unsubscribe confirm verify reset "
    "revoke cancel"
)


def origin_of(url: str) -> str:
    parts = urlsplit(url)
    scheme, host, port = (parts.scheme or "").lower(), (parts.hostname or "").lower(), parts.port
    usual = port is None or (scheme, port) in (("https", 443), ("http", 80))
    return f"{scheme}://{host}" + ("" if usual else f":{port}")


def url_acts(url: str) -> bool:
    """True for an address that probably does something (logout, delete, ...)."""
    parts = urlsplit(url)
    return not _ACTING_PATHS.isdisjoint(words(f"{parts.path} {parts.fragment}"))


def is_private(host: str) -> bool:
    """A name or number that exists only on this computer or its own network."""
    host = host.strip().lower()
    if not host:
        return False
    if host == "localhost" or host.endswith((".local", ".localhost")):
        return True
    try:
        ip = ipaddress.ip_address(host)
        return bool(ip.is_private or ip.is_loopback or ip.is_link_local)
    except ValueError:
        return "." not in host and ":" not in host


# --- App names ------------------------------------------------------------------------------------

ALIAS_GROUPS: tuple[tuple[str, ...], ...] = (
    ("brave browser", "brave web browser", "brave"),
    ("google chrome", "chrome"),
    ("microsoft edge", "edge"),
    ("visual studio code", "vs code", "vscode"),
    ("firefox web browser", "firefox"),
    ("gnome calculator", "calculator"),
    ("gnome files", "files", "nautilus", "file manager"),
    ("text editor", "texteditor"),
)
_UNSAFE_CHARS = frozenset('/\\~;|&`$<>:"*?{}=!#%^[],@')


def is_safe_app_name(text: str) -> bool:
    if not text or text[0] in "-." or "--" in text:
        return False
    return not any(
        ch in _UNSAFE_CHARS or ord(ch) in BIDI_CODES or ord(ch) < 0x20 or 0x7F <= ord(ch) <= 0x9F for ch in text
    )


def sanitized_app_name(raw: str) -> Optional[str]:
    trimmed = raw.strip()
    return trimmed if is_safe_app_name(trimmed) else None


def accepted_phrases(name: str) -> list[str]:
    key = normalized_name(name)
    phrases = [key] if key else []
    for group in ALIAS_GROUPS:
        if key in group:
            phrases += [alias for alias in group if alias not in phrases]
    return phrases


def apps_named(goal: str, installed_apps: Sequence[str], max_apps: int = 5) -> list[str]:
    """Apps the user names, whole words only and never one that is off limits."""
    text = normalized_name(goal)
    results: list[str] = []
    for raw in installed_apps:
        app = sanitized_app_name(raw)
        if not app or app in results or is_blocked(app):
            continue
        if any(re.search(rf"(?<!\w){re.escape(phrase)}(?!\w)", text) for phrase in accepted_phrases(app)):
            results.append(app)
            if len(results) >= max_apps:
                break
    return results


def resolve_app(target: str, installed_apps: Sequence[str]) -> Optional[str]:
    """The one installed app that is called `target`; nil when there is none or more than one."""
    key = normalized_name(target)
    if not is_safe_app_name(key) or is_blocked(key):
        return None
    apps = {normalized_name(app): app for raw in reversed(installed_apps) if (app := sanitized_app_name(raw))}
    if key in apps:
        return apps[key]
    matches = [app for app in apps.values() if key in accepted_phrases(app)]
    return matches[0] if len(matches) == 1 else None


# --- Approvals ------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Approvals:
    """When the agent stops for the user's OK."""

    everyday: bool = False  # before each new app, site and unusual step
    serious: bool = True  # before paying, and before sending or deleting something nobody asked for

    @classmethod
    def all(cls) -> "Approvals":
        return cls(everyday=True, serious=True)


_PAYING = _set("buy pay payment purchase order checkout subscribe donate book reserve transfer")
_NOT_PAYING = _set("history details status number summary")
_SENDING_LABELS = _set("send submit post publish share reply tweet comment invite forward")
_SENDING_REQUESTS = _SENDING_LABELS | _set(
    "respond message text email mail tell ask dm ping greet congratulate thank notify inform"
)
_DELETING = _set("delete remove erase trash discard uninstall empty overwrite wipe replace")
_RUNNING = _set("run rerun trigger retry execute deploy merge rollback release start restart stop kill")
_INSTALLING = _set("authorize approve grant install")
# What the buttons say, and what a request says when it wants that.
_ACTIONS: tuple[tuple[frozenset[str], frozenset[str]], ...] = (
    (_SENDING_LABELS, _SENDING_REQUESTS),
    (_DELETING, _DELETING | _set("clear clean")),
    (_set("reset"), _set("reset restore")),
    (_RUNNING | {"re-run"}, _RUNNING | {"launch"}),
    (_INSTALLING, _INSTALLING | {"allow", "update"}),
)
# As often a thing as an action: "the blog post", "a failed run".
_NOUNS = _set(
    "post reply comment share run release merge start stop message text email mail tell ask update tweet trash empty "
    "clean clear forward trigger launch ping dm"
)
_COMPOSING = _set("write type enter fill draft compose create add translate rewrite answer put insert note")
_BEFORE = _set("and then to please you just click press hit also now i")
_NEGATIONS = _set("don't dont not never without")
_TO_ME = _set("tell ask text email message notify inform ping")
_CHAT = _set("chat channel thread group conversation teams slack whatsapp messages discord telegram")
_QUESTIONS = _set("what which whether how why who whose where when if nothing something anything")
_EMAIL_RE = re.compile(r"[\w.%+\-]+@[\w\-]+(?:\.[\w\-]+)+")
_LONG_NUMBER_RE = re.compile(r"[+\d][\d \-().]{6,}\d")

NOT_ASKED = "This may be hard to undo, and your request did not ask for it."
COMPOSED = "Windwake wrote this for you. Have a look before it goes."

Verdict = tuple[str, str]  # ("allow" | "confirm" | "refuse", reason)


def is_message(control: ScreenControl) -> bool:
    return not MESSAGE_WORDS.isdisjoint(words(control.label))


def is_search_field(control: ScreenControl) -> bool:
    return control.is_search or control.is_address_bar or not SEARCH_WORDS.isdisjoint(words(control.label))


def _is_draft(control: ScreenControl) -> bool:
    return (
        control.accepts_text
        and not control.is_browser_ui
        and bool(control.value)
        and (control.kind == ControlKind.AREA or is_message(control))
    )


class AgentPolicy:
    @staticmethod
    def wants(verbs: Iterable[str], goal: str) -> bool:
        """True when the request itself wants one of `verbs` done."""
        parts = [p for p in re.split(r"[^\w',.;:\n]+", goal.lower().replace("’", "'")) if p]
        plain = [p.strip(string.punctuation) for p in parts]
        for index, word in enumerate(plain):
            if word not in verbs:
                continue
            previous = parts[index - 1] if index else ""
            if previous in _NEGATIONS:
                continue
            # "Tell me" and "ask me" want an answer, not a message to somebody.
            if word in _TO_ME and index + 1 < len(plain) and plain[index + 1] in ("me", "us"):
                continue
            if word not in _NOUNS or not previous or previous[-1] in ",.;:" or previous in _BEFORE:
                return True
        return False

    @classmethod
    def wants_to_send(cls, goal: str) -> bool:
        """The request wants something said to somebody: "send it", "wish her luck", "let Sam know"."""
        if cls.wants(_SENDING_REQUESTS, goal):
            return True
        for clause in re.split(r"[.;!?\n]", goal.lower().replace("’", "'")):
            said = [w for w in re.split(r"[^\w']+", clause) if w]
            if any(cls._sends(said, index) for index in range(len(said))):
                return True
        return False

    @staticmethod
    def _sends(said: list[str], index: int) -> bool:
        before = said[index - 1] if index else ""
        rest = said[index + 1 : index + 25]
        if before in _NEGATIONS or not rest or rest[0] in ("me", "us"):
            return False
        if before == "to" and index > 1 and said[index - 2] in ("how", "not"):
            return False
        word = said[index]
        if word == "say":  # "Say what is next to the button" asks for an answer.
            to_somebody = any(rest[i] == "to" and rest[i + 1] not in ("me", "us") for i in range(1, len(rest) - 1))
            return rest[0] not in _QUESTIONS and (to_somebody or not _CHAT.isdisjoint(rest))
        if word == "wish":
            return len(rest) > 1 and before not in ("i", "you")
        if word == "let":
            return "know" in rest[1:5]
        if word == "write":
            return rest[0] in ("to", "him", "her", "them", "back")
        if word in ("drop", "leave", "shoot", "give"):
            return not _set("message text note line reply comment email dm").isdisjoint(rest[:6])
        return False

    # What is worth a question ----------------------------------------------------------------------
    @staticmethod
    def composed_reason(text: str, goal: str) -> Optional[str]:
        """A message Windwake wrote is shown before it goes; a few words around the user's own are not."""
        own = words(text)
        known = set(words(goal)) | FILLERS
        new = sum(word not in known for word in own)
        return COMPOSED if len(own) >= 6 and new * 2 > len(own) else None

    @staticmethod
    def private_reason(text: str, goal: str, screen: ScreenState) -> Optional[str]:
        """Something of the user's that a page should not get by itself."""
        page = " " + " ".join(words(screen.page_text)) + " "

        def is_known(part: str) -> bool:
            own = " ".join(words(part))
            return part.lower() in goal.lower() or bool(own) and f" {own} " in page

        def reason(what: str) -> str:
            return f"This is {what} that your request did not give, and the page can read it."

        rest = _EMAIL_RE.sub(" ", text)
        for piece in rest.split():
            if len(piece) >= 16 and any(c.isdigit() for c in piece) and any(c.isalpha() for c in piece) and not is_known(piece):
                return reason("a long code")
        goal_digits = "".join(c for c in goal if c.isdigit())
        for run in _LONG_NUMBER_RE.findall(rest):
            digits = "".join(c for c in run if c.isdigit())
            if len(digits) >= 9 and digits not in goal_digits and not is_known(run):
                return reason("a long number")
        if any(not is_known(address) for address in _EMAIL_RE.findall(text)):
            return reason("an email address")
        return None

    @classmethod
    def serious_reason(cls, step: AgentStep, screen: ScreenState, goal: str) -> Optional[str]:
        """Why this step needs a yes, or nil: it pays, or it sends, deletes or runs what nobody asked for."""
        if step.kind == "click":
            return cls._serious_click(screen.control(step.control_id), screen, goal)
        if step.kind == "type":
            return cls._serious_text(step, screen, goal)
        if step.kind == "press" and step.key == AgentKey.ENTER:
            focused = next((c for c in screen.controls if c.is_focused), None)
            if focused is not None and not focused.accepts_text:
                return cls._serious_click(focused, screen, goal)
            # Only where something written waits to be sent, and only from there.
            drafts = [c for c in screen.controls if _is_draft(c)]
            here = [c for c in drafts if c is focused] if focused is not None else [c for c in drafts if is_message(c)]
            if not here:
                return None
            if not cls.wants_to_send(goal):
                return "Return may send what is written here, and your request did not ask for that."
            return cls.composed_reason(here[0].value, goal)
        return None

    @classmethod
    def _serious_click(cls, control: Optional[ScreenControl], screen: ScreenState, goal: str) -> Optional[str]:
        if control is None or control.accepts_text:
            return None
        # Whole words only: a project called "BILLING-DEPLOY" deploys nothing.
        label = [t for raw in control.label.lower().split() if (t := raw.strip(string.punctuation + "€£¥$“”‘’…"))]
        # What a control does is said at its start; a long name is a title.
        said = set(label[:3] if len(label) > 4 else label)
        if control.kind == ControlKind.MENU and label[:1] == ["paste"] and screen.is_browser and "paste" not in words(goal):
            return "This puts what you copied last onto the page."
        if control.kind == ControlKind.LINK:
            # A link opens a page. Few do more, and they say so.
            if len(label) > 4:
                return None
            if said & _PAYING and said & {"now", "place", "confirm"}:
                return "This may spend money."
        elif said & _PAYING and not said & _NOT_PAYING:
            return "This may spend money."
        for labels, requests in _ACTIONS:
            if said.isdisjoint(labels):
                continue
            is_sending = labels is _SENDING_LABELS
            if not (cls.wants_to_send(goal) if is_sending else cls.wants(requests, goal)):
                return NOT_ASKED
            drafts = [c.value for c in screen.controls if _is_draft(c)] if is_sending else []
            if len(drafts) == 1:
                return cls.composed_reason(drafts[0], goal)
        return None

    @classmethod
    def _serious_text(cls, step: AgentStep, screen: ScreenState, goal: str) -> Optional[str]:
        control, text = screen.control(step.control_id), step.text or ""
        if control is None or control.is_browser_ui or control.is_address_bar:
            return None
        is_editor = control.kind == ControlKind.AREA or is_message(control)
        if cls.wants_to_send(goal):
            return cls.composed_reason(text, goal) if step.submit and is_editor else None
        is_own = comes_from_goal(text, goal)
        if is_own and not (step.submit and is_message(control)):
            return None
        is_search = is_search_field(control)
        # A message is sent with Return; one line of a form is only filled in.
        if step.submit and is_editor and not is_search:
            return "Return may send this text, and your request did not ask for that."
        # Pages can read a field as it is typed. Words the model came up with, such as an airport code for
        # a city, tell a page nothing. What belongs to the user is another matter.
        if not screen.is_browser:
            return None
        if reason := cls.private_reason(text, goal, screen):
            return reason
        if is_search or cls.wants(_COMPOSING, goal):
            return None
        if is_editor or len(words(text)) > 12 and not is_own:
            return "This text is not from your request, and the page can read it."
        return None

    # Verdicts --------------------------------------------------------------------------------------
    @classmethod
    def judge(
        cls, step: AgentStep, screen: ScreenState, goal: str, granted: set[str], known: Sequence[object] = ()
    ) -> Verdict:
        """Every question there is; `decide` leaves out those the user has switched off."""
        if step.kind in ("answer", "ask", "wait"):
            return ("allow", "")
        if step.kind == "open":
            app = step.app or ""
            return ("refuse", f"{app} is off limits to the agent.") if is_blocked(app) else ("allow", "")
        if step.kind == "search":
            own = comes_from_goal(step.text or "", goal)
            return ("allow", "") if own else ("confirm", "This search uses words that are not in your request.")
        if step.kind == "url":
            return cls._judge_url(step.url or "", goal, known)

        # Everything below acts inside the front app.
        if is_blocked(screen.app):
            return ("refuse", f"{screen.app} is off limits to the agent.")
        control = screen.control(step.control_id)
        if step.kind in ("click", "type"):
            if control is None:
                return ("refuse", f"Control {step.control_id} is not on screen.")
            if control.is_secure:
                return ("refuse", "Password fields are off limits.")
        if step.kind == "type" and control is not None:
            if not control.accepts_text:
                return ("refuse", f"Control {step.control_id} does not accept text.")
            if "\n" in (step.text or "") and control.kind == ControlKind.FIELD:
                return ("refuse", "A single-line field cannot take several lines.")
        if screen.app not in granted:
            return ("confirm", f"First action in {screen.app}.")
        if step.kind == "click" and control is not None:
            if control.accepts_text or control.kind == ControlKind.LINK and len(words(control.label)) > 4:
                return ("allow", "")  # A link only opens a page; a long title may hold any word.
            if not control.label.strip():
                return ("confirm", "This control has no name.")
            return ("confirm", "This may be hard to undo.") if is_risky(control.label) else ("allow", "")
        if step.kind == "type" and control is not None:
            own = comes_from_goal(step.text or "", goal)
            if control.is_browser_ui and not control.is_address_bar:
                return ("allow", "")
            if step.submit:
                return ("allow", "") if own and is_search_field(control) else ("confirm", "Return may send this text.")
            return ("confirm", "This text is not from your request.") if screen.is_browser and not own else ("allow", "")
        if step.kind == "press" and step.key == AgentKey.ENTER:
            return ("confirm", "Return may submit or send something.")
        if step.kind == "press" and step.key == AgentKey.CLOSE_TAB:
            return ("confirm", "This closes a tab.")
        return ("allow", "")

    @staticmethod
    def _judge_url(raw: str, goal: str, known: Sequence[object]) -> Verdict:
        only_web = ("refuse", "Only web addresses can be opened.")
        try:
            parts = urlsplit(raw)
            host, origin = (parts.hostname or "").lower(), origin_of(raw)
        except ValueError:
            return only_web
        if parts.scheme.lower() not in ("http", "https") or not host or parts.username is not None or parts.password is not None:
            return only_web
        has_query = "?" in raw
        if any(getattr(site, "url", None) == raw for site in known):
            return ("allow", "")
        if not has_query and not url_acts(raw) and any(getattr(site, "origin", None) == origin for site in known):
            return ("allow", "")
        # Without encryption anyone on the way can read and change a page; at home that is common.
        if parts.scheme.lower() != "https" and not is_private(host):
            return ("refuse", "Only https web addresses can be opened, except on your own network.")
        bare = host.removeprefix("www.")
        asked = bare in goal.lower() or bare.split(".")[0] in words(goal)
        if asked and not has_query and "#" not in raw:
            return ("allow", "")
        return ("confirm", "You did not name this address in your request.")

    @classmethod
    def decide(
        cls,
        step: AgentStep,
        screen: ScreenState,
        goal: str,
        granted: set[str],
        known: Sequence[object] = (),
        approvals: Optional[Approvals] = None,
    ) -> Verdict:
        """`judge`, with the questions the user switched off left out. What is off limits stays so."""
        approvals = approvals or Approvals()
        if approvals.everyday:
            verdict = cls.judge(step, screen, goal, granted, known)
            if verdict[0] != "allow":
                return verdict
        else:
            verdict = cls.judge(step, screen, goal, set(granted) | {screen.app}, known)
            if verdict[0] == "refuse":
                return verdict
            if step.kind == "url":
                raw = step.url or ""
                # Text from a page could leave inside an address, so nobody is asked: it is not opened.
                if not any(getattr(site, "url", None) == raw for site in known) and ("?" in raw or url_acts(raw)):
                    return ("refuse", 'Open the plain address of the site and use its own search field, or use "search".')
                return ("allow", "")
        if step.kind not in ("click", "type", "press", "scroll"):
            return ("allow", "")
        if screen.app not in granted:
            # The model has not been shown this app, so it would act blindly.
            return ("refuse", f"{screen.app} is not part of this task yet. Open the app you need first.")
        if approvals.serious or approvals.everyday:
            if reason := cls.serious_reason(step, screen, goal):
                return ("confirm", reason)
        return ("allow", "")
