import Foundation

/// Runs the small model with llama.cpp in a program of its own, reachable only from this Mac and only
/// with a key made for this run. It is loaded when the user starts to speak and let go after a while
/// without questions, so that it takes no memory when it is not used.
public actor LlamaServer: LocalStepModel {
  private let runtime: URL
  private let model: URL
  private let idle: Duration
  private let session: URLSession
  private var running: (process: Process, lifeline: Pipe, base: URL, key: String)?
  private var starting: Task<Bool, Never>?
  private var isReady = false
  private var lastUse = ContinuousClock.now
  private var watcher: Task<Void, Never>?

  /// `runtime` is the folder with `llama-server`.
  public init(runtime: URL, model: URL, idle: Duration = .seconds(300)) {
    self.runtime = runtime
    self.model = model
    self.idle = idle
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 20
    configuration.connectionProxyDictionary = [:]
    session = URLSession(configuration: configuration)
  }

  public var isLoaded: Bool { isReady }
  public var processID: Int32? { running?.process.processIdentifier }

  public func prepare() async { _ = await load() }

  /// Loads the model and reads its rules once.
  public func load() async -> Bool {
    lastUse = .now
    if isReady, running?.process.isRunning == true { return true }
    if let starting { return await starting.value }
    let task = Task { await start() }
    starting = task
    let isUp = await task.value
    starting = nil
    return isUp
  }

  public func stop() {
    isReady = false
    watcher?.cancel()
    watcher = nil
    // The server goes when its lifeline is cut, and so it also goes when Windwake does.
    try? running?.lifeline.fileHandleForWriting.close()
    running = nil
  }

  private func start() async -> Bool {
    stop()
    guard let port = Self.freePort() else { return false }
    let key = UUID().uuidString
    let process = Process()
    let lifeline = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
      "-c", "\"$0\" \"$@\" </dev/null & cat >/dev/null; kill %1 2>/dev/null; sleep 2; kill -9 %1 2>/dev/null",
      runtime.appendingPathComponent("llama-server").path,
      "-m", model.path, "--host", "127.0.0.1", "--port", String(port), "-c", "16384", "-np", "1", "-ngl", "99",
      // Without these it keeps up to 8 GB of what it has read before.
      "--cache-ram", "300", "--ctx-checkpoints", "4",
      "--no-webui", "--jinja", "--no-mmproj", "--offline",
    ]
    // In the environment and not among the arguments, which every program can read.
    process.environment = ["LLAMA_API_KEY": key, "PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()]
    process.standardInput = lifeline
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    // Otherwise a program that Windwake starts later would hold the lifeline, too.
    _ = fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
    do { try process.run() } catch { return false }
    try? lifeline.fileHandleForReading.close()
    let base = URL(string: "http://127.0.0.1:\(port)")!
    running = (process, lifeline, base, key)
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline, process.isRunning, running?.key == key {
      if let (_, response) = try? await session.data(from: base.appendingPathComponent("health")),
        (response as? HTTPURLResponse)?.statusCode == 200
      {
        guard (try? await ask(system: LocalStep.system, LocalStep.user(screen: "SCREEN", request: nil), tokens: 1, format: LocalStep.schema)) != nil, running?.key == key
        else { break }
        isReady = true
        watch()
        return true
      }
      try? await Task.sleep(for: .milliseconds(80))
    }
    if running?.key == key { stop() }
    return false
  }

  private func watch() {
    lastUse = .now
    watcher = Task { [weak self, idle] in
      while !Task.isCancelled {
        try? await Task.sleep(for: min(idle, .seconds(20)))
        guard !Task.isCancelled else { return }
        await self?.stopIfIdle()
      }
    }
  }

  private func stopIfIdle() {
    if ContinuousClock.now - lastUse >= idle || running?.process.isRunning != true { stop() }
  }

  public func step(screen: String, request: String) async throws -> (text: String, confidence: Double)? {
    lastUse = .now
    guard isReady else {
      // Nobody waits for it to load: this request goes to the provider.
      if starting == nil { Task { _ = await load() } }
      return nil
    }
    do {
      return try await ask(
        system: LocalStep.system, LocalStep.user(screen: screen, request: request), tokens: 160, format: LocalStep.schema)
    } catch {
      if !Task.isCancelled, running?.process.isRunning != true { stop() }
      throw error
    }
  }

  private struct Reply: Decodable {
    struct Choice: Decodable {
      struct Message: Decodable { let content: String? }
      struct Logprobs: Decodable {
        struct Token: Decodable { let token: String; let logprob: Double }
        let content: [Token]?
      }
      let message: Message
      let logprobs: Logprobs?
      let finish_reason: String?
    }
    let choices: [Choice]
  }

  /// A whole reply, however long that takes. Waits until the model is loaded.
  public func reply(system: String, user: String, schema: String?, tokens: Int) async throws -> (text: String, confidence: Double) {
    guard await load() else { throw Problem("The model on this Mac could not be loaded.") }
    lastUse = .now
    defer { lastUse = .now }
    guard let reply = try await ask(system: system, user, tokens: tokens, format: schema)
    else { throw Problem("The reply of the model on this Mac was too long.") }
    return reply
  }

  private func ask(system: String, _ user: String, tokens: Int, format: String?) async throws -> (text: String, confidence: Double)? {
    guard let running else { return nil }
    var request = URLRequest(url: running.base.appendingPathComponent("v1/chat/completions"))
    request.httpMethod = "POST"
    request.setValue("Bearer " + running.key, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // Nothing comes back before the whole text is written.
    if tokens > 300 { request.timeoutInterval = 240 }
    var fields: [String: Any] = [
      "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
      "max_tokens": tokens, "temperature": 0, "cache_prompt": true, "logprobs": true,
      "chat_template_kwargs": ["enable_thinking": false],
    ]
    if format != nil {
      fields["response_format"] = [
        "type": "json_schema", "json_schema": ["name": "step", "strict": true, "schema": "SCHEMA"],
      ]
    }
    let body = try JSONSerialization.data(withJSONObject: fields)
    // As it is written: the model has to say what to do first, and a dictionary keeps no order.
    request.httpBody = Data(
      String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\"SCHEMA\"", with: format ?? "").utf8)
    let (data, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("The model on this Mac did not answer.") }
    guard let choice = try JSONDecoder().decode(Reply.self, from: data).choices.first else { return nil }
    if tokens > 1, choice.finish_reason == "length" { return nil }
    return (
      choice.message.content ?? "",
      Self.confidence(in: (choice.logprobs?.content ?? []).map { ($0.token, $0.logprob) })
    )
  }

  /// How sure it was of what to do and of which control. The rest of the text is form.
  static func confidence(in tokens: [(token: String, logprob: Double)]) -> Double {
    var written = ""
    var least = 1.0
    var chose = false
    for (token, logprob) in tokens {
      if token.contains(/^["\s]*[a-z0-9]/),
        written.contains(/"kind":\s*"[a-z]*$/) || written.contains(/"do":\s*"[a-z]*$/) || written.contains(/"id":\s*\d*$/)
      {
        least = min(least, exp(logprob))
        chose = true
      }
      written += token
    }
    return chose ? least : 0
  }

  private static func freePort() -> UInt16? {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard socket >= 0 else { return nil }
    defer { close(socket) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let isBound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(socket, $0, size) == 0 && getsockname(socket, $0, &size) == 0
      }
    }
    return isBound ? UInt16(bigEndian: address.sin_port) : nil
  }
}
