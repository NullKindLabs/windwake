"""Provider selection, model catalogs and OpenAI-compatible inference.

Cloud providers: OpenCode Go, OpenCode Console and any OpenAI-compatible HTTPS
endpoint. Local provider: an OpenAI-compatible server restricted to loopback
(e.g. Ollama at http://127.0.0.1:11434/v1). Windwake never switches provider or
model automatically on failure or when a saved model disappears.
"""

from __future__ import annotations

import ipaddress
import json
import os
import threading
import time
from dataclasses import dataclass, field
from typing import Any, Iterator, Optional, Union
from urllib.parse import urlsplit

from . import http_line
from .http_line import LineError
from .plan import AgentPrompt, StepFormatProblem
from .privacy import SecretValue, redact, sanitized_excerpt
from .types import Cancel, Problem

# How long a server may say nothing. A model on this computer may have to be loaded first.
SILENCE, LOCAL_SILENCE = 60.0, 300.0
CATALOG_MAX_AGE_SECONDS = 3600

LOCAL = "local"
OPENCODE_GO = "opencode-go"
OPENCODE_CONSOLE = "opencode-console"
OPENAI_COMPATIBLE = "openai-compatible"


@dataclass(frozen=True)
class ProviderDescriptor:
    id: str
    name: str
    kind: str  # "local" | "cloud"
    summary: str
    default_base_url: str
    requires_key: bool
    fixed_base_url: bool
    plan_label: str
    key_label: str


PROVIDERS: tuple[ProviderDescriptor, ...] = (
    ProviderDescriptor(
        id=LOCAL,
        name="Local model",
        kind="local",
        summary="An OpenAI-compatible server on this computer, such as Ollama or llama.cpp. Prompts stay on this device.",
        default_base_url="http://127.0.0.1:11434/v1",
        requires_key=False,
        fixed_base_url=False,
        plan_label="Stays on this computer",
        key_label="Local server key",
    ),
    ProviderDescriptor(
        id=OPENCODE_GO,
        name="OpenCode Go",
        kind="cloud",
        summary="Uses your OpenCode Go plan. Task text and screen context go to OpenCode.",
        default_base_url="https://opencode.ai/inference/go",
        requires_key=True,
        fixed_base_url=True,
        plan_label="OpenCode Go plan",
        key_label="OpenCode key",
    ),
    ProviderDescriptor(
        id=OPENCODE_CONSOLE,
        name="OpenCode Console",
        kind="cloud",
        summary="OpenCode Console uses paid credits. Task text and screen context go to OpenCode.",
        default_base_url="https://opencode.ai/inference",
        requires_key=True,
        fixed_base_url=True,
        plan_label="Pay as you go",
        key_label="OpenCode key",
    ),
    ProviderDescriptor(
        id=OPENAI_COMPATIBLE,
        name="OpenAI-compatible cloud",
        kind="cloud",
        summary="Any HTTPS OpenAI-compatible endpoint (for example OpenAI or a team gateway). Task text and screen context go to that endpoint.",
        default_base_url="",
        requires_key=True,
        fixed_base_url=False,
        plan_label="Cloud endpoint",
        key_label="API key",
    ),
)

PROVIDER_BY_ID: dict[str, ProviderDescriptor] = {p.id: p for p in PROVIDERS}


def provider(provider_id: str) -> ProviderDescriptor:
    try:
        return PROVIDER_BY_ID[provider_id]
    except KeyError as exc:
        raise ProviderError("unknown_provider", f"Unknown provider: {provider_id}") from exc


class ProviderError(Problem):
    def __init__(self, kind: str, message: str, status: Optional[int] = None, detail: Optional[str] = None) -> None:
        super().__init__(message)
        self.kind = kind
        self.message = message
        self.status = status
        self.detail = detail

    @property
    def may_pass(self) -> bool:
        """The same request may work a moment later."""
        return self.kind in ("network", "offline")


@dataclass(frozen=True)
class ModelCapabilities:
    supports_chat: bool = True
    supports_image_input: bool = False
    supports_reasoning: bool = False
    reasoning_efforts: tuple[str, ...] = ()
    token_limit_parameter: str = "max_tokens"
    max_output_tokens: Optional[int] = None
    context_window: Optional[int] = None
    is_verified: bool = True

    def supported_reasoning_effort(self, preferred: str) -> Optional[str]:
        if not self.supports_reasoning or not self.reasoning_efforts:
            return None
        available = {effort.lower(): effort for effort in self.reasoning_efforts}
        normalized = preferred.lower()
        if normalized in available:
            return available[normalized]
        fallback_order: dict[str, tuple[str, ...]] = {
            "max": ("high", "medium", "low"),
            "high": ("medium", "max", "low"),
            "medium": ("low", "high"),
            "low": ("minimal", "medium"),
        }
        for candidate in fallback_order.get(normalized, ("medium", "low")):
            if candidate in available:
                return available[candidate]
        return None

    def clamped_token_limit(self, requested: int) -> int:
        if self.max_output_tokens and self.max_output_tokens > 0:
            return min(requested, self.max_output_tokens)
        return requested

    def to_dict(self) -> dict[str, Any]:
        return {
            "supports_chat": self.supports_chat,
            "supports_image_input": self.supports_image_input,
            "supports_reasoning": self.supports_reasoning,
            "reasoning_efforts": list(self.reasoning_efforts),
            "token_limit_parameter": self.token_limit_parameter,
            "max_output_tokens": self.max_output_tokens,
            "context_window": self.context_window,
            "is_verified": self.is_verified,
        }

    @classmethod
    def from_dict(cls, raw: Any) -> "ModelCapabilities":
        if not isinstance(raw, dict):
            return cls()
        efforts = raw.get("reasoning_efforts") or []
        if not isinstance(efforts, list):
            efforts = []
        return cls(
            supports_chat=bool(raw.get("supports_chat", True)),
            supports_image_input=bool(raw.get("supports_image_input", False)),
            supports_reasoning=bool(raw.get("supports_reasoning", False)),
            reasoning_efforts=tuple(str(e) for e in efforts if isinstance(e, str)),
            token_limit_parameter=str(raw.get("token_limit_parameter") or "max_tokens"),
            max_output_tokens=raw.get("max_output_tokens") if isinstance(raw.get("max_output_tokens"), int) else None,
            context_window=raw.get("context_window") if isinstance(raw.get("context_window"), int) else None,
            is_verified=bool(raw.get("is_verified", True)),
        )


@dataclass(frozen=True)
class ModelDescriptor:
    id: str
    display_name: str
    owned_by: str = ""
    capabilities: ModelCapabilities = field(default_factory=ModelCapabilities)
    is_custom: bool = False
    source_note: str = ""

    def matches(self, query: str) -> bool:
        needle = query.strip().lower()
        if not needle:
            return True
        return needle in self.id.lower() or needle in self.display_name.lower()

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "display_name": self.display_name,
            "owned_by": self.owned_by,
            "capabilities": self.capabilities.to_dict(),
            "is_custom": self.is_custom,
            "source_note": self.source_note,
        }

    @classmethod
    def from_dict(cls, raw: Any) -> Optional["ModelDescriptor"]:
        if not isinstance(raw, dict):
            return None
        model_id = raw.get("id")
        if not isinstance(model_id, str) or not model_id.strip():
            return None
        return cls(
            id=model_id,
            display_name=str(raw.get("display_name") or model_id),
            owned_by=str(raw.get("owned_by") or ""),
            capabilities=ModelCapabilities.from_dict(raw.get("capabilities")),
            is_custom=bool(raw.get("is_custom", False)),
            source_note=str(raw.get("source_note") or ""),
        )


@dataclass
class CatalogSnapshot:
    provider_id: str
    base_url: str
    models: list[ModelDescriptor]
    fetched_at: float
    is_from_cache: bool = False

    def is_stale(self, now: Optional[float] = None, max_age: float = CATALOG_MAX_AGE_SECONDS) -> bool:
        return (time.time() if now is None else now) - self.fetched_at >= max_age

    def model(self, model_id: str) -> Optional[ModelDescriptor]:
        return next((m for m in self.models if m.id == model_id), None)

    def to_dict(self) -> dict[str, Any]:
        return {
            "provider_id": self.provider_id,
            "base_url": self.base_url,
            "fetched_at": self.fetched_at,
            "models": [m.to_dict() for m in self.models],
        }

    @classmethod
    def from_dict(cls, raw: Any) -> Optional["CatalogSnapshot"]:
        if not isinstance(raw, dict):
            return None
        models_raw = raw.get("models")
        if not isinstance(models_raw, list):
            return None
        models = [m for m in (ModelDescriptor.from_dict(item) for item in models_raw) if m is not None]
        provider_id = raw.get("provider_id")
        base_url = raw.get("base_url")
        fetched_at = raw.get("fetched_at")
        if not isinstance(provider_id, str) or not isinstance(base_url, str) or not isinstance(fetched_at, (int, float)):
            return None
        return cls(provider_id, base_url, models, float(fetched_at))


# --- Endpoint policy ---------------------------------------------------------


def _normalize_base_url(base_url: str) -> str:
    return base_url.strip().rstrip("/")


def validate_base_url(provider_id: str, base_url: str) -> str:
    descriptor = provider(provider_id)
    base = _normalize_base_url(base_url)
    if not base:
        raise ProviderError("untrusted_endpoint", "Enter an endpoint URL first.")
    if len(base) > 500 or any(ch.isspace() or ord(ch) < 0x20 for ch in base):
        raise ProviderError("untrusted_endpoint", "The endpoint URL contains unsupported characters.")
    try:
        parts = urlsplit(base)
    except ValueError as exc:
        raise ProviderError("untrusted_endpoint", "The endpoint URL is not valid.") from exc
    scheme = (parts.scheme or "").lower()
    host = (parts.hostname or "").lower()
    if not host or parts.username is not None or parts.password is not None:
        raise ProviderError("untrusted_endpoint", "The endpoint URL must have a host and no user name or password.")
    if parts.query or parts.fragment:
        raise ProviderError("untrusted_endpoint", "The endpoint URL cannot contain a query or fragment.")
    try:
        host.encode("ascii")
    except UnicodeEncodeError as exc:
        raise ProviderError("untrusted_endpoint", "Use an ASCII host name for the endpoint.") from exc

    if provider_id == OPENCODE_GO:
        if base != descriptor.default_base_url:
            raise ProviderError("untrusted_endpoint", "OpenCode Go uses its fixed trusted endpoint.")
    elif provider_id == OPENCODE_CONSOLE:
        if base != descriptor.default_base_url:
            raise ProviderError("untrusted_endpoint", "OpenCode Console uses its fixed trusted endpoint.")
    elif provider_id == LOCAL:
        if scheme not in ("http", "https"):
            raise ProviderError("untrusted_endpoint", "A local endpoint must be an http or https loopback URL.")
        if not _is_loopback_host(host):
            raise ProviderError("untrusted_endpoint", "The local provider only connects to this computer (127.0.0.1, localhost or ::1).")
    else:
        if scheme != "https":
            raise ProviderError("untrusted_endpoint", "A cloud endpoint must use https.")
        if _is_loopback_host(host):
            raise ProviderError("untrusted_endpoint", "Use the Local model provider for loopback endpoints.")
    return base


def _is_loopback_host(host: str) -> bool:
    host = host.lower().strip("[]")
    if host == "localhost":
        return True
    try:
        ip = ipaddress.ip_address(host)
        return bool(ip.is_loopback)
    except ValueError:
        return False


def models_url(provider_id: str, base_url: str) -> str:
    base = validate_base_url(provider_id, base_url)
    if provider_id in (OPENCODE_GO, OPENCODE_CONSOLE):
        return base + "/v1/models"
    return base + "/models"


def chat_completions_url(provider_id: str, base_url: str) -> str:
    base = validate_base_url(provider_id, base_url)
    if provider_id in (OPENCODE_GO, OPENCODE_CONSOLE):
        return base + "/openai/v1/chat/completions"
    return base + "/chat/completions"


# --- Trouble on the way -------------------------------------------------------


def _line_problem(error: LineError, name: str) -> ProviderError:
    kind, message = {
        "cancelled": ("cancelled", "Stopped."),
        "timeout": ("timeout", f"{name} took too long to respond."),
        "dns": ("network", f"Could not find the address of {name}. Check the internet connection."),
        "tls": ("network", f"Could not make a secure connection to {name}."),
        "too_large": ("malformed", f"The reply of {name} was unexpectedly large."),
    }.get(error.kind, ("network", f"Could not reach {name}."))
    return ProviderError(kind, message)


def _auth(secret: str) -> dict[str, str]:
    if not secret:
        return {}
    if not all("!" <= ch <= "~" for ch in secret):
        raise ProviderError("missing_key", "The key contains spaces or special characters. Paste it again.")
    return {"Authorization": "Bearer " + secret}


# --- Error classification ----------------------------------------------------


def _error_envelope(parsed: Any) -> tuple[str, Optional[str]]:
    if not isinstance(parsed, dict):
        return "", None
    err = parsed.get("error")
    code = ""
    message: Optional[str] = None
    if isinstance(err, dict):
        code = str(err.get("code") or err.get("type") or "").lower()
        raw_message = err.get("message")
        if isinstance(raw_message, str):
            message = raw_message
    elif isinstance(err, str):
        message = err
    if message is None:
        desc = parsed.get("error_description")
        if isinstance(desc, str):
            message = desc
    return code, message


def classify_http_error(
    provider_id: str,
    status: int,
    data: bytes,
    secrets: tuple[str, ...] = (),
    model_id: Optional[str] = None,
) -> ProviderError:
    try:
        code, raw_message = _error_envelope(json.loads(data))
    except ValueError:
        code, raw_message = "", None
    secrets = tuple(secret for secret in secrets if secret)
    safe_message = None
    if raw_message:
        safe_message = redact(raw_message.strip(), secrets)
        if len(safe_message) > 180:
            safe_message = safe_message[:179] + "…"
    label = provider(provider_id).name

    def err(kind: str, message: str) -> ProviderError:
        return ProviderError(kind, message, status=status, detail=safe_message)

    if code in ("authentication_error", "invalid_api_key", "unauthenticated") or status == 401:
        return err("unauthorized", f"{label} rejected the key. Check the key in Settings → AI.")
    if code in ("permission_error", "permission_denied") or status == 403:
        detail = f": {safe_message}" if safe_message else ""
        return err("forbidden", f"{label} did not allow this request{detail}")
    if code in (
        "subscription_sharing_usage_limit_exceeded",
        "insufficient_quota",
        "quota_exceeded",
        "rate_limit_exceeded",
        "rate_limit_error",
    ) or status in (402, 429):
        detail = f": {safe_message}" if safe_message else ""
        return err("quota", f"{label} rate limit or quota reached{detail}")
    if code in ("model_not_found", "not_found_error") or (status == 404 and model_id):
        return err("unavailable_model", f"Model “{model_id or 'selected model'}” is unavailable on {label}. Choose another model.")
    if status in (503, 529) or code == "overloaded_error":
        return err("offline", f"{label} is temporarily unavailable." + (f" {safe_message}" if safe_message else ""))
    if status in (408, 504):
        return err("timeout", f"{label} took too long to respond.")
    excerpt = sanitized_excerpt(data, 160, secrets)
    if excerpt:
        return err("http", f"{label} HTTP {status}: {excerpt}")
    return err("http", f"{label} HTTP {status}. Check access, usage limits and model availability.")


# --- Catalog parsing ---------------------------------------------------------


def _normalized_efforts(values: Any) -> tuple[str, ...]:
    names = (v.strip().lower() for v in values if isinstance(v, str)) if isinstance(values, (list, dict)) else ()
    return tuple(dict.fromkeys(name for name in names if name))


def _reasoning_of(item: dict[str, Any], caps: dict[str, Any]) -> tuple[bool, tuple[str, ...]]:
    """Whether a model thinks before it answers, and how hard it can be told to. Catalogs say it in many ways."""
    said = caps.get("reasoning")
    places: list[Any] = [source.get(name) for source in (item, caps) for name in ("supported_reasoning_efforts", "reasoning_efforts")]
    places += [said.get(name) for name in ("levels", "variants", "efforts")] if isinstance(said, dict) else [said]
    efforts = next((found for place in places if (found := _normalized_efforts(place))), ())
    is_told = said is True or item.get("reasoning") is True or isinstance(said, dict) and said.get("supported") is True
    return is_told or bool(efforts), efforts


def parse_models(data: bytes, provider_id: str) -> list[ModelDescriptor]:
    try:
        parsed = json.loads(data)
    except ValueError as exc:
        raise ProviderError("malformed", "Could not read the model catalog: it is not valid JSON.") from exc
    items = (parsed.get("data") or parsed.get("models")) if isinstance(parsed, dict) else parsed
    if not isinstance(items, list):
        raise ProviderError("malformed", "Could not read the model catalog: missing model list.")
    models: dict[str, ModelDescriptor] = {}
    for item in items:
        if not isinstance(item, dict):
            continue
        model_id = item.get("id") or item.get("name")
        model_id = model_id.strip() if isinstance(model_id, str) else ""
        if not model_id or len(model_id) > 200 or model_id in models or any(ch.isspace() or ord(ch) < 0x20 for ch in model_id):
            continue
        if "embed" in model_id.lower() or str(item.get("type")).lower() in ("embedding", "embeddings", "image", "audio"):
            continue
        caps = item["capabilities"] if isinstance(item.get("capabilities"), dict) else {}
        if caps.get("chat") is False or caps.get("supports_chat") is False:
            continue
        top = item["top_provider"] if isinstance(item.get("top_provider"), dict) else {}
        thinks, efforts = _reasoning_of(item, caps)
        limit_name = caps.get("token_limit_parameter") or item.get("token_limit_parameter")
        display = next((v for name in ("display_name", "displayName", "label") if isinstance(v := item.get(name), str) and v.strip()), model_id)
        owner = next((v for name in ("owned_by", "owned", "provider") if isinstance(v := item.get(name), str)), "")
        models[model_id] = ModelDescriptor(
            id=model_id,
            display_name=display.strip()[:120],
            owned_by=owner[:80],
            capabilities=ModelCapabilities(
                supports_image_input=bool(caps.get("image_input") or caps.get("vision") or caps.get("image")),
                supports_reasoning=thinks,
                reasoning_efforts=efforts,
                token_limit_parameter=limit_name
                if limit_name in ("max_tokens", "max_completion_tokens", "max_output_tokens")
                else "max_tokens",
                context_window=_first_int(
                    item.get("context_length"), item.get("context_window"), item.get("max_context_length"),
                    caps.get("context_window"), caps.get("context_length"), top.get("context_length"),
                ),
                max_output_tokens=_first_int(
                    item.get("max_output_tokens"), caps.get("max_output_tokens"), caps.get("max_tokens"),
                    top.get("max_completion_tokens"),
                ),
            ),
        )
    return list(models.values())


def _first_int(*values: Any) -> Optional[int]:
    for value in values:
        if isinstance(value, bool):
            continue
        if isinstance(value, int) and value > 0:
            return value
    return None


# --- Selection and inference -------------------------------------------------


@dataclass(frozen=True)
class ResolvedModel:
    provider_id: str
    provider_name: str
    kind: str
    base_url: str
    model_id: str
    display_name: str
    capabilities: ModelCapabilities
    is_custom: bool = False
    credential: Optional[SecretValue] = field(default=None, repr=False, compare=False)

    def __repr__(self) -> str:
        return (
            f"ResolvedModel(provider_id={self.provider_id!r}, provider_name={self.provider_name!r}, "
            f"kind={self.kind!r}, base_url={self.base_url!r}, model_id={self.model_id!r}, "
            f"credential=<redacted>)"
        )

    @property
    def chat_url(self) -> str:
        return chat_completions_url(self.provider_id, self.base_url)

    @property
    def models_url(self) -> str:
        return models_url(self.provider_id, self.base_url)


def build_chat_payload(
    model: ModelDescriptor | ResolvedModel,
    system: str,
    user: str,
    preferred_reasoning: str = "low",
    max_tokens: int = 2048,
) -> dict[str, Any]:
    caps = model.capabilities
    payload: dict[str, Any] = {
        "model": model.id if isinstance(model, ModelDescriptor) else model.model_id,
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ],
        caps.token_limit_parameter: caps.clamped_token_limit(max_tokens),
    }
    effort = caps.supported_reasoning_effort(preferred_reasoning)
    if effort:
        payload["reasoning_effort"] = effort
    return payload


def _text_of(content: Any) -> str:
    if isinstance(content, str):
        return content
    parts = content if isinstance(content, list) else []
    texts = (part.get("text") if isinstance(part, dict) else part for part in parts)
    return "".join(text for text in texts if isinstance(text, str))


def _tokens_of(usage: Any) -> int:
    def count(name: str) -> int:
        value = usage.get(name)
        return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else 0

    if not isinstance(usage, dict):
        return 0
    return count("total_tokens") or count("prompt_tokens") + count("completion_tokens")


# How a server wants to be asked, from the best way to the plainest. What one refused is not tried on it again.
_WAYS: tuple[dict[str, Any], ...] = (
    {"stream": True, "stream_options": {"include_usage": True}},
    {"stream": True},
    {"stream": False},
)
_refused: dict[str, int] = {}


def stream_chat(
    selection: ResolvedModel, system: str, user: str, cancel_event: Optional[Cancel] = None, max_tokens: int = 2048
) -> Iterator[Union[str, int]]:
    """The reply as it comes in: pieces of text, and the number of tokens used at its end."""
    url = selection.chat_url
    secret = selection.credential.reveal().strip() if selection.credential else ""
    headers = {**_auth(secret), "Accept": "text/event-stream, application/json"}
    payload = build_chat_payload(selection, system, user, max_tokens=max_tokens)
    silence = LOCAL_SILENCE if selection.kind == "local" else SILENCE
    while True:
        way = _refused.get(url, 0)
        body = json.dumps({**payload, **_WAYS[way]}, separators=(",", ":")).encode()
        try:
            with http_line.request("POST", url, headers, body, silence, cancel_event) as answer:
                if answer.status == 200:
                    yield from (_streamed if answer.is_stream else _whole)(answer, secret)
                    return
                said = answer.body()
        except LineError as error:
            raise _line_problem(error, selection.provider_name) from None
        if answer.status in (400, 422) and way + 1 < len(_WAYS) and b"stream" in said.lower():
            _refused[url] = way + 1
            continue
        raise classify_http_error(selection.provider_id, answer.status, said, (secret,), selection.model_id)


def _streamed(answer: http_line.Answer, secret: str) -> Iterator[Union[str, int]]:
    has_text, used, ending = False, 0, None
    for line in answer.lines():
        if not line.startswith(b"data:"):
            continue  # comments keep the line alive
        data = line[5:].strip()
        if data == b"[DONE]":
            answer.finish()
            break
        try:
            event = json.loads(data)
        except ValueError as exc:
            raise ProviderError("malformed", "The provider sent a reply that cannot be read.") from exc
        if not isinstance(event, dict):
            continue
        _check_reported(event, secret)
        used = _tokens_of(event.get("usage")) or used
        choices = event.get("choices")
        first = choices[0] if isinstance(choices, list) and choices and isinstance(choices[0], dict) else {}
        ending = first.get("finish_reason") or ending
        delta = first.get("delta")
        if text := _text_of(delta.get("content") if isinstance(delta, dict) else first.get("text")):
            has_text = has_text or not text.isspace()
            yield text
    yield used
    if not has_text:
        raise _empty_reply(ending)


def _whole(answer: http_line.Answer, secret: str) -> Iterator[Union[str, int]]:
    try:
        parsed = json.loads(answer.body())
    except ValueError as exc:
        raise ProviderError("malformed", "The provider returned a reply that was not JSON.") from exc
    if not isinstance(parsed, dict):
        raise ProviderError("malformed", "The provider returned an unexpected reply.")
    _check_reported(parsed, secret)
    choices = parsed.get("choices")
    if not isinstance(choices, list) or not choices:
        raise ProviderError("malformed", "The provider returned no choices.")
    first = choices[0] if isinstance(choices[0], dict) else {}
    message = first.get("message")
    text = _text_of(message.get("content") if isinstance(message, dict) else first.get("text"))
    if not text.strip():
        raise _empty_reply(first.get("finish_reason"))
    yield text
    yield _tokens_of(parsed.get("usage"))


def _check_reported(parsed: dict[str, Any], secret: str) -> None:
    if isinstance(parsed.get("error"), (dict, str)):
        _, message = _error_envelope(parsed)
        safe = redact(message or "The provider reported an error.", (secret,) if secret else ())[:240]
        raise ProviderError("provider_error", safe, detail=safe)


def _empty_reply(ending: Any) -> ProviderError:
    if ending == "length":
        return ProviderError("empty_reply", "The model used up its reply before it said anything. Try a faster model.")
    return ProviderError("empty_reply", "The provider returned an empty reply.")


def complete_chat(
    selection: ResolvedModel, system: str, user: str, cancel_event: Optional[Cancel] = None, max_tokens: int = 2048
) -> tuple[str, int]:
    pieces = list(stream_chat(selection, system, user, cancel_event, max_tokens))
    return "".join(p for p in pieces if isinstance(p, str)), sum(p for p in pieces if isinstance(p, int))


@dataclass(frozen=True)
class ConnectionResult:
    ok: bool
    summary: str
    detail: str
    tokens: int = 0
    kind: str = ""


_TEST_SYSTEM = (
    "You are checking a Windwake model connection. Reply with one JSON object and nothing else: "
    '{"do":"answer","text":"OK"}'
)
_TEST_USER = "Reply with the JSON object now."


class ProviderBrain:
    """Agent brain frozen to one provider, endpoint, model and credential."""

    def __init__(self, selection: ResolvedModel) -> None:
        self.selection = selection

    @property
    def is_remote(self) -> bool:
        return self.selection.kind != "local"

    def prepare(self) -> None:
        """Connects while the screen is still being read."""
        http_line.connect(self.selection.chat_url)

    def stream(self, system: str, user: str, cancel_event: Optional[Cancel] = None) -> Iterator[Union[str, int]]:
        return stream_chat(self.selection, system, user, cancel_event)


# --- Provider settings, keys, catalogs and connection tests ------------------


@dataclass
class ProviderSettings:
    provider_id: str = LOCAL
    endpoints: dict[str, str] = field(default_factory=dict)
    models: dict[str, str] = field(default_factory=dict)

    def endpoint(self, provider_id: Optional[str] = None) -> str:
        pid = provider_id or self.provider_id
        descriptor = provider(pid)
        if descriptor.fixed_base_url:
            return descriptor.default_base_url
        configured = self.endpoints.get(pid, "")
        return configured.strip() or descriptor.default_base_url

    def model_id(self, provider_id: Optional[str] = None) -> str:
        return self.models.get(provider_id or self.provider_id, "").strip()

    def to_dict(self) -> dict[str, Any]:
        return {
            "provider_id": self.provider_id,
            "endpoints": {k: v for k, v in self.endpoints.items() if isinstance(v, str)},
            "models": {k: v for k, v in self.models.items() if isinstance(v, str)},
        }

    @classmethod
    def from_dict(cls, raw: Any) -> "ProviderSettings":
        if not isinstance(raw, dict):
            return cls()
        provider_id = raw.get("provider_id")
        if provider_id not in PROVIDER_BY_ID:
            provider_id = LOCAL
        endpoints = raw.get("endpoints") if isinstance(raw.get("endpoints"), dict) else {}
        models = raw.get("models") if isinstance(raw.get("models"), dict) else {}
        valid_endpoints = {k: str(v)[:500] for k, v in endpoints.items() if k in PROVIDER_BY_ID and isinstance(v, str)}
        valid_models = {k: str(v)[:200] for k, v in models.items() if k in PROVIDER_BY_ID and isinstance(v, str)}
        return cls(provider_id=provider_id, endpoints=valid_endpoints, models=valid_models)


_ENV_KEYS: dict[str, str] = {
    OPENCODE_GO: "OPENCODE_API_KEY",
    OPENCODE_CONSOLE: "OPENCODE_API_KEY",
    OPENAI_COMPATIBLE: "WINDWAKE_CLOUD_API_KEY",
    LOCAL: "WINDWAKE_LOCAL_API_KEY",
}


class ProviderManager:
    def __init__(
        self,
        settings: Optional[ProviderSettings] = None,
        secret_store: Any = None,
        cache: Any = None,
        env: Optional[dict[str, str]] = None,
    ) -> None:
        self.settings = settings or ProviderSettings()
        self._apply_default_models()
        self.secret_store = secret_store
        self.cache = cache
        self._env = env if env is not None else dict(os.environ)
        self._session_keys: dict[str, str] = {}
        self._saved_keys: dict[str, str] = {}  # as the system's store has them; "" for none
        self._snapshots: dict[str, CatalogSnapshot] = {}
        self._disk_snapshots: dict[str, CatalogSnapshot] = {}
        self._snapshot_errors: dict[str, ProviderError] = {}
        self._lock = threading.RLock()
        self._load_cached_snapshots()

    def _apply_default_models(self) -> None:
        # Legacy macOS default for OpenCode (explicit, editable; not a fallback on failure).
        for pid in (OPENCODE_GO, OPENCODE_CONSOLE):
            self.settings.models.setdefault(pid, "deepseek-v4.1-flash")

    def _load_cached_snapshots(self) -> None:
        if self.cache is None:
            return
        for descriptor in PROVIDERS:
            try:
                snapshot = self.cache.load(descriptor.id)
            except Exception:
                snapshot = None
            if isinstance(snapshot, CatalogSnapshot) and snapshot.provider_id == descriptor.id:
                snapshot.is_from_cache = True
                self._disk_snapshots[descriptor.id] = snapshot

    # Settings and keys ------------------------------------------------------
    @property
    def provider_id(self) -> str:
        return self.settings.provider_id

    @property
    def catalog_cache(self) -> Any:
        return self.cache

    def set_provider(self, provider_id: str) -> None:
        provider(provider_id)
        self.settings.provider_id = provider_id

    def current_endpoint(self, provider_id: Optional[str] = None) -> str:
        return self.settings.endpoint(provider_id)

    def set_endpoint(self, provider_id: str, base_url: str) -> str:
        descriptor = provider(provider_id)
        if descriptor.fixed_base_url:
            normalized = descriptor.default_base_url
        else:
            normalized = validate_base_url(provider_id, base_url)
        with self._lock:
            self.settings.endpoints[provider_id] = normalized
            snapshot = self._snapshots.get(provider_id)
            if snapshot is not None and snapshot.base_url != normalized:
                self._snapshots.pop(provider_id, None)
            self._snapshot_errors.pop(provider_id, None)
        return normalized

    def selected_model_id(self, provider_id: Optional[str] = None) -> str:
        return self.settings.model_id(provider_id)

    def select_model(self, provider_id: str, model_id: str) -> None:
        provider(provider_id)
        cleaned = model_id.strip()
        if len(cleaned) > 200 or any(ch.isspace() or ord(ch) < 0x20 for ch in cleaned):
            raise ProviderError("bad_model", "Enter a model ID without spaces.")
        with self._lock:
            self.settings.models[provider_id] = cleaned

    def set_session_key(self, provider_id: str, key: str) -> None:
        provider(provider_id)
        cleaned = (key or "").strip()
        with self._lock:
            if cleaned:
                self._session_keys[provider_id] = cleaned
            else:
                self._session_keys.pop(provider_id, None)

    def clear_session_key(self, provider_id: str) -> None:
        with self._lock:
            self._session_keys.pop(provider_id, None)

    def saved_key(self, provider_id: str) -> Optional[str]:
        """The store is asked once: every question is a call to another program, and the windows ask often."""
        with self._lock:
            if provider_id not in self._saved_keys and self.secret_store is not None:
                try:
                    value = self.secret_store.load(provider_id)
                except Exception:
                    return None  # locked, perhaps; ask again next time
                self._saved_keys[provider_id] = value.strip() if isinstance(value, str) else ""
            return self._saved_keys.get(provider_id) or None

    def save_key(self, provider_id: str, key: str) -> bool:
        """Save to the OS keyring. Returns False when no keyring is available (session only)."""
        provider(provider_id)
        cleaned = (key or "").strip()
        if not cleaned:
            raise ProviderError("missing_key", "Enter a key before saving.")
        self.set_session_key(provider_id, cleaned)
        if self.secret_store is None or not getattr(self.secret_store, "available", False):
            return False
        self.secret_store.save(provider_id, cleaned)
        with self._lock:
            self._saved_keys[provider_id] = cleaned
        return True

    def remove_saved_key(self, provider_id: str) -> None:
        with self._lock:
            self._session_keys.pop(provider_id, None)
            self._saved_keys.pop(provider_id, None)
        if self.secret_store is not None:
            try:
                self.secret_store.delete(provider_id)
            except Exception as exc:
                raise ProviderError("keyring", "The key could not be removed from the system's key store.") from exc

    def key_for(self, provider_id: str) -> tuple[str, str]:
        """Return (secret, source) where source is session|saved|env|missing."""
        with self._lock:
            session = self._session_keys.get(provider_id)
        if session:
            return session, "session"
        saved = self.saved_key(provider_id)
        if saved:
            return saved, "saved"
        env_name = _ENV_KEYS.get(provider_id)
        env_value = (self._env.get(env_name, "") if env_name else "").strip()
        if env_value:
            return env_value, "env"
        return "", "missing"

    def key_status(self, provider_id: str) -> str:
        secret, source = self.key_for(provider_id)
        if secret:
            if source == "saved":
                return "saved"
            if source == "session" and self.saved_key(provider_id) == secret:
                return "saved"
            return source
        descriptor = provider(provider_id)
        if not descriptor.requires_key:
            return "not_required" if provider_id == LOCAL else "missing"
        return "missing"

    def key_is_saved(self, provider_id: str) -> bool:
        saved = self.saved_key(provider_id)
        if not saved:
            return False
        session, _ = self.key_for(provider_id)
        return bool(session) and session == saved

    def has_credential(self, provider_id: Optional[str] = None) -> bool:
        pid = provider_id or self.settings.provider_id
        descriptor = provider(pid)
        if not descriptor.requires_key:
            return True
        return bool(self.key_for(pid)[0])

    # Catalogs and selections ------------------------------------------------
    def snapshot(self, provider_id: Optional[str] = None) -> Optional[CatalogSnapshot]:
        pid = provider_id or self.settings.provider_id
        endpoint = self.current_endpoint(pid)
        with self._lock:
            snapshot = self._snapshots.get(pid)
            if snapshot is None or snapshot.base_url != endpoint:
                disk = self._disk_snapshots.get(pid)
                if disk is not None and disk.base_url == endpoint:
                    snapshot = disk
                    self._snapshots[pid] = disk
                else:
                    snapshot = None
        return snapshot

    def last_catalog_error(self, provider_id: Optional[str] = None) -> Optional[ProviderError]:
        return self._snapshot_errors.get(provider_id or self.settings.provider_id)

    def is_catalog_stale(self, provider_id: Optional[str] = None, now: Optional[float] = None) -> bool:
        snapshot = self.snapshot(provider_id)
        if snapshot is None:
            return False
        return snapshot.is_stale(now)

    def missing_selected_model_id(self, provider_id: Optional[str] = None) -> Optional[str]:
        pid = provider_id or self.settings.provider_id
        snapshot = self.snapshot(pid)
        selected = self.selected_model_id(pid)
        if snapshot is None or not selected:
            return None
        return None if snapshot.model(selected) is not None else selected

    def selected_descriptor(self, provider_id: Optional[str] = None) -> Optional[ModelDescriptor]:
        pid = provider_id or self.settings.provider_id
        selected = self.selected_model_id(pid)
        if not selected:
            return None
        snapshot = self.snapshot(pid)
        if snapshot is not None:
            found = snapshot.model(selected)
            if found is not None:
                return found
        return ModelDescriptor(
            id=selected,
            display_name=selected,
            capabilities=ModelCapabilities(supports_chat=True, supports_image_input=False, is_verified=False),
            is_custom=True,
            source_note="Manual ID · not verified in catalog",
        )

    def refresh_catalog(self, provider_id: Optional[str] = None) -> CatalogSnapshot:
        pid = provider_id or self.settings.provider_id
        try:
            snapshot = self._fetch_catalog(pid)
        except ProviderError as error:
            self._snapshot_errors[pid] = error
            raise
        with self._lock:
            self._snapshots[pid] = self._disk_snapshots[pid] = snapshot
            self._snapshot_errors.pop(pid, None)
        if self.cache is not None:
            try:
                self.cache.save(snapshot)
            except OSError:
                pass  # only a copy for the next start
        return snapshot

    def _fetch_catalog(self, pid: str) -> CatalogSnapshot:
        descriptor = provider(pid)
        base = self.current_endpoint(pid)
        url = models_url(pid, base)
        secret, _ = self.key_for(pid)
        if descriptor.requires_key and not secret:
            raise ProviderError("missing_key", f"Add a {descriptor.key_label} in Settings → AI to load models.")
        try:
            with http_line.request("GET", url, _auth(secret), silence=20.0) as answer:
                body = answer.body()
        except LineError as error:
            raise _line_problem(error, descriptor.name) from None
        if answer.status != 200:
            raise classify_http_error(pid, answer.status, body, (secret,))
        return CatalogSnapshot(pid, base, parse_models(body, pid), time.time())

    # Resolving for tasks / tests --------------------------------------------
    def resolve_for_task(self, provider_id: Optional[str] = None) -> ResolvedModel:
        pid = provider_id or self.settings.provider_id
        descriptor = provider(pid)
        base = validate_base_url(pid, self.current_endpoint(pid))
        model_id = self.selected_model_id(pid)
        if not model_id:
            raise ProviderError("missing_model", "Choose a model in Settings → AI, or refresh the catalog.")
        model = self.selected_descriptor(pid)
        if model is None:  # defensive; selected_descriptor already requires model_id
            raise ProviderError("missing_model", "Choose a model in Settings → AI.")
        secret, _ = self.key_for(pid)
        if descriptor.requires_key and not secret:
            raise ProviderError("missing_key", f"Add a {descriptor.key_label} in Settings → AI before running AI tasks.")
        _auth(secret)  # says at once when it cannot be a key
        return ResolvedModel(
            provider_id=pid,
            provider_name=descriptor.name,
            kind=descriptor.kind,
            base_url=base,
            model_id=model.id,
            display_name=model.display_name,
            capabilities=model.capabilities,
            is_custom=model.is_custom,
            credential=SecretValue(secret) if secret else None,
        )

    def brain_for_task(self, provider_id: Optional[str] = None) -> ProviderBrain:
        return ProviderBrain(self.resolve_for_task(provider_id))

    def test_connection(self, provider_id: Optional[str] = None, cancel_event: Optional[Cancel] = None) -> ConnectionResult:
        try:
            selection = self.resolve_for_task(provider_id)
            content, tokens = complete_chat(selection, _TEST_SYSTEM, _TEST_USER, cancel_event, max_tokens=512)
        except ProviderError as exc:
            return ConnectionResult(False, exc.message, exc.detail or "", 0, exc.kind)
        # Can the model answer the way Windwake needs it? Nothing of it is carried out.
        try:
            AgentPrompt.parse(content)
        except StepFormatProblem:
            summary = "Connected, but the model did not answer in the form Windwake needs. Choose another model."
            return ConnectionResult(False, summary, sanitized_excerpt(content.encode(), 160), tokens, "format")
        summary = f"Connected to {selection.provider_name} with {selection.display_name}."
        return ConnectionResult(True, summary, "", tokens, "ok")
