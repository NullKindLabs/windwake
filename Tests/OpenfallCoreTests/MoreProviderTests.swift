import Foundation
@testable import OpenfallCore

/// Answers in order and keeps what it was asked.
private final class Script: HTTPTransport, @unchecked Sendable {
  struct Answer { var status = 200; var type = "text/event-stream"; let lines: [String] }
  private let lock = NSLock()
  private var answers: [Answer]
  private(set) var asked: [URLRequest] = []
  init(_ answers: Answer...) { self.answers = answers }

  private func next(_ request: URLRequest) -> (HTTPURLResponse, [String]) {
    lock.withLock {
      asked.append(request)
      let answer = answers.isEmpty ? Answer(status: 500, lines: ["{}"]) : answers.removeFirst()
      let head = HTTPURLResponse(
        url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: ["Content-Type": answer.type])!
      return (head, answer.lines)
    }
  }
  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (head, lines) = next(request)
    return (Data(lines.joined(separator: "\n").utf8), head)
  }
  func streamLines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
    try await streamLines(for: request, limits: .default, onEvent: nil)
  }
  func streamLines(for request: URLRequest, limits: HTTPStreamLimits, onEvent: (@Sendable (HTTPTransportEvent) -> Void)?)
    async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>)
  {
    let (head, lines) = next(request)
    return (head, AsyncThrowingStream { for line in lines { $0.yield(line) }; $0.finish() })
  }
  func head(url: URL, userAgent: String, timeout: TimeInterval) async {}

  func body(_ index: Int) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: asked[index].httpBody ?? Data())) as? [String: Any] ?? [:]
  }
}

/// The providers that are asked with a key of the user, and their own servers.
struct MoreProviderTests {
  private let key = "sk-test_1234567890abcdef"
  private var takesKey: [Provider] { Provider.allCases.filter { $0.place != nil } }

  func all() async throws {
    try sendsTheKeyToItsOwnerOnly()
    try readsAddressesOfServers()
    try await asksServerOnThisMac()
    try await streamsAnthropic()
    try await tellsWhatWentWrongInAnthropicStream()
    try await asksOpenAILikeChatGPT()
    try await leavesOutWhatIsTurnedDown()
    try readsTheirLists()
    try await countsTheirCost()
    try await onlyThisMacShutsThemAll()
  }

  private func selection(_ provider: Provider, _ id: String = "model-\(UUID().uuidString)", efforts: [String] = [])
    -> ModelSelection
  {
    let account = provider == .own
      ? OwnServer.account(OwnServer.usual[0].address) : ProviderAccountRef(provider: provider, accountID: "default")
    return ModelSelection(
      account: account,
      model: ModelDescriptor(
        id: id, displayName: id, provider: provider,
        capabilities: ModelCapabilities(supportsReasoning: !efforts.isEmpty, reasoningEfforts: efforts)))
  }

  private func request(_ selection: ModelSelection, key: String? = nil) throws -> URLRequest {
    let key = ProviderCredential.apiKey(key ?? self.key)
    return selection.model.transport == .responses
      ? try ResponsesRequestBuilder.request(instructions: "s", user: "u", credential: key, selection: selection)
      : try Planner.completionRequest(
        system: "s", user: "u", credential: key, selection: selection, sessionID: UUID(), stream: true)
  }

  private func sendsTheKeyToItsOwnerOnly() throws {
    let hosts: [Provider: String] = [
      .openAI: "api.openai.com", .anthropic: "api.anthropic.com", .gemini: "generativelanguage.googleapis.com",
      .openRouter: "openrouter.ai", .groq: "api.groq.com", .mistral: "api.mistral.ai", .deepSeek: "api.deepseek.com",
    ]
    expect(Set(hosts.keys) == Set(takesKey))
    for provider in takesKey {
      let sent = try request(selection(provider))
      expect(sent.url?.scheme == "https" && sent.url?.host() == hosts[provider], "\(provider)")
      let isAnthropic = provider == .anthropic
      expect(sent.value(forHTTPHeaderField: "Authorization") == (isAnthropic ? nil : "Bearer " + key))
      expect(sent.value(forHTTPHeaderField: "x-api-key") == (isAnthropic ? key : nil))
      expect((sent.value(forHTTPHeaderField: "anthropic-version") != nil) == isAnthropic)
      expect(sent.value(forHTTPHeaderField: "x-opencode-session") == nil, "that is for OpenCode")
      expect(throws: Problem.self) { _ = try request(selection(provider), key: " ") }
      for other in takesKey where hosts[other] != hosts[provider] {
        expect(!TrustedEndpointPolicy.isTrusted(url: sent.url!, for: other), "\(provider) is not \(other)")
      }
      expect(TrustedEndpointPolicy.isKnownPlace(sent.url!) && TrustedEndpointPolicy.isTrusted(url: provider.modelsURL, for: provider))
      let twin = URL(string: "https://\(hosts[provider]!).evil.example/v1/models")!
      expect(!TrustedEndpointPolicy.isTrusted(url: twin, for: provider) && !TrustedEndpointPolicy.isKnownPlace(twin))
    }
    // Old choices keep their names.
    expect(Provider(rawValue: "OpenCode Go") == .go && Provider(rawValue: "ChatGPT") == .chatGPT)
    expect(Provider.go.keyName == Provider.console.keyName && Set(takesKey.map(\.keyName)).count == takesKey.count)
  }

  private func readsAddressesOfServers() throws {
    let good = [
      "localhost:1234": "http://localhost:1234/v1", " http://127.0.0.1:11434/ ": "http://127.0.0.1:11434/v1",
      "https://ai.example.com/v1/chat/completions": "https://ai.example.com/v1", "ai.example.com": "https://ai.example.com/v1",
      "https://AI.example.com/openai/v1/": "https://ai.example.com/openai/v1", "http://[::1]:8080": "http://[::1]:8080/v1",
    ]
    for (typed, address) in good {
      let read = try OwnServer.address(from: typed)
      expect(read == address, "\(typed): \(read)")
      expect(try OwnServer.address(from: read) == read, "one spelling")
    }
    for typed in [
      "", "http://ai.example.com/v1", "http://192.168.1.4:11434", "ftp://localhost", "https://me:secret@ai.example.com",
      "https://ai.example.com/v1?key=1", "http://localhost.evil.example:1234", "localhost:99999", "file:///etc/hosts",
    ] { expect(throws: Problem.self) { _ = try OwnServer.address(from: typed) } }
    let here = OwnServer.account("http://127.0.0.1:11434/v1")
    expect(here.isOnThisMac && here.displayLabel == "Ollama" && here.planLabel == "On this Mac")
    let away = OwnServer.account("https://ai.example.com/v1")
    expect(!away.isOnThisMac && away.displayLabel == "ai.example.com" && away.profileKey != here.profileKey)
    expect(TrustedEndpointPolicy.isTrusted(url: away.modelsURL, for: away))
    expect(!TrustedEndpointPolicy.isTrusted(url: away.modelsURL, for: here))
    expect(!TrustedEndpointPolicy.isTrusted(url: URL(string: "https://ai.example.com/v2/models")!, for: away))
  }

  private func asksServerOnThisMac() async throws {
    let chosen = selection(.own)
    let server = Script(
      .init(lines: [#"data: {"choices":[{"delta":{"content":"hello"}}]}"#, "data: [DONE]"]),
      .init(type: "application/json", lines: [#"{"data":[{"id":"nomic-embed-text"},{"id":"qwen4:8b"}]}"#]))
    let (text, _) = try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
      try await Planner.complete(
        system: "s", user: "u", credential: .apiKey(""), selection: chosen, sessionID: UUID(), transport: server)
    }
    expect(text == "hello")
    let asked = server.asked[0]
    expect(asked.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
    expect(asked.value(forHTTPHeaderField: "Authorization") == nil, "it wants no key")
    expect(asked.timeoutInterval == 300, "it may have to read the model from disk first")
    let list = await ModelCatalogLoader(transport: server).load(account: chosen.account, credential: nil)
    expect(server.asked[1].url?.absoluteString == "http://127.0.0.1:11434/v1/models")
    expect(list.snapshot?.models.map(\.id) == ["qwen4:8b"], "\(String(describing: list.error))")
    expect(try request(chosen, key: "secret-key").value(forHTTPHeaderField: "Authorization") == "Bearer secret-key")
  }

  private func streamsAnthropic() async throws {
    let chosen = selection(.anthropic, efforts: ["low", "medium", "high"])
    let server = Script(.init(lines: [
      "event: message_start",
      #"data: {"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":80,"output_tokens":1}}}"#,
      "", "event: ping", #"data: {"type":"ping"}"#,
      #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
      #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"not for you"}}"#,
      #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hel"}}"#,
      #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"lo"}}"#,
      #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}"#,
      #"data: {"type":"message_stop"}"#,
    ]))
    let pieces = LockedPieces()
    let (text, tokens) = try await ResponseTimingHook.$onTextDelta.withValue({ pieces.add($0) }) {
      try await Planner.complete(
        system: "s", user: "u", credential: .apiKey(key), selection: chosen, sessionID: UUID(), transport: server)
    }
    expect(text == "Hello" && pieces.all == ["Hel", "lo"], "piece by piece, and only what is meant to be read")
    expect(tokens == 112, "\(tokens)")
    let body = server.body(0)
    expect(body["stream"] as? Bool == true && body["stream_options"] == nil && body["max_tokens"] as? Int == 4096)
    expect((body["output_config"] as? [String: Any])?["effort"] as? String == "low")
    let system = (body["system"] as? [[String: Any]])?.first
    expect(system?["text"] as? String == "s" && system?["cache_control"] != nil)
  }

  private func tellsWhatWentWrongInAnthropicStream() async throws {
    func run(_ lines: String...) async -> String {
      let server = Script(.init(lines: lines))
      do {
        _ = try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
          try await Planner.complete(
            system: "s", user: "u", credential: .apiKey(key), selection: selection(.anthropic), sessionID: UUID(),
            transport: server)
        }
        return "nothing"
      } catch { return error.localizedDescription }
    }
    let half = #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"half"}}"#
    let cut = await run(half, #"data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#)
    expect(cut.contains("cut off"), cut)
    let refused = await run(half, #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#)
    expect(refused.contains("refused"), refused)
    let busy = await run(#"data: {"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#)
    expect(busy.contains("Anthropic"), busy)
    let empty = await run(#"data: {"type":"message_stop"}"#)
    expect(empty == "Empty response.", empty)
  }

  private func asksOpenAILikeChatGPT() async throws {
    let chosen = selection(.openAI)
    let done = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"yes"}]}],"usage":{"input_tokens":5,"output_tokens":2,"total_tokens":7}}}"#
    let server = Script(.init(lines: ["event: response.completed", done, ""]), .init(status: 401, type: "application/json", lines: ["{}"]))
    let (text, tokens) = try await ProviderInference.complete(
      system: "s", user: "u", credential: .apiKey(key), selection: chosen, sessionID: UUID(), isFast: true, transport: server)
    expect(text == "yes" && tokens == 7)
    let body = server.body(0)
    expect(body["service_tier"] == nil, "with a key, faster would cost more")
    expect(body["prompt_cache_key"] != nil && (body["reasoning"] as? [String: Any])?["effort"] as? String == "low")
    do {
      _ = try await ProviderInference.complete(
        system: "s", user: "u", credential: .apiKey(key), selection: chosen, sessionID: UUID(), transport: server)
      expect(false, "401")
    } catch {
      let said = error.localizedDescription
      expect(said.contains("OpenAI") && !said.contains("ChatGPT") && !said.contains(key), said)
    }
  }

  private func leavesOutWhatIsTurnedDown() async throws {
    let chosen = selection(.gemini, efforts: ["low", "high"])
    let ok = Script.Answer(lines: [#"data: {"choices":[{"delta":{"content":"ok"}}]}"#, "data: [DONE]"])
    let server = Script(
      .init(status: 422, type: "application/json", lines: [#"{"error":{"message":"stream_options: extra fields not permitted"}}"#]), ok,
      .init(status: 400, type: "application/json", lines: [#"{"error":{"message":"reasoning_effort is not supported"}}"#]), ok, ok)
    for _ in 0..<3 {
      let (text, _) = try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
        try await Planner.complete(
          system: "s", user: "u", credential: .apiKey(key), selection: chosen, sessionID: UUID(), transport: server)
      }
      expect(text == "ok")
    }
    expect(server.asked.count == 5, "each is found out once")
    expect(server.body(0)["stream_options"] != nil && server.body(1)["stream_options"] == nil)
    expect(server.body(1)["reasoning_effort"] as? String == "low" && server.body(3)["reasoning_effort"] == nil)
    expect(server.body(4)["reasoning_effort"] == nil && server.body(4)["stream_options"] == nil)
  }

  private func readsTheirLists() throws {
    func read(_ provider: Provider, _ json: String) throws -> [ModelDescriptor] {
      try ModelCatalogParser.parse(data: Data(json.utf8), provider: provider)
    }
    let claude = try read(.anthropic, #"""
      {"data":[{"type":"model","id":"claude-x","display_name":"Claude X","max_input_tokens":1000000,"max_tokens":128000,
      "capabilities":{"image_input":{"supported":true},"effort":{"supported":true,"low":{"supported":true},
      "high":{"supported":true},"max":{"supported":false},"xhigh":null},"thinking":{"supported":true}}}]}
      """#)[0]
    expect(claude.displayName == "Claude X" && claude.transport == .messages && claude.capabilities.supportsImageInput)
    expect(claude.capabilities.reasoningEfforts == ["low", "high"] && claude.capabilities.maxOutputTokens == 128_000)
    expect(claude.capabilities.contextWindow == 1_000_000)
    let open = try read(.openRouter, #"""
      {"data":[{"id":"some/model","name":"Some: Model","created":5,"context_length":100,
      "architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"top_provider":{"max_completion_tokens":50},
      "pricing":{"prompt":"0.000004","completion":"0.00002","input_cache_read":"0.0000002"},"reasoning":{"supported_efforts":["high","low"]}},
      {"id":"some/painter","architecture":{"input_modalities":["text"],"output_modalities":["image"]}}]}
      """#)
    expect(open.count == 1 && open[0].capabilities.supportsImageInput && open[0].capabilities.maxOutputTokens == 50)
    expect(open[0].capabilities.reasoningEfforts == ["low", "high"])
    expect(abs(ModelPrice.of(ModelSelection(account: .init(provider: .openRouter, accountID: "default"), model: open[0]))
      .price.cost(of: TokenUse(input: 1_000_000, output: 1_000_000)) - 24) < 1e-9)
    let deep = try read(.deepSeek, #"""
      {"object":"list","data":[{"id":"deepseek-flash","name":"DeepSeek-V4.1-Flash","context_window":1048576,"max_output_tokens":393216,
      "input_modalities":["text","image"],"output_modalities":["text"],"effort":{"supported_levels":["low","high","max"],"default_level":"high"}}]}
      """#)[0]
    expect(deep.capabilities.supportsImageInput && deep.capabilities.supportedReasoningEffort(preferred: "low") == "low")
    let mistral = try read(.mistral, #"""
      {"data":[{"id":"mistral-large-4","max_context_length":32768,"capabilities":{"completion_chat":true,"vision":true}},
      {"id":"mistral-embed","capabilities":{"completion_chat":false}},{"id":"mistral-ocr-4","capabilities":{"completion_chat":true}}]}
      """#)
    expect(mistral.map(\.id) == ["mistral-large-4"] && mistral[0].capabilities.contextWindow == 32768)
    let openAI = try read(.openAI, #"""
      {"data":[{"id":"gpt-4o","created":1},{"id":"gpt-6-sol","created":9},{"id":"whisper-1","created":3},{"id":"gpt-image-2","created":8},
      {"id":"text-embedding-3-large","created":2},{"id":"gpt-realtime","created":7},{"id":"gpt-4o-mini-tts","created":4},{"id":"gpt-3.5-turbo","created":0}]}
      """#)
    expect(openAI.map(\.id) == ["gpt-6-sol", "gpt-4o", "gpt-3.5-turbo"], "\(openAI.map(\.id))")
    expect(openAI[0].transport == .responses && openAI[0].capabilities.supportsImageInput && !openAI[2].capabilities.supportsImageInput)
    let gemini = try read(.gemini, #"{"data":[{"id":"models/gemini-4-neon"},{"id":"models/gemini-embedding-2"},{"id":"models/imagen-5"}]}"#)
    expect(gemini.map(\.id) == ["gemini-4-neon"] && gemini[0].capabilities.supportedReasoningEffort(preferred: "low") == "low")
    let groq = try read(.groq, #"{"data":[{"id":"openai/gpt-oss-120b","context_window":131072,"max_completion_tokens":65536},{"id":"whisper-large-v3"},{"id":"llama-4-scout-17b-instruct"}]}"#)
    expect(groq.count == 2 && groq[0].capabilities.tokenLimitParameter == .maxCompletionTokens)
    expect(groq[0].capabilities.maxOutputTokens == 65536 && groq[1].capabilities.supportsImageInput)
    // One saved by an older version has no price.
    let old = try JSONDecoder().decode(ModelDescriptor.self, from: JSONEncoder().encode(groq[0]))
    expect(old == groq[0] && old.price == nil)
  }

  private func countsTheirCost() async throws {
    let spending = Spending()
    spending.setLimit(3, plansCount: false)
    spending.begin(with: nil) { _ in }
    let use = TokenUse(input: 1_000_000, output: 0)
    _ = try await spending.metered(selection(.openAI, "gpt-6-sol"), sent: 10) { @Sendable in (1, use) }
    expect(abs(spending.day.paid - 2.5) < 1e-9 && spending.day.planned == 0, "a key is paid for by use")
    for _ in 0..<3 { _ = try await spending.metered(selection(.own), sent: 10) { @Sendable in (1, use) } }
    expect(abs(spending.day.paid - 2.5) < 1e-9 && !spending.day.isGuess && spending.day.tokens == 4_000_000)
    _ = try await spending.metered(selection(.openAI, "gpt-6-sol"), sent: 10) { @Sendable in (1, use) }
    expect(throws: SpendingLimitReached.self) { try spending.check(.groq) }
    _ = try await spending.metered(selection(.own), sent: 10) { @Sendable in (1, use) }
  }

  private func onlyThisMacShutsThemAll() async throws {
    let gate = CloudGate.shared
    gate.set(isClosed: true)
    defer { gate.set(isClosed: false) }
    let away = OwnServer.account("https://private-ai.example.com/v1")
    for url in takesKey.flatMap({ [$0.inferenceURL, $0.modelsURL] }) + [away.modelsURL] {
      expect(throws: Problem.self) { try gate.check(url) }
    }
    try gate.check(OwnServer.account(OwnServer.usual[0].address).modelsURL)
    try gate.check(URL(string: "https://example.com"))
  }
}

private final class LockedPieces: @unchecked Sendable {
  private let lock = NSLock()
  private var pieces: [String] = []
  func add(_ piece: String) { lock.withLock { pieces.append(piece) } }
  var all: [String] { lock.withLock { pieces } }
}
