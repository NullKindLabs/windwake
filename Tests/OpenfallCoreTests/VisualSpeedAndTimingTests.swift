import CryptoKit
import Foundation
import OpenfallCore
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Offline behavioural tests for Part A: shared speed/retry fields on visual requests,
/// `.once` non-resend with text-only fallback, live revoke guards during credential refresh and
/// before retries, one screen switch per provider, SSE first-text hook,
/// and per-request typed endings (`answered`, `stale`, `failed`, `interrupted`).
struct VisualSpeedAndTimingTests {
  private actor ScriptedResponsesTransport: HTTPTransport {
    struct Step: Sendable {
      let statusCode: Int
      let lines: [String]
      let onRequest: (@Sendable () -> Void)?

      init(statusCode: Int, lines: [String], onRequest: (@Sendable () -> Void)? = nil) {
        self.statusCode = statusCode
        self.lines = lines
        self.onRequest = onRequest
      }
    }

    private var steps: [Step]
    private(set) var recordedRequests: [URLRequest] = []

    init(_ steps: [Step]) {
      self.steps = steps
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
      recordedRequests.append(request)
      let step = steps.isEmpty ? Step(statusCode: 500, lines: []) : steps.removeFirst()
      step.onRequest?()
      let response = HTTPURLResponse(
        url: request.url!, statusCode: step.statusCode, httpVersion: nil, headerFields: nil)!
      return (Data(step.lines.joined(separator: "\n").utf8), response)
    }

    func streamLines(for request: URLRequest) async throws -> (
      HTTPURLResponse, AsyncThrowingStream<String, Error>
    ) {
      recordedRequests.append(request)
      let step = steps.isEmpty ? Step(statusCode: 500, lines: []) : steps.removeFirst()
      step.onRequest?()
      let response = HTTPURLResponse(
        url: request.url!,
        statusCode: step.statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": step.statusCode == 200 ? "text/event-stream" : "application/json"]
      )!
      let lines = step.lines
      let stream = AsyncThrowingStream<String, Error> { continuation in
        for line in lines { continuation.yield(line) }
        continuation.finish()
      }
      return (response, stream)
    }

    func head(url: URL, userAgent: String, timeout: TimeInterval) async {}
  }

  private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    var isSet: Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
  }

  private func chatGPTSelection(modelID: String, accountID: String = "acct-a") -> ModelSelection {
    let caps = ModelCapabilities(
      supportsChat: true,
      supportsTextInput: true,
      supportsTextOutput: true,
      supportsImageInput: true,
      supportsReasoning: true,
      reasoningEfforts: ["low", "medium"],
      tokenLimitParameter: .maxOutputTokens,
      isVerified: true
    )
    let model = ModelDescriptor(
      id: modelID,
      displayName: modelID,
      provider: .chatGPT,
      transport: .responses,
      capabilities: caps
    )
    return ModelSelection(
      account: ProviderAccountRef(provider: .chatGPT, accountID: accountID, displayLabel: "Test"),
      model: model
    )
  }

  private func makeFrame(taskID: UUID) -> CapturedFrame {
    CapturedFrame(
      id: UUID(),
      capturedAt: Date(),
      source: .still,
      targetAppName: "Brave Browser",
      targetBundleID: "com.brave.Browser",
      targetWindowID: 42,
      targetDisplayID: nil,
      targetScopeKey: "window:42",
      mimeType: "image/jpeg",
      imageData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9]),
      width: 64,
      height: 64,
      detail: .low,
      isSensitiveContext: false,
      targetApproved: true,
      taskID: taskID
    )
  }

  private func authorize(
    frame: CapturedFrame,
    selection: ModelSelection,
    taskID: UUID,
    once: Bool
  ) throws -> AuthorizedVisualFrame {
    let store = VisualConsentStore()
    let policy = CapturePolicy(mode: .screenshot)
    if once {
      store.grantOnce(frame: frame, selection: selection, taskID: taskID)
    } else {
      store.grantForTask(
        taskID: taskID, selection: selection, targetScopeKey: frame.targetScopeKey)
    }
    guard case .success(let auth) = VisualUploadGate.authorize(
      frame: frame,
      policy: policy,
      selection: selection,
      consentStore: store,
      activeTaskID: taskID,
      allowedTargetApps: ["Brave Browser"]
    ) else {
      fatalError("Expected authorized frame")
    }
    if once {
      if case .success = VisualUploadGate.authorize(
        frame: frame,
        policy: policy,
        selection: selection,
        consentStore: store,
        activeTaskID: taskID,
        allowedTargetApps: ["Brave Browser"]
      ) {
        fatalError("One-time consent must not authorize a second frame")
      }
    }
    return auth
  }

  private func completedSSELines(answerJSON: String) -> [String] {
    let deltaPayload = String(
      data: try! JSONSerialization.data(withJSONObject: [
        "type": "response.output_text.delta",
        "delta": answerJSON,
      ]),
      encoding: .utf8
    )!
    let donePayload = String(
      data: try! JSONSerialization.data(withJSONObject: [
        "type": "response.completed",
        "response": [
          "status": "completed",
          "output_text": answerJSON,
          "usage": ["input_tokens": 10, "output_tokens": 5, "total_tokens": 15],
        ],
      ]),
      encoding: .utf8
    )!
    return [
      "event: response.output_text.delta",
      "data: \(deltaPayload)",
      "",
      "event: response.completed",
      "data: \(donePayload)",
      "",
    ]
  }

  private func bodyJSON(_ request: URLRequest) throws -> [String: Any] {
    try require(JSONSerialization.jsonObject(with: require(request.httpBody)) as? [String: Any])
  }

  private func requestContainsImage(_ request: URLRequest) -> Bool {
    guard let body = request.httpBody, let text = String(data: body, encoding: .utf8) else {
      return false
    }
    return text.contains("input_image") || text.contains("\"image_url\"") || text.contains("data:image/")
  }

  func textAndVisualRequestsShareSpeedFieldsAndPrefix() throws {
    let selection = chatGPTSelection(modelID: "test-speed-shared-\(UUID().uuidString)")
    let taskID = UUID()
    let frame = makeFrame(taskID: taskID)
    let auth = try authorize(frame: frame, selection: selection, taskID: taskID, once: false)
    let cacheKey = UUID().uuidString.lowercased()

    let textReq = try ResponsesRequestBuilder.request(
      instructions: AgentPrompt.system,
      user: "GOAL: Check page",
      credential: .oauthAccessToken("tok-1"),
      selection: selection,
      effort: "low",
      cacheKey: cacheKey,
      isFast: true
    )
    let visualReq = try VisualRequestBuilder.responsesRequest(
      instructions: AgentPrompt.system,
      user: "GOAL: Check page",
      visualFrame: auth,
      credential: .oauthAccessToken("tok-1"),
      selection: selection,
      effort: "low",
      cacheKey: cacheKey,
      isFast: true
    )

    let textBody = try bodyJSON(textReq)
    let visualBody = try bodyJSON(visualReq)

    expect(textBody["prompt_cache_key"] as? String == cacheKey)
    expect(visualBody["prompt_cache_key"] as? String == cacheKey)
    expect(textBody["service_tier"] as? String == "priority")
    expect(visualBody["service_tier"] as? String == "priority")
    expect((textBody["reasoning"] as? [String: String])?["effort"] == "low")
    expect((visualBody["reasoning"] as? [String: String])?["effort"] == "low")

    let textInstr = try require(textBody["instructions"] as? String)
    let visualInstr = try require(visualBody["instructions"] as? String)
    expect(visualInstr.hasPrefix(textInstr))
    expect(visualInstr == textInstr + VisualAgentPrompt.untrustedImageAddendum)
  }

  func visualRequestRetriesOnSpeedFieldRefusalAndSharesCache() async throws {
    let modelID = "test-visual-refusal-\(UUID().uuidString)"
    let selection = chatGPTSelection(modelID: modelID)
    let taskID = UUID()
    let frame = makeFrame(taskID: taskID)
    let auth = try authorize(frame: frame, selection: selection, taskID: taskID, once: false)
    expect(!auth.isOneTime)

    let transport = ScriptedResponsesTransport([
      .init(
        statusCode: 400,
        lines: [#"{"error":{"message":"Unsupported parameter: service_tier"}}"#]),
      .init(
        statusCode: 200,
        lines: completedSSELines(answerJSON: #"{"do":"answer","text":"ok"}"#)),
    ])

    let (text, tokens) = try await ProviderInference.complete(
      system: AgentPrompt.system,
      user: "GOAL: Look",
      visualFrame: auth,
      credential: .oauthAccessToken("tok-1"),
      selection: selection,
      sessionID: UUID(),
      effort: "low",
      isFast: true,
      transport: transport
    )
    expect(text.contains("ok"))
    expect(tokens == 15)

    let requests = await transport.recordedRequests
    expect(requests.count == 2)
    expect(try bodyJSON(requests[0])["service_tier"] as? String == "priority")
    expect(try bodyJSON(requests[1])["service_tier"] == nil)
    expect(requestContainsImage(requests[1]))

    // Refusal is shared with text requests too.
    let followUpText = try ResponsesRequestBuilder.request(
      instructions: AgentPrompt.system,
      user: "GOAL: Next",
      credential: .oauthAccessToken("tok-1"),
      selection: selection,
      effort: "low",
      cacheKey: UUID().uuidString.lowercased(),
      isFast: true
    )
    expect(try bodyJSON(followUpText)["service_tier"] == nil)
  }

  func onceVisualFrameIsNeverResentAfter400AndContinuesTextOnly() async throws {
    let modelID = "test-once-fallback-\(UUID().uuidString)"
    let selection = chatGPTSelection(modelID: modelID)
    let taskID = UUID()
    let frame = makeFrame(taskID: taskID)
    let auth = try authorize(frame: frame, selection: selection, taskID: taskID, once: true)
    expect(auth.isOneTime)

    let transport = ScriptedResponsesTransport([
      .init(
        statusCode: 400,
        lines: [#"{"error":{"message":"Unsupported parameter: prompt_cache_key"}}"#]),
      .init(
        statusCode: 200,
        lines: completedSSELines(answerJSON: #"{"do":"answer","text":"continued without picture"}"#)),
    ])

    let (reply, _) = try await ProviderInference.complete(
      system: AgentPrompt.system,
      user: "GOAL: One look",
      visualFrame: auth,
      credential: .oauthAccessToken("tok-1"),
      selection: selection,
      sessionID: UUID(),
      effort: "low",
      isFast: true,
      transport: transport
    )
    expect(reply.contains("continued without picture"))

    let requests = await transport.recordedRequests
    expect(requests.count == 2)
    expect(requestContainsImage(requests[0]))
    expect(!requestContainsImage(requests[1]))
    expect(try bodyJSON(requests[1])["prompt_cache_key"] == nil)
  }

  func revokeDuringCredentialRefreshAndBeforeRetryFallsBackToTextOnly() async throws {
    // 1. Revoke while credential refresh is suspended.
    let modelID1 = "test-revoke-cred-\(UUID().uuidString)"
    let sel1 = chatGPTSelection(modelID: modelID1)
    let t1 = UUID()
    let auth1 = try authorize(frame: makeFrame(taskID: t1), selection: sel1, taskID: t1, once: false)
    let allowed1 = LockedFlag(true)
    let transport1 = ScriptedResponsesTransport([
      .init(
        statusCode: 200,
        lines: completedSSELines(answerJSON: #"{"do":"answer","text":"text fallback"}"#))
    ])
    let brain = ProviderBrain(selection: sel1, transport: transport1) {
      // Simulate revocation occurring while credentials refresh.
      allowed1.set(false)
      return .oauthAccessToken("refreshed-tok")
    }
    let (reply1, _) = try await brain.reply(
      system: AgentPrompt.system,
      user: "GOAL: Check",
      visualFrame: auth1,
      canSendImage: { allowed1.isSet },
      onStage: { _ in }
    )
    expect(reply1.contains("text fallback"))
    let reqs1 = await transport1.recordedRequests
    expect(reqs1.count == 1)
    expect(!requestContainsImage(reqs1[0]))

    // 2. Revoke between HTTP 400 refusal and retry.
    let modelID2 = "test-revoke-retry-\(UUID().uuidString)"
    let sel2 = chatGPTSelection(modelID: modelID2)
    let t2 = UUID()
    let auth2 = try authorize(frame: makeFrame(taskID: t2), selection: sel2, taskID: t2, once: false)
    let allowed2 = LockedFlag(true)
    let transport2 = ScriptedResponsesTransport([
      .init(
        statusCode: 400,
        lines: [#"{"error":{"message":"Unsupported parameter: service_tier"}}"#],
        onRequest: { allowed2.set(false) }),
      .init(
        statusCode: 200,
        lines: completedSSELines(answerJSON: #"{"do":"answer","text":"retry without image"}"#)),
    ])
    let (reply2, _) = try await ProviderInference.complete(
      system: AgentPrompt.system,
      user: "GOAL: Retry safely",
      visualFrame: auth2,
      credential: .oauthAccessToken("tok-2"),
      selection: sel2,
      sessionID: UUID(),
      effort: "low",
      isFast: true,
      canSendImage: { allowed2.isSet },
      transport: transport2
    )
    expect(reply2.contains("retry without image"))
    let reqs2 = await transport2.recordedRequests
    expect(reqs2.count == 2)
    expect(requestContainsImage(reqs2[0]))
    expect(!requestContainsImage(reqs2[1]))
  }

  /// Runs `body` with defaults of its own, never the app's.
  private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let suite = "windwake.tests.screen-switch.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
  }

  private static let answersKey = "windwake.capture.visualPermissionByPerson.v1"
  private static let sharedKey = "windwake.capture.alwaysSharesWith.v1"

  private static func hash(_ raw: String) -> String {
    SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// What earlier versions stored: a hash of whoever was signed in, and "yes" or "no".
  private func carried(_ answers: [String: String], shared: String? = nil) throws -> ScreenPictureSwitches {
    var result = ScreenPictureSwitches()
    try withDefaults { defaults in
      defaults.set(answers, forKey: Self.answersKey)
      if let shared { defaults.set(shared, forKey: Self.sharedKey) }
      result = ScreenPictureSwitches.load(from: defaults)
      expect(defaults.object(forKey: Self.answersKey) == nil && defaults.object(forKey: Self.sharedKey) == nil)
      // The next start reads the same, now without the old keys.
      expect(ScreenPictureSwitches.load(from: defaults) == result)
    }
    return result
  }

  func earlierAnswersBecomeOneSwitchPerProvider() throws {
    // One person, four sign-ins, four hashes: the reason the app asked again and again.
    let raws = [
      "chatgpt:acct-email:ws|a@example.com", "chatgpt:acct-oidc:ws|iss|sub",
      "chatgpt:iss-sub:iss|sub", "chatgpt:iss-sub:iss|other",
    ]
    var answers: [String: String] = [:]
    for raw in raws { answers[Self.hash(raw)] = "yes" }
    let fourTimesYes = try carried(answers)
    expect(fourTimesYes.isOn(.chatGPT))
    expect(!fourTimesYes.isOn(.go) && !fourTimesYes.isOn(.console))

    // A single "no" wins, whatever the order of the dictionary.
    answers[Self.hash(raws[2])] = "no"
    let oneNo = try carried(answers)
    expect(!oneNo.isOn(.chatGPT))

    // The hashes of OpenCode's two plans are known, so their answers go to their own switch.
    let go = Self.hash("\(Provider.go.rawValue):default")
    let console = Self.hash("\(Provider.console.rawValue):default")
    let mixed = try carried([go: "yes", console: "no", Self.hash(raws[0]): "yes"])
    expect(mixed.isOn(.go) && !mixed.isOn(.console) && mixed.isOn(.chatGPT))
    let onlyGo = try carried([go: "yes"])
    expect(onlyGo.isOn(.go) && !onlyGo.isOn(.chatGPT))

    // The still older single account counts as a yes, but not against a "no".
    let account = ProviderAccountRef(provider: .chatGPT, accountID: "iss|client|sub")
    let shared = try carried([:], shared: account.profileKey)
    expect(shared.isOn(.chatGPT) && !shared.isOn(.go))
    let sharedGo = try carried([:], shared: ProviderAccountRef.openCodeDefault(provider: .go).profileKey)
    expect(sharedGo.isOn(.go) && !sharedGo.isOn(.chatGPT))
    let sharedAndNo = try carried([Self.hash(raws[0]): "no"], shared: account.profileKey)
    expect(!sharedAndNo.isOn(.chatGPT))
  }

  func switchIsOffUntilSetAndOutlivesRestartsAndOldAnswers() throws {
    try withDefaults { defaults in
      var switches = ScreenPictureSwitches.load(from: defaults)
      for provider in Provider.allCases { expect(!switches.isOn(provider)) }
      expect(!switches.isOn(nil))
      // Reading stores nothing: never decided stays never decided.
      expect(switches.stored.isEmpty)

      switches.set(true, for: .chatGPT)
      switches.save(to: defaults)
      switches = ScreenPictureSwitches.load(from: defaults)
      expect(switches.isOn(.chatGPT) && !switches.isOn(.go))

      // Old answers that turn up later (an older version was started again) change no switch.
      defaults.set([Self.hash("chatgpt:iss-sub:iss|sub"): "no"], forKey: Self.answersKey)
      switches = ScreenPictureSwitches.load(from: defaults)
      expect(switches.isOn(.chatGPT))
      switches.set(false, for: .chatGPT)
      switches.save(to: defaults)
      expect(!ScreenPictureSwitches.load(from: defaults).isOn(.chatGPT))
    }

    // One short line where the mode is chosen, and only when the two do not fit together.
    for mode in ObservationMode.allCases {
      let whenOff = ScreenPictureSwitches.hint(isOn: false, mode: mode)
      let whenOn = ScreenPictureSwitches.hint(isOn: true, mode: mode)
      expect((whenOff != nil) == mode.usesScreenCapture)
      expect((whenOn != nil) == !mode.usesScreenCapture)
    }
  }

  @MainActor
  func requestReasonsEndingsAndFirstTextHookWork() async throws {
    let modelID = "test-first-text-\(UUID().uuidString)"
    let selection = chatGPTSelection(modelID: modelID)
    let transport = ScriptedResponsesTransport([
      .init(
        statusCode: 200,
        lines: completedSSELines(answerJSON: #"{"do":"answer","text":"ready"}"#))
    ])

    final class Flag: @unchecked Sendable {
      private let lock = NSLock()
      private var hits = 0
      func hit() { lock.withLock { hits += 1 } }
      var count: Int { lock.withLock { hits } }
    }
    let flag = Flag()
    let (reply, _) = try await ResponseTimingHook.$onFirstTextDelta.withValue({ flag.hit() }) {
      try await ProviderInference.complete(
        system: AgentPrompt.system,
        user: "GOAL: Check",
        credential: .oauthAccessToken("tok-1"),
        selection: selection,
        sessionID: UUID(),
        transport: transport
      )
    }
    expect(reply.contains("ready"))
    expect(flag.count == 1)

    // Scripted AgentLoop task verifying reason counts, endings, summary format, and privacy.
    let world = AgentTestWorld(app: "Notes", page: "notes-1")
    world.notesWindow = "Secret Memo"
    let brain = AgentScriptedBrain(replies: [
      try! String(
        data: JSONSerialization.data(withJSONObject: [
          "steps": [
            ["do": "click", "id": 1],
            ["do": "click", "name": "Missing Item"],
          ]
        ]),
        encoding: .utf8
      )!,
      "not valid json",
      try! String(
        data: JSONSerialization.data(withJSONObject: [
          "do": "click", "id": 1, "finish": ["say": "Done", "see": ["Never Appears"]],
        ]),
        encoding: .utf8
      )!,
      try! String(
        data: JSONSerialization.data(withJSONObject: ["do": "scroll", "direction": "down"]),
        encoding: .utf8
      )!,
      try! String(
        data: JSONSerialization.data(withJSONObject: ["do": "answer", "text": "Finished secret memo."]),
        encoding: .utf8
      )!,
    ])

    let loop = AgentLoop(world: world)
    loop.start(goal: "Check Secret Memo", granted: ["Notes"], brain: brain)
    for _ in 0..<200 where loop.state.isActive {
      try await Task.sleep(for: .milliseconds(25))
    }
    expect(loop.state == .finished("Finished secret memo."))

    expect(loop.requestRecords.count == 5, "Expected 5 requests, got \(loop.requestRecords)")
    expect(loop.requestRecords[0].reason == .firstLook && loop.requestRecords[0].ending == .answered)
    expect(loop.requestRecords[1].reason == .plannedStepDropped(.missing) && loop.requestRecords[1].ending == .failed)
    expect(loop.requestRecords[2].reason == .invalidReply && loop.requestRecords[2].ending == .answered)
    expect(loop.requestRecords[3].reason == .finishNotSeen && loop.requestRecords[3].ending == .answered)
    expect((loop.requestRecords[4].reason == .answerNeedsReading || loop.requestRecords[4].reason == .stepChangedNothing)
      && loop.requestRecords[4].ending == .answered)
    expect(loop.requestRecords.allSatisfy { !$0.hadPicture })
    expect(loop.stepTimings.count >= 2)

    let summary = loop.timingSummary
    expect(summary.hasPrefix("5 requests: 1 first look"))
    expect(summary.contains("(1 wasted: 1 failed)"))
    expect(summary.contains("model "))
    expect(summary.contains("act "))
    expect(summary.contains("look "))
    for forbidden in ["Secret Memo", "New Note", "Missing Item", "Finished secret memo", "Never Appears"] {
      expect(!summary.contains(forbidden))
    }

    // A failure before sending (during credential loading) must NOT be recorded.
    let preSendFailBrain = ProviderBrain(selection: selection) {
      throw Problem("No credentials")
    }
    let preSendLoop = AgentLoop(world: AgentTestWorld(app: "Notes", page: "notes-2"))
    preSendLoop.start(goal: "Check", granted: ["Notes"], brain: preSendFailBrain)
    for _ in 0..<100 where preSendLoop.state.isActive {
      try await Task.sleep(for: .milliseconds(25))
    }
    expect(preSendLoop.requestRecords.isEmpty)
  }

  func imageRejectionRetriesTextOnlyOnBothTransportsAndRemembers() async throws {
    // 1. Responses transport: HTTP 415 rejecting image input retries text-only and remembers for this run.
    let rModelID = "test-no-img-resp-\(UUID().uuidString)"
    let rSel = chatGPTSelection(modelID: rModelID)
    let rTask = UUID()
    let rAuth = try authorize(frame: makeFrame(taskID: rTask), selection: rSel, taskID: rTask, once: false)
    let rTransport = ScriptedResponsesTransport([
      .init(statusCode: 415, lines: [#"{"error":{"message":"image input is not supported"}}"#]),
      .init(statusCode: 200, lines: completedSSELines(answerJSON: #"{"do":"answer","text":"resp text"}"#)),
    ])
    let (rReply, _) = try await ProviderInference.complete(
      system: AgentPrompt.system,
      user: "GOAL: Look",
      visualFrame: rAuth,
      credential: .oauthAccessToken("tok-r"),
      selection: rSel,
      sessionID: UUID(),
      transport: rTransport
    )
    expect(rReply.contains("resp text"))
    expect(!ImageInputSupport.isUsable(for: rModelID))
    let rReqs = await rTransport.recordedRequests
    expect(rReqs.count == 2)
    expect(requestContainsImage(rReqs[0]))
    expect(!requestContainsImage(rReqs[1]))

    // 2. Chat completions transport: HTTP 422 rejecting image input retries text-only and remembers.
    let cModelID = "test-no-img-chat-\(UUID().uuidString)"
    let cCaps = ModelCapabilities(
      supportsChat: true, supportsTextInput: true, supportsTextOutput: true,
      supportsImageInput: true, supportsReasoning: false, reasoningEfforts: [],
      tokenLimitParameter: .maxTokens, isVerified: true
    )
    let cModel = ModelDescriptor(
      id: cModelID, displayName: cModelID, provider: .go, transport: .chatCompletions, capabilities: cCaps
    )
    let cSel = ModelSelection(account: .openCodeDefault(provider: .go), model: cModel)
    let cTask = UUID()
    let cAuth = try authorize(frame: makeFrame(taskID: cTask), selection: cSel, taskID: cTask, once: false)
    let cDone = #"{"choices":[{"message":{"content":"{\"do\":\"answer\",\"text\":\"chat text\"}"},"finish_reason":"stop"}],"usage":{"total_tokens":9}}"#
    let cTransport = ScriptedResponsesTransport([
      .init(statusCode: 422, lines: [#"{"error":{"message":"invalid image_url"}}"#]),
      .init(statusCode: 200, lines: [cDone]),
    ])
    let (cReply, _) = try await ProviderInference.complete(
      system: AgentPrompt.system,
      user: "GOAL: Look",
      visualFrame: cAuth,
      credential: .apiKey("k-test"),
      selection: cSel,
      sessionID: UUID(),
      transport: cTransport
    )
    expect(cReply.contains("chat text"))
    expect(!ImageInputSupport.isUsable(for: cModelID))
    let cReqs = await cTransport.recordedRequests
    expect(cReqs.count == 2)
    expect(requestContainsImage(cReqs[0]))
    expect(!requestContainsImage(cReqs[1]))
  }

  @MainActor
  func stopWritesInterruptedRecordAndHadPictureTracksTransport() async throws {
    // 1. Stop writes exactly one `.interrupted` record before mutating run state.
    let world = AgentTestWorld(app: "Notes", page: "notes-stop")
    let sel = chatGPTSelection(modelID: "test-stop-\(UUID().uuidString)")
    let slowBrain = AgentScriptedBrain(
      replies: [#"{"do":"answer","text":"late"}"#],
      delay: .seconds(2)
    )
    let loop = AgentLoop(world: world)
    loop.start(goal: "Wait slowly", granted: ["Notes"], brain: slowBrain)
    for _ in 0..<200 where loop.state != .thinking {
      try await Task.sleep(for: .milliseconds(5))
    }
    try await Task.sleep(for: .milliseconds(30))
    loop.stop("Cancelled by user.")
    expect(loop.state == .stopped("Cancelled by user."))
    expect(loop.requestRecords.count == 1)
    expect(loop.requestRecords[0].ending == .interrupted)

    // 2. When `canSendImage` withdraws the image before transport, `onImageSent(false)` fires and
    //    `requestContainsImage` is false (so AgentLoop records `hadPicture == false`).
    let t2 = UUID()
    let auth = try authorize(
      frame: makeFrame(taskID: t2), selection: sel, taskID: t2, once: false)
    let transport = ScriptedResponsesTransport([
      .init(statusCode: 200, lines: completedSSELines(answerJSON: #"{"do":"answer","text":"words"}"#))
    ])
    final class ImageSentBox: @unchecked Sendable {
      private let lock = NSLock()
      private var values: [Bool] = []
      func append(_ v: Bool) { lock.withLock { values.append(v) } }
      var recorded: [Bool] { lock.withLock { values } }
    }
    let box = ImageSentBox()
    let (reply, _) = try await ResponseTimingHook.$onImageSent.withValue({ box.append($0) }) {
      try await ProviderInference.complete(
        system: AgentPrompt.system,
        user: "GOAL: Check chart",
        visualFrame: auth,
        credential: .oauthAccessToken("tok"),
        selection: sel,
        sessionID: UUID(),
        canSendImage: { false },
        transport: transport
      )
    }
    expect(reply.contains("words"))
    expect(box.recorded == [false])
    let sent = await transport.recordedRequests
    expect(sent.count == 1 && !requestContainsImage(sent[0]))
  }

  func all() async throws {
    print("[VisualSpeedAndTimingTests] textAndVisualRequestsShareSpeedFieldsAndPrefix"); try textAndVisualRequestsShareSpeedFieldsAndPrefix()
    print("[VisualSpeedAndTimingTests] visualRequestRetriesOnSpeedFieldRefusalAndSharesCache"); try await visualRequestRetriesOnSpeedFieldRefusalAndSharesCache()
    print("[VisualSpeedAndTimingTests] onceVisualFrameIsNeverResentAfter400AndContinuesTextOnly"); try await onceVisualFrameIsNeverResentAfter400AndContinuesTextOnly()
    print("[VisualSpeedAndTimingTests] revokeDuringCredentialRefreshAndBeforeRetryFallsBackToTextOnly"); try await revokeDuringCredentialRefreshAndBeforeRetryFallsBackToTextOnly()
    print("[VisualSpeedAndTimingTests] earlierAnswersBecomeOneSwitchPerProvider"); try earlierAnswersBecomeOneSwitchPerProvider()
    print("[VisualSpeedAndTimingTests] switchIsOffUntilSetAndOutlivesRestartsAndOldAnswers"); try switchIsOffUntilSetAndOutlivesRestartsAndOldAnswers()
    print("[VisualSpeedAndTimingTests] requestReasonsEndingsAndFirstTextHookWork"); try await requestReasonsEndingsAndFirstTextHookWork()
    print("[VisualSpeedAndTimingTests] imageRejectionRetriesTextOnlyOnBothTransportsAndRemembers"); try await imageRejectionRetriesTextOnlyOnBothTransportsAndRemembers()
    print("[VisualSpeedAndTimingTests] stopWritesInterruptedRecordAndHadPictureTracksTransport"); try await stopWritesInterruptedRecordAndHadPictureTracksTransport()
  }
}
