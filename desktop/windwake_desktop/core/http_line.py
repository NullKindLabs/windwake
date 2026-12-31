"""One HTTPS connection to the model's server, kept open from one request to the next.

A new connection costs three trips to the server before the first word of a question leaves. So the last one
used is kept, and `connect` can make one ahead of time. A reply is handed over as it comes in, and calling a
request off closes its socket at once. Only the standard library is used: importing it costs nothing worth
measuring, and there is no pool, no thread and no timer that lives on.
"""

from __future__ import annotations

import http.client
import select
import socket
import sys
import threading
import time
from collections import defaultdict
from contextlib import contextmanager
from functools import lru_cache
from typing import Any, Callable, Iterator, Optional
from urllib.parse import urlsplit

from .. import __version__
from .types import Cancel

USER_AGENT = f"Windwake-Desktop/{__version__}"
MAX_BYTES = 8 * 1024 * 1024
CONNECT_TIME = 5.0  # for each address of the server
IDLE_TIME = 60.0  # servers, routers and sleep end a silent connection, often without a word


class LineError(Exception):
    """What went wrong on the way: cancelled | timeout | dns | tls | network | too_large."""

    def __init__(self, kind: str) -> None:
        super().__init__(kind)
        self.kind = kind


@lru_cache(maxsize=1)
def _tls() -> Any:
    import ssl

    return ssl.create_default_context()  # reads all certificates of the system, so only once


def _origin(url: str) -> tuple[str, str, int]:
    parts = urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise LineError("network")
    return parts.scheme, parts.hostname, parts.port or (443 if parts.scheme == "https" else 80)


def _translated(exc: BaseException) -> LineError:
    if isinstance(exc, LineError):
        return exc
    if isinstance(exc, TimeoutError):
        return LineError("timeout")
    if isinstance(exc, socket.gaierror):
        return LineError("dns")
    is_tls = type(exc).__name__.startswith("SSLCert") or getattr(exc, "reason", None) == "WRONG_VERSION_NUMBER"
    return LineError("tls" if is_tls else "network")


class _Line:
    def __init__(self, origin: tuple[str, str, int]) -> None:
        scheme, host, port = origin
        self.origin = origin
        self.answers = 0
        self.since = time.monotonic()
        if scheme == "https":
            self.conn: http.client.HTTPConnection = http.client.HTTPSConnection(
                host, port, timeout=CONNECT_TIME, context=_tls()
            )
        else:
            self.conn = http.client.HTTPConnection(host, port, timeout=CONNECT_TIME)
        self.conn.connect()
        self.sock: Any = self.conn.sock

    @property
    def is_good(self) -> bool:
        if self.conn.sock is None or time.monotonic() - self.since > IDLE_TIME:
            return False
        if not self.answers:  # the server may have sent its TLS tickets, which are no end
            return True
        try:
            return not select.select([self.sock], [], [], 0)[0]  # readable without a question: it has hung up
        except (OSError, ValueError):
            return False

    def close(self) -> None:
        self.conn.close()

    def cut(self) -> None:
        """Ends it from another thread, also while that one waits for an answer."""
        try:
            socket.socket.shutdown(self.sock, socket.SHUT_RDWR)
            if sys.platform == "win32":  # where only closing wakes whoever is waiting
                socket.close(self.sock.detach())
        except (OSError, ValueError):
            pass


_lock = threading.Lock()
_dialing: defaultdict[tuple[str, str, int], threading.Lock] = defaultdict(threading.Lock)
_idle: Optional[_Line] = None


def _swap(line: Optional[_Line]) -> Optional[_Line]:
    global _idle
    with _lock:
        _idle, old = line, _idle
    return old


def _park(line: _Line) -> None:
    line.since = time.monotonic()
    old = _swap(line)
    if old is not None:
        old.close()


def _take(origin: tuple[str, str, int]) -> _Line:
    with _dialing[origin]:  # one that is being made already is waited for, not made twice
        line = _swap(None)
        if line is not None:
            if line.origin == origin and line.is_good:
                return line
            line.close()
        return _Line(origin)


def connect(url: str) -> None:
    """Has a connection ready for the request that comes next. Trouble is left for that request to report."""
    try:
        origin = _origin(url)
        with _dialing[origin]:
            line = _idle
            if line is None or line.origin != origin or not line.is_good:
                _park(_Line(origin))
    except (LineError, OSError, http.client.HTTPException):
        pass


def close() -> None:
    line = _swap(None)
    if line is not None:
        line.close()


class Answer:
    """What the server says. `pieces` gives the body as it comes in."""

    def __init__(self, line: _Line, response: http.client.HTTPResponse, cancel: Cancel) -> None:
        self.status = response.status
        self.is_stream = "text/event-stream" in (response.getheader("Content-Type") or "").lower()
        self._line = line
        self._response = response
        self._cancel = cancel
        self._size = 0

    @property
    def is_complete(self) -> bool:
        return self._response.isclosed()

    def pieces(self) -> Iterator[bytes]:
        while piece := self._response.read1(65536):
            self._size += len(piece)
            if self._size > MAX_BYTES:
                raise LineError("too_large")
            yield piece
        if self._cancel.is_set():  # it ended because it was cut
            raise LineError("cancelled")

    def body(self) -> bytes:
        return b"".join(self.pieces())

    def lines(self) -> Iterator[bytes]:
        rest = b""
        for piece in self.pieces():
            *full, rest = (rest + piece).split(b"\n")
            yield from full
        if rest:
            yield rest

    def finish(self) -> None:
        """The reply is complete, though its last bytes may still be under way. With them the connection can be used again."""
        try:
            self._line.sock.settimeout(0.05)
            while not self.is_complete and self._response.read1(65536):
                pass
        except (OSError, ValueError, http.client.HTTPException):
            pass


@contextmanager
def request(
    method: str,
    url: str,
    headers: dict[str, str],
    body: Optional[bytes] = None,
    silence: float = 60.0,
    cancel: Optional[Cancel] = None,
) -> Iterator[Answer]:
    """Sends one request. `silence` is how long the server may say nothing at all."""
    origin = _origin(url)
    parts = urlsplit(url)
    path = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
    cancel = cancel or Cancel()
    line: Optional[_Line] = None
    stop: Callable[[], None] = lambda: line.cut() if line is not None else None
    headers = {"User-Agent": USER_AGENT, "Accept": "application/json", **headers}
    if body is not None:
        headers["Content-Type"] = "application/json"
    is_reusable = False
    try:
        with cancel.stopping(stop):
            while True:
                line = _take(origin)
                if cancel.is_set():
                    raise LineError("cancelled")
                was_used = line.answers > 0
                try:
                    line.sock.settimeout(silence)
                    line.conn.request(method, path, body=body, headers=headers)
                    response = line.conn.getresponse()
                    break
                except (ConnectionError, http.client.RemoteDisconnected):
                    # The server hung up on a kept connection just before the question came. It has not read it.
                    line.close()
                    if not was_used or cancel.is_set():
                        raise
            line.answers += 1
            answer = Answer(line, response, cancel)
            yield answer
            is_reusable = answer.is_complete and line.conn.sock is not None and not cancel.is_set()
    except (LineError, OSError, http.client.HTTPException, ValueError) as exc:
        if cancel.is_set():
            raise LineError("cancelled") from None
        if isinstance(exc, ValueError) and not isinstance(exc, OSError):
            raise
        raise _translated(exc) from exc
    finally:
        if line is not None:
            if is_reusable:
                _park(line)
            else:
                line.close()
