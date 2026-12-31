import json
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from windwake_desktop.core import http_line, providers
from windwake_desktop.core.privacy import SecretValue, redact, sanitized_excerpt
from windwake_desktop.core.providers import (
    LOCAL,
    OPENAI_COMPATIBLE,
    OPENCODE_CONSOLE,
    OPENCODE_GO,
    CatalogSnapshot,
    ModelCapabilities,
    ModelDescriptor,
    ProviderBrain,
    ProviderError,
    ProviderManager,
    ProviderSettings,
    build_chat_payload,
    chat_completions_url,
    classify_http_error,
    complete_chat,
    models_url,
    parse_models,
    validate_base_url,
)
from windwake_desktop.core.storage import CatalogCache, MemorySecretStore
from windwake_desktop.core.types import Cancel


class MockServer:
    def __init__(self):
        self.requests = []
        self.connections = 0
        self.hangs_up = False  # ends every connection after its answer, without saying so before
        self.go_on = threading.Event()
        self.mode = "ok"
        self.delay = 0.0
        self.chat_content = '{"do":"answer","text":"OK"}'
        self.tokens = 42
        self.auth_required = False
        self.expected_key = ""
        self.models_payload = {
            "data": [
                {
                    "id": "local-test-model",
                    "display_name": "Local Test Model",
                    "owned_by": "test",
                    "context_length": 8192,
                    "max_output_tokens": 1024,
                    "capabilities": {"reasoning": {"supported": True, "efforts": ["low", "high"]}},
                },
                {"id": "text-embedding-3-small"},
                {"id": "other-model"},
            ]
        }
        server = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            disable_nagle_algorithm = True

            def setup(self):
                super().setup()
                server.connections += 1

            def log_message(self, *args):
                pass

            def _stream(self, events, ending="data: [DONE]\n\n"):
                """Server-sent events in chunks. An event may be a function, which is called and sends nothing."""
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for event in [": hello\n\n", *events, ending, ""]:
                    if callable(event):
                        event()
                        continue
                    data = event if isinstance(event, str) else "data: " + json.dumps(event) + "\n\n"
                    data = data.encode()
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))

            def _send(self, status, payload, content_type="application/json"):
                body = payload.encode("utf-8") if isinstance(payload, str) else json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                server.requests.append({"method": "GET", "path": self.path, "headers": dict(self.headers), "body": None})
                if server.mode == "slow":
                    time.sleep(server.delay)
                if server.mode == "401":
                    return self._send(401, {"error": {"message": "bad key " + server.expected_key, "code": "invalid_api_key"}})
                if server.auth_required and self.headers.get("Authorization") != "Bearer " + server.expected_key:
                    return self._send(401, {"error": {"message": "missing key", "code": "authentication_error"}})
                if server.mode == "429":
                    return self._send(429, {"error": {"message": "slow down", "code": "rate_limit_exceeded"}})
                if server.mode == "500":
                    return self._send(500, "internal boom " + server.expected_key, "text/plain")
                if self.path.endswith("/models"):
                    return self._send(200, server.models_payload)
                return self._send(404, {"error": {"message": "not found"}})

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length else b""
                try:
                    parsed = json.loads(raw.decode("utf-8"))
                except Exception:
                    parsed = None
                server.requests.append({"method": "POST", "path": self.path, "headers": dict(self.headers), "body": parsed})
                self.close_connection = self.close_connection or server.hangs_up
                if server.mode in ("no-usage", "no-stream") and "stream_options" in parsed:
                    return self._send(400, {"error": {"message": "Unknown parameter: stream_options"}})
                if server.mode == "no-stream" and parsed["stream"]:
                    return self._send(422, {"detail": "stream is not supported"})
                if server.mode.startswith("sse"):
                    half = len(server.chat_content) // 2
                    texts = [server.chat_content[:half], server.chat_content[half:]]
                    events = [{"choices": [{"delta": {"content": text}}]} for text in texts]
                    if server.mode == "sse-waits":
                        events.insert(1, lambda: server.go_on.wait(5))
                    if server.mode == "sse-error":
                        events[1] = {"error": {"message": "overloaded " + server.expected_key}}
                    return self._stream([{"choices": [{"delta": {"role": "assistant"}}]}, *events, {"choices": [], "usage": {"total_tokens": 42}}])
                if server.mode == "slow":
                    time.sleep(server.delay)
                if server.mode == "401":
                    return self._send(401, {"error": {"message": "invalid api key " + server.expected_key, "type": "authentication_error"}})
                if server.mode == "429":
                    return self._send(429, {"error": {"message": "slow down", "code": "rate_limit_exceeded"}})
                if server.mode == "500":
                    return self._send(500, "internal boom " + server.expected_key, "text/plain")
                if server.mode == "empty":
                    return self._send(200, {"choices": [{"message": {"content": ""}}]})
                if server.mode == "malformed":
                    return self._send(200, "this is not json")
                if server.mode == "prose":
                    return self._send(200, {"choices": [{"message": {"content": "I think the answer is OK."}}], "usage": {"total_tokens": 5}})
                content = server.chat_content
                if parsed and isinstance(parsed.get("messages"), list):
                    last = parsed["messages"][-1].get("content", "")
                    if "Reply with the JSON object now." in last:
                        content = server.chat_content
                return self._send(
                    200,
                    {
                        "choices": [{"message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 10, "completion_tokens": server.tokens - 10, "total_tokens": server.tokens},
                    },
                )

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.httpd.handle_error = lambda *_: None  # a client that hangs up is part of the tests
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, args=(0.02,), daemon=True)
        self.thread.start()

    @property
    def base_url(self):
        return f"http://127.0.0.1:{self.port}/v1"

    def close(self):
        self.go_on.set()
        http_line.close()
        self.httpd.shutdown()
        self.httpd.server_close()


@pytest.fixture
def mock_server():
    server = MockServer()
    yield server
    server.close()


def make_manager(server, tmp_path=None, provider=LOCAL, model="local-test-model", key=None, store=None):
    settings = ProviderSettings()
    manager = ProviderManager(settings, secret_store=store, cache=CatalogCache(tmp_path / "catalogs.json") if tmp_path else None)
    manager.set_provider(provider)
    if provider == LOCAL:
        manager.set_endpoint(LOCAL, server.base_url)
    manager.select_model(provider, model)
    if key:
        manager.set_session_key(provider, key)
    return manager


def test_local_provider_full_roundtrip(mock_server, tmp_path):
    manager = make_manager(mock_server, tmp_path)
    assert manager.has_credential()
    assert manager.key_status(LOCAL) == "not_required"
    snapshot = manager.refresh_catalog()
    ids = [m.id for m in snapshot.models]
    assert ids == ["local-test-model", "other-model"]  # embedding model filtered
    model = snapshot.model("local-test-model")
    assert model.display_name == "Local Test Model"
    assert model.capabilities.context_window == 8192
    assert model.capabilities.max_output_tokens == 1024
    assert model.capabilities.supports_reasoning
    assert model.capabilities.reasoning_efforts == ("low", "high")
    request = mock_server.requests[0]
    assert request["method"] == "GET" and request["path"] == "/v1/models"
    assert "Authorization" not in request["headers"]
    assert request["headers"]["User-Agent"].startswith("Windwake-Desktop/")
    # Catalog cache roundtrip
    cached = CatalogCache(tmp_path / "catalogs.json").load(LOCAL)
    assert cached is not None and [m.id for m in cached.models] == ids

    # A new manager restores the cache without a network call.
    manager2 = make_manager(mock_server, tmp_path)
    assert len(mock_server.requests) == 1
    snap2 = manager2.snapshot()
    assert snap2 is not None and snap2.is_from_cache
    assert manager2.missing_selected_model_id() is None

    selection = manager.resolve_for_task()
    assert selection.provider_id == LOCAL and selection.kind == "local"
    assert selection.model_id == "local-test-model"
    assert selection.credential is None
    brain = manager.brain_for_task()
    assert isinstance(brain, ProviderBrain)
    *text, tokens = brain.stream("system prompt", "user prompt")
    assert "".join(text) == '{"do":"answer","text":"OK"}'
    assert tokens == 42
    post = mock_server.requests[-1]
    assert post["method"] == "POST" and post["path"] == "/v1/chat/completions"
    assert "Authorization" not in post["headers"]
    assert post["body"]["model"] == "local-test-model"
    assert post["body"]["stream"] is True and post["body"]["stream_options"] == {"include_usage": True}
    assert post["body"]["max_tokens"] == 1024  # clamped to catalog max_output_tokens
    assert post["body"]["reasoning_effort"] == "low"
    assert post["body"]["messages"] == [
        {"role": "system", "content": "system prompt"},
        {"role": "user", "content": "user prompt"},
    ]
    # Task snapshots show counts from reported usage only.
    assert manager.snapshot().is_stale(now=time.time() + 7200)


def test_local_endpoint_policy():
    assert validate_base_url(LOCAL, "http://127.0.0.1:11434/v1/") == "http://127.0.0.1:11434/v1"
    assert validate_base_url(LOCAL, "http://localhost:8000/v1") == "http://localhost:8000/v1"
    assert validate_base_url(LOCAL, "https://[::1]:8443/v1") == "https://[::1]:8443/v1"
    for bad in ("http://192.168.1.5:11434/v1", "http://example.com/v1", "https://api.openai.com/v1"):
        with pytest.raises(ProviderError) as info:
            validate_base_url(LOCAL, bad)
        assert info.value.kind == "untrusted_endpoint"
    with pytest.raises(ProviderError):
        validate_base_url(OPENAI_COMPATIBLE, "http://api.example.com/v1")
    with pytest.raises(ProviderError):
        validate_base_url(OPENAI_COMPATIBLE, "https://localhost/v1")
    with pytest.raises(ProviderError):
        validate_base_url(OPENAI_COMPATIBLE, "https://user:pw@api.example.com/v1")
    assert validate_base_url(OPENAI_COMPATIBLE, "https://api.example.com/v1/") == "https://api.example.com/v1"
    assert chat_completions_url(LOCAL, "http://127.0.0.1:11434/v1") == "http://127.0.0.1:11434/v1/chat/completions"
    assert models_url(LOCAL, "http://127.0.0.1:11434/v1") == "http://127.0.0.1:11434/v1/models"
    assert chat_completions_url(OPENCODE_GO, "https://opencode.ai/inference/go") == "https://opencode.ai/inference/go/openai/v1/chat/completions"
    assert models_url(OPENCODE_GO, "https://opencode.ai/inference/go") == "https://opencode.ai/inference/go/v1/models"
    assert chat_completions_url(OPENCODE_CONSOLE, "https://opencode.ai/inference") == "https://opencode.ai/inference/openai/v1/chat/completions"
    assert models_url(OPENCODE_CONSOLE, "https://opencode.ai/inference") == "https://opencode.ai/inference/v1/models"
    with pytest.raises(ProviderError):
        validate_base_url(OPENCODE_GO, "https://evil.example/inference/go")


def test_cloud_provider_auth_and_catalog(mock_server, tmp_path):
    # OpenCode requires a key before any catalog request is made.
    manager = ProviderManager(ProviderSettings(), secret_store=MemorySecretStore(), cache=CatalogCache(tmp_path / "c.json"))
    manager.set_provider(OPENCODE_GO)
    assert manager.current_endpoint() == "https://opencode.ai/inference/go"
    assert manager.selected_model_id() == "deepseek-v4.1-flash"
    with pytest.raises(ProviderError) as info:
        manager.refresh_catalog()
    assert info.value.kind == "missing_key"
    with pytest.raises(ProviderError) as info2:
        manager.resolve_for_task()
    assert info2.value.kind == "missing_key"

    # Custom cloud provider needs https, sends Bearer token, never logs it.
    settings = ProviderSettings(provider_id=OPENAI_COMPATIBLE, endpoints={OPENAI_COMPATIBLE: "https://api.example.com/v1"}, models={OPENAI_COMPATIBLE: "m1"})
    store = MemorySecretStore()
    manager2 = ProviderManager(settings, secret_store=store)
    manager2.set_session_key(OPENAI_COMPATIBLE, "sk-test-secret-1234567890")
    saved = manager2.save_key(OPENAI_COMPATIBLE, "sk-test-secret-1234567890")
    assert saved is True
    assert store.load(OPENAI_COMPATIBLE) == "sk-test-secret-1234567890"
    assert manager2.key_status(OPENAI_COMPATIBLE) == "saved"
    secret, source = manager2.key_for(OPENAI_COMPATIBLE)
    assert source == "session"
    assert "sk-test" not in repr(manager2.resolve_for_task())
    assert "sk-test" not in str(SecretValue("sk-test-secret-1234567890"))
    manager2.clear_session_key(OPENAI_COMPATIBLE)
    assert manager2.key_status(OPENAI_COMPATIBLE) == "saved"
    assert manager2.saved_key(OPENAI_COMPATIBLE) == "sk-test-secret-1234567890"
    manager2.remove_saved_key(OPENAI_COMPATIBLE)
    assert manager2.key_status(OPENAI_COMPATIBLE) == "missing"


def test_error_classification_and_redaction(mock_server):
    manager = make_manager(mock_server)
    selection = manager.resolve_for_task()
    mock_server.mode = "401"
    mock_server.expected_key = "sk-verysecretkey123456"
    manager.set_session_key(LOCAL, "sk-verysecretkey123456")
    selection = manager.resolve_for_task()
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "unauthorized"
    assert "sk-verysecretkey123456" not in str(info.value)
    assert "sk-verysecretkey123456" not in info.value.message
    assert "sk-verysecretkey123456" not in (info.value.detail or "")
    mock_server.mode = "429"
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "quota"
    mock_server.mode = "500"
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "http"
    assert "internal boom" in info.value.message
    assert "sk-verysecretkey123456" not in info.value.message
    mock_server.mode = "empty"
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "empty_reply"
    mock_server.mode = "malformed"
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "malformed"


def test_redaction_patterns():
    text = "Bearer abc.def.ghi sk-proj-1234567890abcd oc_sk_abcdefgh1234 access_token=supersecret {\"api_key\":\"xyz\"}"
    cleaned = redact(text, ["supersecret"])
    for leak in ("abc.def.ghi", "sk-proj-1234567890abcd", "oc_sk_abcdefgh1234", "supersecret", "xyz"):
        assert leak not in cleaned
    assert "<redacted>" in cleaned
    excerpt = sanitized_excerpt(b"Bearer tok123456 x\n" * 50, 40, ["tok123456"])
    assert "tok123456" not in excerpt and len(excerpt) <= 40


def test_no_automatic_fallback_or_model_switch(mock_server, tmp_path):
    manager = make_manager(mock_server, tmp_path)
    manager.refresh_catalog()
    # Saved model disappears from the refreshed catalog: remain selected, do not switch.
    mock_server.models_payload = {"data": [{"id": "another-model"}]}
    manager.refresh_catalog()
    assert manager.selected_model_id() == "local-test-model"
    assert manager.missing_selected_model_id() == "local-test-model"
    assert manager.snapshot().model("local-test-model") is None
    # resolve_for_task keeps the selected ID as an unverified custom ID instead of guessing.
    resolved = manager.resolve_for_task()
    assert resolved.model_id == "local-test-model" and resolved.is_custom
    # Network failure keeps provider/model selection unchanged and does not contact another provider.
    mock_server.mode = "500"
    with pytest.raises(ProviderError):
        manager.refresh_catalog()
    assert manager.provider_id == LOCAL
    assert manager.selected_model_id() == "local-test-model"


def test_network_error_and_unreachable_local_server():
    # Reserve a port then close it so nothing listens there.
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    manager = ProviderManager(ProviderSettings(provider_id=LOCAL, endpoints={LOCAL: f"http://127.0.0.1:{port}/v1"}, models={LOCAL: "m"}), env={})
    for call in (manager.refresh_catalog, lambda: complete_chat(manager.resolve_for_task(), "s", "u")):
        with pytest.raises(ProviderError) as info:
            call()
        assert info.value.kind == "network" and info.value.may_pass


def test_steps_come_in_while_the_model_still_writes(mock_server):
    mock_server.mode = "sse-waits"
    brain = make_manager(mock_server).brain_for_task()
    pieces = brain.stream("s", "u")
    first = next(pieces)
    assert first and not mock_server.go_on.is_set()
    mock_server.go_on.set()
    *rest, tokens = pieces
    assert first + "".join(rest) == mock_server.chat_content and tokens == 42


def test_one_connection_serves_a_whole_task(mock_server):
    brain = make_manager(mock_server).brain_for_task()
    brain.prepare()
    for mode in ("ok", "sse", "sse", "ok"):
        mock_server.mode = mode
        assert "".join(p for p in brain.stream("s", "u") if isinstance(p, str)) == mock_server.chat_content
    assert mock_server.connections == 1 and len(mock_server.requests) == 4


def test_a_connection_the_server_has_ended_is_made_again(mock_server):
    mock_server.hangs_up = True
    selection = make_manager(mock_server).resolve_for_task()
    for _ in range(3):
        assert complete_chat(selection, "s", "u") == (mock_server.chat_content, 42)
    assert mock_server.connections == 3 and len(mock_server.requests) == 3
    # The same when it ends only after the question was sent: asked once more, and only once.
    line = http_line._Line(http_line._origin(mock_server.base_url))
    line.answers = 1
    line.sock.shutdown(socket.SHUT_WR)
    http_line._Line.is_good, is_good = property(lambda self: True), http_line._Line.is_good
    try:
        http_line._park(line)
        assert complete_chat(selection, "s", "u")[1] == 42
    finally:
        http_line._Line.is_good = is_good


def test_a_reply_nobody_wants_any_more_does_not_spoil_the_next(mock_server):
    mock_server.mode = "sse-waits"
    brain = make_manager(mock_server).brain_for_task()
    pieces = brain.stream("s", "u")
    next(pieces)
    pieces.close()
    mock_server.mode = "sse"
    assert complete_chat(brain.selection, "s", "u") == (mock_server.chat_content, 42)
    assert mock_server.connections == 2


@pytest.mark.parametrize("mode,refusals", [("no-usage", 1), ("no-stream", 2)])
def test_servers_that_cannot_stream_are_asked_plainly(mock_server, mode, refusals):
    mock_server.mode = mode
    selection = make_manager(mock_server).resolve_for_task()
    for _ in range(2):  # the second time without trying in vain
        assert complete_chat(selection, "s", "u")[1] == 42
    assert len(mock_server.requests) == refusals + 2
    providers._refused.clear()


def test_trouble_in_the_middle_of_a_reply(mock_server):
    mock_server.mode, mock_server.expected_key = "sse-error", "sk-verysecretkey123456"
    selection = make_manager(mock_server, key=mock_server.expected_key).resolve_for_task()
    with pytest.raises(ProviderError) as info:
        complete_chat(selection, "s", "u")
    assert info.value.kind == "provider_error" and "overloaded" in str(info.value) and "verysecret" not in str(info.value)


@pytest.mark.parametrize("mode", ["slow", "sse-waits"])
def test_stop_ends_a_request_at_once(mock_server, mode):
    selection = make_manager(mock_server).resolve_for_task()
    mock_server.mode, mock_server.delay = mode, 3.0
    cancel = Cancel()
    ended = []

    def ask():
        try:
            complete_chat(selection, "s", "u", cancel)
        except ProviderError as exc:
            ended.append((exc.kind, time.monotonic()))

    thread = threading.Thread(target=ask)
    thread.start()
    while not mock_server.requests:
        time.sleep(0.01)
    time.sleep(0.1)
    called_off = time.monotonic()
    cancel.set()
    thread.join(timeout=2.0)
    assert ended and ended[0][0] == "cancelled" and ended[0][1] - called_off < 0.5


def test_connection_test_modes(mock_server):
    manager = make_manager(mock_server)
    ok = manager.test_connection()
    assert ok.ok is True
    assert "Connected to Local model" in ok.summary
    assert ok.tokens == 42
    mock_server.mode = "prose"
    bad = manager.test_connection()
    assert bad.ok is False and bad.kind == "format"
    mock_server.mode = "401"
    mock_server.expected_key = "sk-connectionsecret12345"
    manager.set_session_key(LOCAL, "sk-connectionsecret12345")
    denied = manager.test_connection()
    assert denied.ok is False and denied.kind == "unauthorized"
    assert "sk-connectionsecret12345" not in denied.summary + denied.detail
    # Missing key/model is reported without any network call.
    manager2 = ProviderManager(ProviderSettings(provider_id=OPENAI_COMPATIBLE, endpoints={OPENAI_COMPATIBLE: "https://api.example.com/v1"}), env={})
    mock_server.requests.clear()
    missing = manager2.test_connection()
    assert missing.ok is False and missing.kind == "missing_model"
    manager3 = ProviderManager(ProviderSettings(provider_id=OPENAI_COMPATIBLE, endpoints={OPENAI_COMPATIBLE: "https://api.example.com/v1"}, models={OPENAI_COMPATIBLE: "m1"}), env={})
    missing_key = manager3.test_connection()
    assert missing_key.ok is False and missing_key.kind == "missing_key"
    assert mock_server.requests == []


def test_catalog_parser_shapes_and_payload_builder():
    data = json.dumps(
        {
            "models": [
                {"id": "deepseek-v4.1-flash", "owned_by": "opencode", "context_window": 128000, "supported_reasoning_efforts": ["low", "medium", "high", "max"]},
                {"id": "vision-model", "capabilities": {"image_input": True}, "top_provider": {"context_length": 32000}},
                {"id": "bad id with spaces"},
                {"id": ""},
                {"id": "embed-1"},
            ]
        }
    ).encode()
    models = parse_models(data, OPENCODE_GO)
    assert [m.id for m in models] == ["deepseek-v4.1-flash", "vision-model"]
    assert models[0].capabilities.supports_reasoning
    assert models[0].capabilities.reasoning_efforts == ("low", "medium", "high", "max")
    assert models[1].capabilities.supports_image_input and models[1].capabilities.context_window == 32000
    with pytest.raises(ProviderError):
        parse_models(b"{}", LOCAL)
    with pytest.raises(ProviderError):
        parse_models(b"not json", LOCAL)

    caps = ModelCapabilities(
        supports_reasoning=True,
        reasoning_efforts=("low", "high"),
        token_limit_parameter="max_completion_tokens",
        max_output_tokens=500,
    )
    desc = ModelDescriptor("m", "M", capabilities=caps)
    payload = build_chat_payload(desc, "sys", "usr", preferred_reasoning="max", max_tokens=2048)
    assert payload["max_completion_tokens"] == 500
    assert payload["reasoning_effort"] == "high"
    assert "max_tokens" not in payload
    # Unknown models do not get guessed reasoning options.
    plain = build_chat_payload(ModelDescriptor("m2", "M2"), "sys", "usr")
    assert "reasoning_effort" not in plain and plain["max_tokens"] == 2048
    # No image/audio payload fields ever appear.
    assert "image_url" not in json.dumps(payload) and "input_audio" not in json.dumps(payload)


def test_classify_http_error_envelopes():
    err = classify_http_error(LOCAL, 404, b'{"error":{"message":"no such model","code":"model_not_found"}}', model_id="m")
    assert err.kind == "unavailable_model" and "m" in err.message
    err2 = classify_http_error(OPENCODE_GO, 403, b'{"error":{"message":"plan does not include this","type":"permission_error"}}')
    assert err2.kind == "forbidden" and "plan does not include this" in err2.message
    err3 = classify_http_error(OPENAI_COMPATIBLE, 503, b"")
    assert err3.kind == "offline"


def test_the_key_store_is_asked_once_and_a_failed_removal_is_told():
    asked = []

    class Store:
        available = True

        def load(self, provider_id):
            asked.append(provider_id)
            return "sk-saved-0123456789"

        def delete(self, provider_id):
            raise OSError("locked")

    manager = ProviderManager(ProviderSettings(provider_id=OPENAI_COMPATIBLE), secret_store=Store(), env={})
    for _ in range(3):
        assert manager.key_status(OPENAI_COMPATIBLE) == "saved"
    assert asked == [OPENAI_COMPATIBLE]
    with pytest.raises(ProviderError, match="could not be removed"):
        manager.remove_saved_key(OPENAI_COMPATIBLE)
