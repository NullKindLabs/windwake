import CoreGraphics
import Foundation
@testable import OpenfallCore

@MainActor private final class StreamFakeWorld: AgentWorld {
  var screen: ScreenState
  var observeCount = 0
  var performed: [AgentStep] = []
  var outcomes: [StepOutcome] = []
  var streamedShapes: [(id: String, shape: SketchShape)] = []
  var removedDrawIDs: [String] = []
  var clearCount = 0
  var clearedExcept: String?
  var finishedDrawIDs: [String] = []
  var apps: [String] = ["Notes", "Safari", "Calendar", "Calculator"]
  var streamsSketch: Bool
  var canvas: CGSize = CGSize(width: 1000, height: 625)
  var nextPerformHook: ((AgentStep) async throws -> Void)?
  var onObserve: ((Int) -> Void)?
  var sawNextIsPlanned: [Bool] = []
  var lastPlannedTargetCheck: ((ScreenState) -> Int?)?
  var lastFinishCheck: ((ScreenState) -> Bool)?
  private var lastOutcome: StepOutcome?

  init(screen: ScreenState = ScreenState(app: "Notes", window: "Doc", lines: [
    .control(ScreenControl(id: 1, kind: .button, label: "Info")),
    .control(ScreenControl(id: 2, kind: .field, label: "Title")),
    .control(ScreenControl(id: 3, kind: .button, label: "Send")),
    .control(ScreenControl(id: 4, kind: .button, label: "Delete")),
    .control(ScreenControl(id: 5, kind: .tab, label: "Overview")),
    .control(ScreenControl(id: 6, kind: .checkbox, label: "Pinned")),
    .control(ScreenControl(id: 7, kind: .link, label: "Docs")),
    .control(ScreenControl(id: 8, kind: .menu, label: "Actions")),
  ]), streamsSketch: Bool = false) {
    self.screen = screen
    self.streamsSketch = streamsSketch
  }

  func resolveApp(_ name: String) -> String? {
    apps.first { $0.lowercased() == name.lowercased() }
  }


  func installedApps() -> [String] { apps }

  func observe() async throws -> ScreenState {
    observeCount += 1
    onObserve?(observeCount)
    return screen
  }

  func setNextIsPlanned(_ isPlanned: Bool) {
    sawNextIsPlanned.append(isPlanned)
  }

  func setPlannedTargetCheck(_ check: ((ScreenState) -> Int?)?) {
    if let check { lastPlannedTargetCheck = check }
  }

  func setFinishCheck(_ check: ((ScreenState) -> Bool)?) {
    if let check { lastFinishCheck = check }
  }

  func takeOutcome() -> StepOutcome? {
    defer { lastOutcome = nil }
    return lastOutcome
  }

  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    if let hook = nextPerformHook {
      try await hook(step)
    }
    performed.append(step)
    if !outcomes.isEmpty {
      lastOutcome = outcomes.removeFirst()
    } else if step.isScreenless {
      lastOutcome = StepOutcome(moved: nil, note: "Placed.", didWork: true)
    } else {
      lastOutcome = StepOutcome(moved: true, note: nil, didWork: true)
    }
  }

  func addSketch(_ shapes: [SketchShape], to id: String) {
    for shape in shapes { streamedShapes.append((id, shape)) }
  }

  func removeSketch(_ id: String) {
    removedDrawIDs.append(id)
  }

  func clearSketch(except id: String?) {
    clearCount += 1
    clearedExcept = id
  }

  func finishSketch(_ id: String) async -> ScreenToolResult {
    finishedDrawIDs.append(id)
    return ScreenToolResult(isDone: true, text: "Drawn.")
  }
}

/// Deterministic scripted brain that lets a test feed reply chunks one at a time while waiting
/// for `AgentLoop` to act before emitting the next chunk.
private final class ScriptedStreamBrain: AgentBrain, @unchecked Sendable {
  struct Turn {
    let run: @Sendable () async throws -> (String, tokens: Int)
  }

  private let lock = NSLock()
  private var turns: [Turn]
  private(set) var calls: [(system: String, user: String)] = []
  var takesItsTime: Bool { true }

  init(_ turns: [Turn]) {
    self.turns = turns
  }

  func reply(system: String, user: String) async throws -> (String, tokens: Int) {
    let turn: Turn = lock.withLock {
      calls.append((system, user))
      guard !turns.isEmpty else {
        return Turn { ("{\"do\":\"answer\",\"text\":\"done\"}", 10) }
      }
      return turns.removeFirst()
    }
    return try await turn.run()
  }
}

private final class Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    await withCheckedContinuation { cont in
      let immediate: Bool = lock.withLock {
        if isOpen { return true }
        waiters.append(cont)
        return false
      }
      if immediate { cont.resume() }
    }
  }

  func open() {
    let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
      guard !isOpen else { return [] }
      isOpen = true
      let list = waiters
      waiters.removeAll()
      return list
    }
    for w in pending { w.resume() }
  }
}

private final class StreamCaptureHookSpy: VisualCaptureHook, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var calls: Int { lock.withLock { count } }
  func beginVisualSession(id: UUID) {}
  func endVisualSession(id: UUID) {}
  func endTask(taskID: UUID, reason: String) async {}
  func prepareVisualContext(
    for screen: ScreenState, goal: String, taskID: UUID,
    selection: ModelSelection?, allowedApps: Set<String>
  ) async -> VisualHookOutcome {
    lock.withLock { count += 1 }
    return .none
  }
  func confirmUploadStillAllowed(
    frame: AuthorizedVisualFrame, screen: ScreenState, taskID: UUID,
    selection: ModelSelection?, allowedApps: Set<String>
  ) -> Bool { true }
  func imageSendGuard(
    frame: AuthorizedVisualFrame, screen: ScreenState, taskID: UUID,
    selection: ModelSelection?, allowedApps: Set<String>
  ) -> (@Sendable () -> Bool)? { nil }
}

private final class FakeChatStreamTransport: HTTPTransport, @unchecked Sendable {
  let statusCode: Int
  let headers: [String: String]
  let lines: [String]
  private(set) var lastBody: Data?

  init(statusCode: Int = 200, headers: [String: String] = ["Content-Type": "text/event-stream"], lines: [String]) {
    self.statusCode = statusCode
    self.headers = headers
    self.lines = lines
  }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    lastBody = request.httpBody
    let body = Data(lines.joined(separator: "\n").utf8)
    let resp = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: headers)!
    return (body, resp)
  }

  func streamLines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
    try await streamLines(for: request, limits: .default, onEvent: nil)
  }

  func streamLines(
    for request: URLRequest,
    limits: HTTPStreamLimits,
    onEvent: (@Sendable (HTTPTransportEvent) -> Void)?
  ) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
    lastBody = request.httpBody
    let resp = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: headers)!
    let lines = self.lines
    let stream = AsyncThrowingStream<String, Error> { cont in
      for line in lines { cont.yield(line) }
      cont.finish()
    }
    return (resp, stream)
  }

  func head(url: URL, userAgent: String, timeout: TimeInterval) async {}
}

struct StreamTests {
  func all() async throws {
    try parsesArrangeAndDrawSteps()
    try promptIncludesNewGuidanceAndCanvas()
    try policyAllowsArrangeDrawAndRefusesBlocked()
    try replyStreamMatchesParsePlanForEverySplit()
    try replyStreamHandlesFencesEscapesDrawAndOrderRules()
    try chatCompletionsSSEStreamsDeltas()
    try await chatCompletionsFetchStreamAndPictureStream()
    try await chatCompletionsStreamOptionsRetryErrorAndLength()
    try await oneTimeFrameNeverResentOnStreamOptionsRefusal()
    try await visualTextFallbackIsMeteredOnceNotTwice()
    try await lengthCutOffMetersWastedUsageAndDoesNotClaimNothingExecuted()
    try rateLimitClassificationPreservesQuota()
    try mixedArrangeLookupReminderSplitsIntoThreeJobs()

    try await screenlessGoalAlwaysObservesFirstAndFinishesLocally()
    try await screenlessFinishUsesResultWithoutExtraRequest()
    try await partialArrangeReportsWorkedAndFailedAndIsUnsureInChain()
    try await screenlessArrangeDrawRecordedOnceAfterFailure()
    try await streamedDrawSkippedWhenTaskAlreadyCompletedDraw()
    try await brokenReplyLeavesNoHalfDrawing()
    try await stopLeavesNoHalfDrawing()
    try await clearAfterStreamedShapesKeepsTheNewDrawing()
    try await failedArrangeNotDedupedAndNewTaskAllowsRepeat()
    try await streamRunsFirstStepBeforeReplyEnds()
    try await streamRunsDrawShapesIncrementallyBeforeStepCloses()
    try await drawShapesHeldBackWhenEarlierStepPendingOrNeedsApproval()
    try await speechGrowingGoalRevisionBlocksEarlyStepAndStreamedDraw()
    try await streamAbortWithoutStaleDoesNotHang()
    try await streamBrokenReplyKeepsExecutedAndAsksNext()
    try await streamCorrectionDropsUnbegunAndRecordsBegun()
    try await streamStopDropsUnbegun()
    try await additionDuringStreamPreventsPrematureAnswerOrFinish()
    try await arrangeFollowedByClickObservesFreshScreen()
    try await arrangeFollowedByReplyWithoutFinishObservesFreshScreen()
    try await arrangeNeedsApprovalLikeOpen()
    try await streamRiskyStepWaitsForFullReplyAndApproval()
    try await buttonsWaitEvenWithApprovalsOffWhileSafeControlsRunEarly()
    try await streamChainGateHoldsEarlyExecution()
    try await shortRateLimitWaitsShowsNoteAndContinues()
    try await retryDoesNotFireAfterStepRan()
    try await secondParallelAttemptCannotWinAfterFirstActed()
    try await worldFinishAndPlannedTargetHooksWired()
  }

  // MARK: - Point 1: Parsing & Prompt

  private func parsesArrangeAndDrawSteps() throws {
    let arrangeJSON = #"{"do":"arrange","windows":[{"app":"Notes","at":"left"},{"app":"Safari","window":"Docs","at":"right"},{"at":[10,20,30,40]}]}"#
    let (arrangeStep, _) = try AgentPrompt.parse(arrangeJSON)
    expect(
      arrangeStep == .arrange(.these([
        WindowPlacement(app: "Notes", window: nil, place: .left),
        WindowPlacement(app: "Safari", window: "Docs", place: .right),
        WindowPlacement(app: nil, window: nil, place: .part(CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))),
      ])))

    for pattern in WindowArrangement.Pattern.allCases {
      let (step, _) = try AgentPrompt.parse(#"{"do":"arrange","all":"\#(pattern.rawValue)"}"#)
      expect(step == .arrange(.all(pattern)))
    }

    let places: [(String, WindowPlacement.Place)] = [
      ("left", .left), ("right", .right), ("top", .top), ("bottom", .bottom),
      ("topLeft", .topLeft), ("topRight", .topRight), ("bottomLeft", .bottomLeft),
      ("bottomRight", .bottomRight), ("leftThird", .leftThird), ("middleThird", .middleThird),
      ("rightThird", .rightThird), ("full", .full), ("center", .center),
    ]
    for (name, expected) in places {
      let (step, _) = try AgentPrompt.parse(#"{"do":"arrange","windows":[{"at":"\#(name)"}]}"#)
      expect(step == .arrange(.these([WindowPlacement(app: nil, place: expected)])))
    }

    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"arrange","all":"diagonal"}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"arrange","all":"columns","windows":[{"at":"left"}]}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"arrange","windows":[{"at":[90,0,20,50]}]}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"arrange","windows":[]}"#) }

    let drawJSON = ##"{"do":"draw","shapes":[{"t":"line","p":[0,0,100,100],"c":"red"},{"t":"curve","p":[1,2,3,4,5,6]},{"t":"box","p":[10,20,30,40],"c":"#112233","fill":true},{"t":"oval","p":[50,50,20,20]},{"t":"arrow","p":[0,0,50,50]},{"t":"text","p":[10,10],"s":"Hello","h":30}]}"##
    let (drawStep, _) = try AgentPrompt.parse(drawJSON)
    expect(
      drawStep == .draw([
        SketchShape(.line([CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)]), color: "red"),
        SketchShape(.curve([CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 5, y: 6)])),
        SketchShape(.box(CGRect(x: 10, y: 20, width: 30, height: 40)), color: "#112233", isFilled: true),
        SketchShape(.oval(CGRect(x: 50, y: 50, width: 20, height: 20))),
        SketchShape(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 50, y: 50))),
        SketchShape(.text("Hello", at: CGPoint(x: 10, y: 10), height: 30)),
      ], clear: false))

    let (clearStep, _) = try AgentPrompt.parse(#"{"do":"draw","clear":true}"#)
    expect(clearStep == .draw([], clear: true))

    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"draw","shapes":[]}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"draw","shapes":[{"t":"box","p":[0,0,-5,10]}]}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"draw","shapes":[{"t":"text","p":[0,0],"s":""}]}"#) }
    expect(throws: Problem.self) { _ = try AgentPrompt.parse(#"{"do":"draw","shapes":[{"t":"line","p":[0,0,1]}]}"#) }

    // Screenless plan accepts finish with `say` and NO `see`.
    let screenlessPlan = try AgentPrompt.parsePlan(#"{"do":"draw","clear":true,"finish":{"say":"Cleared the sketch."}}"#)
    expect(screenlessPlan.finish == PlannedFinish(say: "Cleared the sketch.", see: []))
    // Normal step still requires `see`.
    let normalPlan = try AgentPrompt.parsePlan(#"{"do":"click","id":1,"finish":{"say":"Done."}}"#)
    expect(normalPlan.finish == nil)
  }

  private func promptIncludesNewGuidanceAndCanvas() throws {
    let sys = AgentPrompt.system
    expect(sys.contains(#""do":"arrange""#))
    expect(sys.contains(#""do":"draw""#))
    expect(sys.contains("never open an app or make a tool for that"))
    expect(sys.contains("do not try it with another app"))
    let user = AgentPrompt.user(
      goal: "Draw a house",
      history: [],
      notes: [],
      screen: ScreenState(app: ScreenState.noApp, window: "", lines: []),
      text: "(nothing readable)",
      canvas: CGSize(width: 1000, height: 562))
    expect(user.contains("CANVAS: 1000x562"))
  }

  // MARK: - Point 2: Policy & Permissions

  private func policyAllowsArrangeDrawAndRefusesBlocked() throws {
    let ungranted = ScreenState(app: "Notes", window: "N", lines: [])
    let blocked = ScreenState(app: "Terminal", window: "zsh", lines: [])
    expect(AgentPolicy.decide(.draw([SketchShape(.box(CGRect(x: 0, y: 0, width: 10, height: 10)))]), on: ungranted, goal: "draw", granted: [], approvals: .all) == .allow)
    expect(AgentPolicy.decide(.arrange(.these([WindowPlacement(app: "Notes", place: .left)])), on: ungranted, goal: "arrange", granted: [], approvals: .all) == .allow)
    expect(AgentPolicy.decide(.arrange(.all(.columns)), on: ungranted, goal: "tile", granted: [], approvals: .all) == .allow)
    if case .refuse = AgentPolicy.decide(.arrange(.these([WindowPlacement(app: "Terminal", place: .left)])), on: ungranted, goal: "arrange", granted: [], approvals: .all) {
      // expected
    } else {
      fatalError("Blocked app placement must be refused")
    }
    if case .refuse = AgentPolicy.decide(.arrange(.these([WindowPlacement(app: nil, place: .left)])), on: blocked, goal: "arrange", granted: [], approvals: .all) {
      // expected
    } else {
      fatalError("Blocked front app placement must be refused")
    }
    expect(!AgentStep.draw([], clear: true).isOneShotSideEffect(on: ungranted))
    expect(!AgentStep.arrange(.all(.grid)).isOneShotSideEffect(on: ungranted))
  }

  // MARK: - Point 4: ReplyStream

  private func replyStreamMatchesParsePlanForEverySplit() throws {
    let replies = [
      #"{"do":"open","app":"Notes"}"#,
      #"{"do":"type","id":2,"text":"hello \"world\" {not:a} [brace] \\ end","submit":false}"#,
      #"```json"# + "\n" + #"{"steps":[{"do":"arrange","windows":[{"app":"Notes","at":"left"},{"app":"Safari","at":"right"}]},{"do":"draw","shapes":[{"t":"box","p":[10,10,100,80],"c":"blue"},{"t":"text","p":[20,30],"s":"A {box} \"hi\"","h":20}]}],"finish":{"say":"All set."}}"# + "\n```",
      #"{"steps":[{"do":"open","app":"Notes"},{"do":"url","text":"https://example.com"},{"do":"click","name":"Search","expect":{"host":"example.com"}}]}"#,
      #"{"steps":[{"do":"show","id":1,"text":"Point here","wait":false},{"do":"answer","text":"See it"}]}"#,
      #"{"steps":[{"do":"answer","text":"Only me"},{"do":"open","app":"Notes"}]}"#,
    ]
    for raw in replies {
      let expected = try AgentPrompt.parsePlan(raw)
      // Split at EVERY single-scalar boundary (worst case for escapes/fences/keys).
      var oneChar = ReplyStream(id: "t1")
      var items: [AgentPlan.Item] = []
      for scalar in raw.unicodeScalars {
        for event in oneChar.feed(String(scalar)) {
          if case .step(_, let item, _) = event { items.append(item) }
          if case .unsure = event { fatalError("Unexpected unsure for valid reply: \(raw)") }
        }
      }
      let endEvents = oneChar.finish()
      expect(endEvents.isEmpty, "Unexpected EOF event for: \(raw)")
      expect(items == expected.items, "Single-scalar stream mismatch for: \(raw)")

      // Also test every single 2-way split point.
      let chars = Array(raw)
      for cut in 0...chars.count {
        var stream = ReplyStream(id: "t2")
        var got: [AgentPlan.Item] = []
        let left = String(chars[..<cut])
        let right = String(chars[cut...])
        for event in stream.feed(left) + stream.feed(right) + stream.finish() {
          if case .step(_, let item, _) = event { got.append(item) }
          if case .unsure = event { fatalError("Unexpected unsure at cut \(cut) for: \(raw)") }
        }
        expect(got == expected.items, "Split mismatch at \(cut) for: \(raw)")
      }
    }
  }

  private func replyStreamHandlesFencesEscapesDrawAndOrderRules() throws {
    // Draw shapes emit BEFORE the draw step object closes.
    var s = ReplyStream(id: "d1")
    let part1 = #"{"do":"draw","clear":true,"shapes":[{"t":"box","p":[10,10,50,50]}"#
    let e1 = s.feed(part1)
    expect(e1.count == 1)
    if case .drawShape(0, "d1-s0", _) = e1[0] {} else { fatalError("Expected drawShape before step closed") }

    let e2 = s.feed(#",{"t":"text","p":[5,5],"s":"a\\"},{"t":"oval","p":[1,2,3,4]}]}"#)
    expect(e2.filter { if case .drawShape = $0 { true } else { false } }.count == 2)
    expect(e2.contains { if case .step(0, _, _) = $0 { true } else { false } })

    // The older drawings go when the step is complete, wherever it says so.
    var late = ReplyStream(id: "late")
    let lateEvents = late.feed(#"{"do":"draw","shapes":[{"t":"box","p":[0,0,10,10]}],"clear":true}"#)
    expect(lateEvents.count == 2 && lateEvents.last == .step(index: 0, item: .now(.draw([SketchShape(.box(CGRect(x: 0, y: 0, width: 10, height: 10)))], clear: true)), note: nil))

    // Shapes appearing BEFORE "do":"draw" still emit once "do":"draw" closes.
    var reordered = ReplyStream(id: "re")
    let reEvents = reordered.feed(#"{"shapes":[{"t":"oval","p":[1,2,3,4]}],"do":"draw"}"#)
    expect(reEvents.contains { if case .drawShape = $0 { true } else { false } })
    expect(reEvents.contains { if case .step = $0 { true } else { false } })

    // Escaped backslash right before closing quote across chunks.
    var esc = ReplyStream(id: "esc")
    let evA = esc.feed(#"{"do":"type","id":1,"text":"path\\"#)
    expect(evA.isEmpty)
    let evB = esc.feed(#""}"#)
    expect(evB.count == 1)
    if case .step(0, .now(.type(id: 1, text: "path\\", submit: false)), _) = evB[0] {} else {
      fatalError("Expected escaped backslash to decode cleanly, got \(evB)")
    }

    // More than maxBatch (8) steps becomes unsure.
    var tooMany = ReplyStream(id: "big")
    let nine = #"{"steps":["# + Array(repeating: #"{"do":"draw","clear":true}"#, count: 9).joined(separator: ",") + "]}"
    let bigEvents = tooMany.feed(nine)
    expect(bigEvents.contains { if case .unsure = $0 { true } else { false } })
  }

  // MARK: - Point 5: Chat Completions SSE + Point 6: 429

  private func chatCompletionsSSEStreamsDeltas() throws {
    var parser = Planner.ChatCompletionsSSEParser()
    expect(try parser.feed(line: ": keepalive") == nil)
    expect(try parser.feed(line: #"data: {"choices":[{"delta":{"content":"{\"do\":"}}]}"#) == "{\"do\":")
    expect(try parser.feed(line: #"data: {"choices":[{"delta":{"content":"\"wait\"}"}}],"usage":{"total_tokens":42}}"#) == "\"wait\"}")
    expect(try parser.feed(line: "data: [DONE]") == nil)
    let done = try parser.finish()
    expect(done.text == #"{"do":"wait"}"#)
    expect(done.tokens == 42)
  }

  private func chatCompletionsFetchStreamAndPictureStream() async throws {
    let selection = Planner.legacyDefaultSelection(for: .go)
    let transport = FakeChatStreamTransport(lines: [
      #"data: {"choices":[{"delta":{"content":"{\"do\":\"draw\","}}]}"#,
      #"data: {"choices":[{"delta":{"content":"\"clear\":true}"}}],"usage":{"total_tokens":19}}"#,
      "data: [DONE]",
    ])
    let deltas = LockList()
    let (text, tokens) = try await ResponseTimingHook.$onTextDelta.withValue({ deltas.append($0) }) {
      try await Planner.complete(
        system: "sys", user: "usr", credential: .apiKey("oc_test_key"),
        selection: selection, sessionID: UUID(), transport: transport)
    }
    expect(text == #"{"do":"draw","clear":true}"#)
    expect(tokens == 19)
    expect(deltas.all == [#"{"do":"draw","#, #""clear":true}"#])
    if let body = transport.lastBody,
      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      expect(obj["stream"] as? Bool == true)
    } else {
      fatalError("Expected stream:true in chat completions request body")
    }

    // Plain JSON fallback still works when server ignores stream:true.
    let jsonTransport = FakeChatStreamTransport(
      headers: ["Content-Type": "application/json"],
      lines: [#"{"choices":[{"message":{"content":"{\"do\":\"wait\"}"}}],"usage":{"total_tokens":7}}"#])
    let jsonDeltas = LockList()
    let (jText, jTokens) = try await ResponseTimingHook.$onTextDelta.withValue({ jsonDeltas.append($0) }) {
      try await Planner.complete(
        system: "sys", user: "usr", credential: .apiKey("oc_test_key"),
        selection: selection, sessionID: UUID(), transport: jsonTransport)
    }
    expect(jText == #"{"do":"wait"}"#)
    expect(jTokens == 7)
    expect(jsonDeltas.all == [#"{"do":"wait"}"#])
  }

  private func chatCompletionsStreamOptionsRetryErrorAndLength() async throws {
    StreamOptionsSupport.resetForTests()
    defer { StreamOptionsSupport.resetForTests() }

    // 1. Sends stream_options; 400 naming stream_options retries once without and remembers.
    let seq = SequenceChatStreamTransport([
      (400, ["Content-Type": "application/json"], [#"{"error":{"message":"Unknown parameter: stream_options"}}"#]),
      (200, ["Content-Type": "text/event-stream"], [
        #"data: {"choices":[{"delta":{"content":"{\"do\":\"wait\"}"}}]}"#,
        "data: [DONE]",
      ]),
    ])
    let selection = Planner.legacyDefaultSelection(for: .go)
    let (text, _) = try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
      try await Planner.complete(
        system: "sys", user: "usr", credential: .apiKey("oc_test_key"),
        selection: selection, sessionID: UUID(), transport: seq)
    }
    expect(text == #"{"do":"wait"}"#)
    expect(seq.bodies.count == 2)
    let firstObj = try JSONSerialization.jsonObject(with: seq.bodies[0]) as? [String: Any]
    let secondObj = try JSONSerialization.jsonObject(with: seq.bodies[1]) as? [String: Any]
    expect(firstObj?["stream_options"] != nil, "Expected stream_options on first attempt")
    expect(secondObj?["stream_options"] == nil, "Expected stream_options omitted on retry")
    expect(!StreamOptionsSupport.isUsable(for: selection.modelID))

    // 2. Error chunk in SSE stream throws through ProviderHTTPErrorClassifier with redaction.
    let secret = "oc_secret_999"
    var errParser = Planner.ChatCompletionsSSEParser(provider: .go, modelID: "m", secrets: [secret])
    expect(throws: Problem.self) {
      _ = try errParser.feed(line: #"data: {"error":{"message":"Boom \#(secret)","code":"server_error"}}"#)
    }

    // 3. finish_reason:"length" is rejected as incomplete.
    var lenParser = Planner.ChatCompletionsSSEParser()
    _ = try lenParser.feed(line: #"data: {"choices":[{"delta":{"content":"{\"do\":\"wa"},"finish_reason":"length"}]}"#)
    expect(throws: Problem.self) { _ = try lenParser.finish() }
  }

  private func mixedArrangeLookupReminderSplitsIntoThreeJobs() throws {
    let request = "put Notes on the left, tell me the weather in Paris and remind me at five to call Ana"
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tz = TimeZone(identifier: "UTC")!
    var parser = JobLineParser(request: request, timeZone: tz)
    let lines = [
      #"{"id":1,"w":"1-5","k":"screen","g":"put Notes on the left"}"#,
      #"{"id":2,"w":"6-11","q":"weather in Paris"}"#,
      #"{"id":3,"w":"12-19","t":"reminder","title":"call Ana"}"#,
      #"{"end":true}"#,
    ]
    var parsed: [PlannedJob] = []
    for line in lines {
      let batch = parser.feed(Data((line + "\n").utf8))
      parsed.append(contentsOf: batch.jobs)
    }
    let outcome = JobPlanValidator.validate(
      parsed, request: request, now: now, timeZone: tz, installedApps: ["Notes"])
    guard case .jobs(let jobs) = outcome else {
      fatalError("Expected 3 parallel jobs, got \(outcome)")
    }
    expect(jobs.count == 3)
    expect(jobs[0].job.work == .screen)
    expect(jobs[0].job.needs.isEmpty && jobs[0].job.after.isEmpty)
    if case .lookup(let q) = jobs[1].job.work {
      expect(q.lowercased().contains("paris"))
    } else { fatalError("Expected lookup job") }
    if case .tool(.reminder(let title, _, _)) = jobs[2].job.work {
      expect(title.lowercased().contains("ana"))
    } else { fatalError("Expected reminder job") }
    // Ensure JobPrompt still explicitly permits splitting mixed requests.
    expect(JobPrompt.system.contains("mixes arranging windows or drawing with other tasks"))
  }

  private func rateLimitClassificationPreservesQuota() throws {
    let quotaData = Data(#"{"error":{"code":"insufficient_quota","message":"No quota left"}}"#.utf8)
    expect(
      ProviderHTTPErrorClassifier.classify(
        statusCode: 429, data: quotaData, provider: .chatGPT, retryAfterHeader: "3")
        == .quotaExhausted(.chatGPT, "No quota left"))

    let rateData = Data(#"{"error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#.utf8)
    expect(
      ProviderHTTPErrorClassifier.classify(
        statusCode: 429, data: rateData, provider: .chatGPT, retryAfterHeader: "4")
        == .rateLimited(.chatGPT, retryAfter: 4, detail: "Slow down"))
    expect(
      CatalogError.rateLimited(.chatGPT, retryAfter: 4, detail: "Slow down").errorDescription
        == "ChatGPT is busy, going on in a moment.")

    // > 20s Retry-After stays quotaExhausted.
    expect(
      ProviderHTTPErrorClassifier.classify(
        statusCode: 429, data: rateData, provider: .chatGPT, retryAfterHeader: "25")
        == .quotaExhausted(.chatGPT, "Slow down"))

    // No Retry-After and no short retry prose preserves existing TransportTests expectation.
    expect(
      ProviderHTTPErrorClassifier.classify(
        statusCode: 429, data: rateData, provider: .chatGPT)
        == .quotaExhausted(.chatGPT, "Slow down"))

    // Prose hint <= 20s maps to rateLimited.
    let proseData = Data(#"{"error":{"code":"rate_limit_exceeded","message":"Please try again in 2.5s"}}"#.utf8)
    expect(
      ProviderHTTPErrorClassifier.classify(
        statusCode: 429, data: proseData, provider: .chatGPT)
        == .rateLimited(.chatGPT, retryAfter: 2.5, detail: "Please try again in 2.5s"))
  }

  // MARK: - Loop Integration Tests

  @MainActor private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 {
      if condition() { return }
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(2))
    }
  }

  @MainActor private func screenlessGoalAlwaysObservesFirstAndFinishesLocally() async throws {
    let world = StreamFakeWorld()
    let loop = AgentLoop(world: world)
    loop.approvals = { .all }
    let brain = ScriptedStreamBrain([
      .init { (#"{"do":"draw","shapes":[{"t":"box","p":[10,10,100,100]}],"finish":{"say":"Drew a box."}}"#, 12) }
    ])
    loop.start(goal: "Circle the total", granted: [], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(loop.state == .finished("Drew a box."))
    expect(world.observeCount == 1, "Must always observe first (A1), got \(world.observeCount)")
    expect(brain.calls.count == 1, "Screenless finish needs no second request")
    expect(world.performed.count == 1)
  }

  @MainActor private func screenlessFinishUsesResultWithoutExtraRequest() async throws {
    let world = StreamFakeWorld()
    world.outcomes = [StepOutcome(moved: nil, note: "Calendar refused the smaller size.", didWork: false)]
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init { (#"{"do":"arrange","windows":[{"app":"Calendar","at":"left"}],"finish":{"say":"Calendar is on the left."}}"#, 15) }
    ])
    loop.start(goal: "Arrange windows side by side", granted: ["Calendar"], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(loop.state == .stopped("Calendar refused the smaller size."), "\(loop.state)")
    expect(brain.calls.count == 1)
  }

  // MARK: - Round 3 Regression Tests (1-10)

  private func makeOneTimeChatAuth(modelID: String, once: Bool) throws -> (ModelSelection, AuthorizedVisualFrame) {
    let caps = ModelCapabilities(
      supportsChat: true, supportsTextInput: true, supportsTextOutput: true,
      supportsImageInput: true, supportsReasoning: false, reasoningEfforts: [],
      tokenLimitParameter: .maxTokens, isVerified: true)
    let model = ModelDescriptor(
      id: modelID, displayName: modelID, provider: .go, transport: .chatCompletions, capabilities: caps)
    let selection = ModelSelection(account: .openCodeDefault(provider: .go), model: model)
    let raw = CapturedFrame(
      source: .still, targetAppName: "Notes", targetScopeKey: "notes-doc", mimeType: "image/jpeg",
      imageData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]), width: 64, height: 64, detail: .low, taskID: UUID())
    let auth = AuthorizedVisualFrame(frame: raw, selection: selection, authorizedAt: Date(), isOneTime: once)
    return (selection, auth)
  }

  private func oneTimeFrameNeverResentOnStreamOptionsRefusal() async throws {
    StreamOptionsSupport.resetForTests()
    defer { StreamOptionsSupport.resetForTests() }
    let modelID = "test-once-stream-opts-\(UUID().uuidString)"
    let (selection, auth) = try makeOneTimeChatAuth(modelID: modelID, once: true)
    let transport = SequenceChatStreamTransport([
      (400, ["Content-Type": "application/json"], [#"{"error":{"message":"Unknown parameter: stream_options"}}"#]),
      (200, ["Content-Type": "text/event-stream"], [
        #"data: {"choices":[{"delta":{"content":"{\"do\":\"answer\",\"text\":\"text-only\"}"}}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}"#,
        "data: [DONE]",
      ]),
    ])
    let imageFlags = LockList()
    let (text, _) = try await ResponseTimingHook.$onImageSent.withValue({ imageFlags.append($0 ? "true" : "false") }) {
      try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
        try await VisualRequestBuilder.complete(
          system: "sys", user: "usr", visualFrame: auth, credential: .apiKey("oc_test_key"),
          selection: selection, sessionID: UUID(), transport: transport)
      }
    }
    expect(text.contains("text-only"))
    expect(transport.bodies.count == 2)
    let firstBody = String(data: transport.bodies[0], encoding: .utf8) ?? ""
    let secondBody = String(data: transport.bodies[1], encoding: .utf8) ?? ""
    expect(firstBody.contains("image_url"), "First request should carry the image")
    expect(!secondBody.contains("image_url"), "One-time frame must NEVER be resent after stream_options 400")
    expect(imageFlags.all == ["true", "false"])
  }

  private func visualTextFallbackIsMeteredOnceNotTwice() async throws {
    let modelID = "test-meter-once-\(UUID().uuidString)"
    let (selection, auth) = try makeOneTimeChatAuth(modelID: modelID, once: false)
    Spending.shared.begin(with: nil, onChange: { _ in })
    Spending.shared.setLimit(nil, plansCount: false)
    let beforeReplies = Spending.shared.day.replies
    let transport = SequenceChatStreamTransport([
      (200, ["Content-Type": "text/event-stream"], [
        #"data: {"choices":[{"delta":{"content":"{\"do\":\"answer\",\"text\":\"ok\"}"}}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}"#,
        "data: [DONE]",
      ]),
    ])
    let (text, _) = try await ResponseTimingHook.$onTextDelta.withValue({ _ in }) {
      try await VisualRequestBuilder.complete(
        system: "sys", user: "usr", visualFrame: auth, credential: .apiKey("oc_test_key"),
        selection: selection, sessionID: UUID(), canSendImage: { false }, transport: transport)
    }
    expect(text.contains("ok"))
    let deltaReplies = Spending.shared.day.replies - beforeReplies
    expect(deltaReplies == 1, "Fallback to text-only must be metered ONCE, not twice (got \(deltaReplies))")
  }

  private func lengthCutOffMetersWastedUsageAndDoesNotClaimNothingExecuted() async throws {
    Spending.shared.begin(with: nil, onChange: { _ in })
    Spending.shared.setLimit(nil, plansCount: false)
    let beforeTokens = Spending.shared.day.tokens
    let selection = Planner.legacyDefaultSelection(for: .go)
    let transport = FakeChatStreamTransport(lines: [
      #"data: {"choices":[{"delta":{"content":"{\"do\":\"draw\","}}]}"#,
      #"data: {"choices":[{"delta":{},"finish_reason":"length"}],"usage":{"prompt_tokens":100,"completion_tokens":23,"total_tokens":123}}"#,
      "data: [DONE]",
    ])
    var req = URLRequest(url: URL(string: "https://example.invalid/chat/completions")!)
    req.httpMethod = "POST"
    req.httpBody = Data("{}".utf8)
    do {
      _ = try await Planner.fetchStream(req, selection, secrets: [], transport: transport)
      fatalError("Expected length cut-off error")
    } catch let error as Problem {
      expect(error.localizedDescription == "Response was cut off (length limit).")
      expect(!error.localizedDescription.lowercased().contains("nothing was executed"))
    }
    let deltaTokens = Spending.shared.day.tokens - beforeTokens
    expect(deltaTokens == 123, "Length cut-off usage must be metered via wasted (got delta \(deltaTokens))")
  }

  @MainActor private func partialArrangeReportsWorkedAndFailedAndIsUnsureInChain() async throws {
    // 1. Standalone partial arrange stops (not .finished) and reports both worked and failed.
    let world = StreamFakeWorld()
    world.outcomes = [
      StepOutcome(moved: nil, note: "Moved Notes to the left.", didWork: true),
      StepOutcome(moved: nil, note: "Calendar refused the smaller size.", didWork: false),
    ]
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init { (#"{"steps":[{"do":"arrange","windows":[{"app":"Notes","at":"left"}]},{"do":"arrange","windows":[{"app":"Calendar","at":"right"}]}],"finish":{"say":"All placed."}}"#, 15) }
    ])
    loop.start(goal: "Arrange Notes and Calendar", granted: ["Notes", "Calendar"], brain: brain)
    await waitUntil { !loop.state.isActive }
    if case .stopped(let msg) = loop.state {
      expect(msg.contains("Moved Notes to the left."))
      expect(msg.contains("Calendar refused the smaller size."))
    } else {
      fatalError("Partial arrange must stop honestly, got \(loop.state)")
    }

    // 2. In a chain, partial arrange returns .unsure, all-failed returns .failed.
    let chainWorld = StreamFakeWorld()
    chainWorld.outcomes = [
      StepOutcome(moved: nil, note: "Moved Notes to the left.", didWork: true),
      StepOutcome(moved: nil, note: "Calendar failed.", didWork: false),
    ]
    let chainLoop = AgentLoop(world: chainWorld)
    chainLoop.approvals = { Approvals(everyday: false, serious: true) }
    chainLoop.beginChain(goal: "Arrange")
    let partialEnding = await chainLoop.runPart(
      ChainPart(id: 1, goal: "Arrange both"),
      brain: ScriptedStreamBrain([
        .init { (#"{"steps":[{"do":"arrange","windows":[{"app":"Notes","at":"left"}]},{"do":"arrange","windows":[{"app":"Calendar","at":"right"}]}],"finish":{"say":"All placed."}}"#, 15) }
      ]))
    if case .unsure(let msg) = partialEnding {
      expect(msg.contains("Moved Notes to the left.") && msg.contains("Calendar failed."))
    } else {
      fatalError("Partial arrange chain part must be .unsure, got \(partialEnding)")
    }

    chainWorld.outcomes = [StepOutcome(moved: nil, note: "Calendar failed.", didWork: false)]
    let failedEnding = await chainLoop.runPart(
      ChainPart(id: 1, goal: "Arrange Calendar"),
      brain: ScriptedStreamBrain([
        .init { (#"{"do":"arrange","windows":[{"app":"Calendar","at":"left"}],"finish":{"say":"Done."}}"#, 10) }
      ]))
    expect(failedEnding == .failed("Calendar failed."))
  }

  @MainActor private func streamedDrawSkippedWhenTaskAlreadyCompletedDraw() async throws {
    let world = StreamFakeWorld(streamsSketch: true)
    let releaseSecond = Gate()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    let drawStep = #"{"do":"draw","shapes":[{"t":"oval","p":[10,10,20,20]}]}"#
    let brain = ScriptedStreamBrain([
      .init {
        let reply = #"{"steps":["# + drawStep + #",{"do":"click","id":1}]}"#
        ResponseTimingHook.onTextDelta?(String(reply.dropLast()))
        while await world.finishedDrawIDs.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        return (reply, 10)
      },
      .init {
        ResponseTimingHook.onTextDelta?(#"{"do":"draw","shapes":[{"t":"oval","p":[10,10,20,20]}]"#)
        await releaseSecond.wait()
        return (drawStep, 10)
      },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Draw once", granted: ["Notes"], brain: brain)
    await waitUntil { brain.calls.count >= 2 }
    try await Task.sleep(for: .milliseconds(25))
    expect(world.streamedShapes.count == 1, "Second identical draw must NOT stream shapes before dedup check (got \(world.streamedShapes.count))")
    releaseSecond.open()
    await waitUntil { !loop.state.isActive }
    let drawRuns = world.performed.filter { if case .draw = $0 { true } else { false } }.count
    expect(drawRuns == 0, "Both draws ran through streamed finish/dedup without re-performing")
    expect(world.finishedDrawIDs.count == 1, "Only the first draw should finish")
  }

  /// Stop, while the rest of a drawing is still on its way.
  @MainActor private func stopLeavesNoHalfDrawing() async throws {
    let world = StreamFakeWorld(streamsSketch: true)
    let loop = AgentLoop(world: world)
    loop.start(goal: "Draw a box", granted: [], brain: ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}"#)
        try? await Task.sleep(for: .milliseconds(120))
        return (#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}],"finish":{"say":"Drawn."}}"#, 5)
      }
    ]))
    await waitUntil { !world.streamedShapes.isEmpty }
    expect(world.streamedShapes.count == 1)
    loop.stop("Stopped.")
    await waitUntil { !world.removedDrawIDs.isEmpty }
    try await Task.sleep(for: .milliseconds(200))
    expect(world.removedDrawIDs == [world.streamedShapes[0].id] && world.finishedDrawIDs.isEmpty, "\(world.removedDrawIDs)")
  }

  /// A reply that breaks off leaves no half drawing.
  @MainActor private func brokenReplyLeavesNoHalfDrawing() async throws {
    let start = #"{"do":"draw","clear":true,"shapes":[{"t":"box","p":[10,10,20,20]}"#
    let whole = start + #",{"t":"oval","p":[1,1,5,5]}],"finish":{"say":"Drawn."}}"#
    for breaks in [true, false] {
      let world = StreamFakeWorld(streamsSketch: true)
      let loop = AgentLoop(world: world)
      let brain = ScriptedStreamBrain([
        .init {
          ResponseTimingHook.onTextDelta?(start)
          while await world.streamedShapes.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
          if breaks { throw Problem("The connection broke") }
          return (start + ",,", 5)
        },
        .init { ResponseTimingHook.onTextDelta?(whole); return (whole, 5) },
      ])
      loop.start(goal: "Draw a box", granted: [], brain: brain)
      await waitUntil { !loop.state.isActive }
      expect(world.removedDrawIDs == [world.streamedShapes[0].id], "The half drawing goes")
      // The next reply draws it whole, and only then the older ones are cleared.
      expect(loop.state == .finished("Drawn."), "\(loop.state)")
      expect(world.clearCount == 1 && world.performed.isEmpty)
      expect(world.finishedDrawIDs.count == 1 && world.clearedExcept == world.finishedDrawIDs.first)
    }
  }

  @MainActor private func clearAfterStreamedShapesKeepsTheNewDrawing() async throws {
    let world = StreamFakeWorld(streamsSketch: true)
    let releaseReply = Gate()
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}]"#)
        try? await Task.sleep(for: .milliseconds(25))
        let rest = #","clear":true,"finish":{"say":"Cleared and drew."}}"#
        ResponseTimingHook.onTextDelta?(rest)
        await releaseReply.wait()
        return (#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}]"# + rest, 15)
      }
    ])
    loop.start(goal: "Clear and draw a box", granted: [], brain: brain)
    await waitUntil { world.streamedShapes.count == 1 }
    releaseReply.open()
    await waitUntil { !loop.state.isActive }
    expect(world.clearCount == 1 && world.clearedExcept == world.finishedDrawIDs.first && world.clearedExcept != nil, "The older drawings go, the new one stays")
    expect(world.performed.isEmpty && world.removedDrawIDs.isEmpty && world.streamedShapes.count == 1, "It is not drawn twice")
    expect(loop.state == .finished("Cleared and drew."))
  }

  @MainActor private func speechGrowingGoalRevisionBlocksEarlyStepAndStreamedDraw() async throws {
    let world = StreamFakeWorld(streamsSketch: true)
    let releaseReply = Gate()
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        await MainActor.run { _ = loop.hear("Circle the total and also underline the heading", isComplete: true) }
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}]},"#)
        await releaseReply.wait()
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}]},{"do":"click","id":5}]}"#, 15)
      },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Circle the total", granted: ["Notes"], brain: brain, isHearing: true)
    try await Task.sleep(for: .milliseconds(25))
    expect(world.streamedShapes.isEmpty, "Streamed shapes must wait when goalRevision changed while speaking")
    expect(world.performed.isEmpty, "Early step must NOT run when goalRevision changed while speaking")
    releaseReply.open()
    loop.stop("Done testing.")
  }

  @MainActor private func arrangeFollowedByReplyWithoutFinishObservesFreshScreen() async throws {
    let world = StreamFakeWorld()
    let looks = LockCounter(), looksAtCall = LockList()
    world.onObserve = { _ in _ = looks.next() }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        looksAtCall.append("\(looks.value)")
        return (#"{"do":"arrange","windows":[{"app":"Calendar","at":"left"}]}"#, 10)
      },
      .init {
        looksAtCall.append("\(looks.value)")
        return (#"{"do":"answer","text":"Placed."}"#, 5)
      },
    ])
    loop.start(goal: "Put Calendar on the left", granted: ["Calendar"], brain: brain)
    await waitUntil { !loop.state.isActive }
    let counts = looksAtCall.all.compactMap(Int.init)
    expect(counts.count == 2 && counts[1] > counts[0], "Must observe fresh screen after arrange before building next prompt")
  }

  @MainActor private func arrangeNeedsApprovalLikeOpen() async throws {
    // Placing can open an app or a window of it, so it asks as opening does.
    let world = StreamFakeWorld()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: true, serious: true) }
    let brain = ScriptedStreamBrain([
      .init { (#"{"do":"arrange","windows":[{"app":"calendar","at":"left"}],"finish":{"say":"Placed."}}"#, 10) }
    ])
    loop.start(goal: "Put Calendar on the left", granted: [], brain: brain)
    await waitUntil { if case .confirming = loop.state { true } else { false } }
    if case .confirming(let summary, _) = loop.state {
      expect(summary.contains("Calendar"), "Expected resolved app name Calendar in approval summary: \(summary)")
    } else {
      fatalError("Expected a question before an app is placed")
    }
    loop.respond(false)
    await waitUntil { !loop.state.isActive }
    expect(world.performed.isEmpty, "Declined arrange must not run")

    // An app that is part of the task already needs no question.
    let world2 = StreamFakeWorld()
    let loop2 = AgentLoop(world: world2)
    loop2.approvals = { Approvals(everyday: true, serious: true) }
    let brain2 = ScriptedStreamBrain([
      .init { (#"{"do":"arrange","windows":[{"app":"Calendar","at":"left"}],"finish":{"say":"Placed."}}"#, 10) }
    ])
    loop2.start(goal: "Put Calendar on the left", granted: ["Calendar"], brain: brain2)
    await waitUntil { !loop2.state.isActive }
    expect(world2.performed.count == 1, "An allowed app needs no question")
    expect(loop2.state == .finished("Placed."))
  }

  @MainActor private func screenlessArrangeDrawRecordedOnceAfterFailure() async throws {
    let world = StreamFakeWorld()
    var didFailOnce = false
    world.nextPerformHook = { step in
      if case .click = step, !didFailOnce {
        didFailOnce = true
        throw Problem("Click failed")
      }
    }
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    let drawStep = #"{"do":"draw","shapes":[{"t":"oval","p":[10,10,20,20]}]}"#
    let brain = ScriptedStreamBrain([
      .init { (#"{"steps":["# + drawStep + #",{"do":"click","id":1}]}"#, 10) },
      .init { (drawStep, 10) },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Test dedup", granted: ["Notes"], brain: brain)
    await waitUntil { !loop.state.isActive }
    let drawRuns = world.performed.filter { if case .draw = $0 { true } else { false } }.count
    expect(drawRuns == 1, "Recorded draw must not repeat after a failed later step (got \(drawRuns))")
  }

  @MainActor private func streamRunsFirstStepBeforeReplyEnds() async throws {
    let world = StreamFakeWorld()
    let releaseReply = Gate()
    let firstDone = Gate()
    world.nextPerformHook = { step in
      if case .draw = step { firstDone.open() }
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"#)
        await releaseReply.wait()
        let rest = #"{"do":"draw","clear":true}],"finish":{"say":"All done."}}"#
        ResponseTimingHook.onTextDelta?(rest)
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"# + rest, 20)
      }
    ])
    loop.start(goal: "Draw a box", granted: [], brain: brain)
    await firstDone.wait()
    expect(world.performed.count == 1, "First step must execute before reply finishes")
    expect(loop.state.isActive)
    releaseReply.open()
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 2)
    expect(loop.state == .finished("All done."))
  }

  @MainActor private func streamRunsDrawShapesIncrementallyBeforeStepCloses() async throws {
    let world = StreamFakeWorld(streamsSketch: true)
    let releaseStep = Gate()
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}"#)
        await releaseStep.wait()
        let rest = #",{"t":"oval","p":[30,30,10,10]}],"finish":{"say":"Painted."}}"#
        ResponseTimingHook.onTextDelta?(rest)
        return (#"{"do":"draw","shapes":[{"t":"box","p":[10,10,20,20]}"# + rest, 18)
      }
    ])
    loop.start(goal: "Sketch shapes", granted: [], brain: brain)
    await waitUntil { world.streamedShapes.count == 1 }
    expect(world.finishedDrawIDs.isEmpty)
    releaseStep.open()
    await waitUntil { !loop.state.isActive }
    expect(world.streamedShapes.count == 2)
    expect(world.finishedDrawIDs.count == 1)
    expect(world.performed.isEmpty, "Streamed draw must finishSketch instead of re-performing")
    expect(loop.state == .finished("Painted."))
  }

  @MainActor private func streamBrokenReplyKeepsExecutedAndAsksNext() async throws {
    let world = StreamFakeWorld()
    let firstDone = Gate()
    let secondDone = Gate()
    let releaseBroken = Gate()
    world.nextPerformHook = { step in
      if case .draw(let shapes, _) = step {
        if shapes.count == 1 { firstDone.open() }
        if shapes.isEmpty { secondDone.open() }
      }
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},{"do":"draw","clear":true},"#)
        await releaseBroken.wait()
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},{"do":"draw","clear":true},BROKEN"#, 12)
      },
      .init { (#"{"do":"answer","text":"Recovered."}"#, 5) },
    ])
    loop.start(goal: "Sketch something", granted: [], brain: brain)
    await firstDone.wait()
    await secondDone.wait()
    releaseBroken.open()
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 2, "Earlier executed steps must not run twice")
    expect(brain.calls.count == 2, "Must ask for next step after broken tail")
    expect(loop.state == .finished("Recovered."))
  }

  @MainActor private func streamCorrectionDropsUnbegunAndRecordsBegun() async throws {
    let world = StreamFakeWorld()
    let releaseSecond = Gate()
    let stepStarted = Gate()
    let allowStepFinish = Gate()
    world.nextPerformHook = { step in
      if case .draw = step {
        stepStarted.open()
        await allowStepFinish.wait()
      }
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"#)
        await releaseSecond.wait()
        ResponseTimingHook.onTextDelta?(#"{"do":"draw","clear":true}]}"#)
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},{"do":"draw","clear":true}]}"#, 10)
      },
      .init { (#"{"do":"answer","text":"Changed plan."}"#, 5) },
    ])
    loop.start(goal: "Sketch box", granted: [], brain: brain)
    await stepStarted.wait()
    _ = loop.correct("Stop drawing and answer instead")
    allowStepFinish.open()
    releaseSecond.open()
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 1, "Begun step finishes once; unbegun step is dropped")
    expect(loop.state == .finished("Changed plan."))
  }

  @MainActor private func streamStopDropsUnbegun() async throws {
    let world = StreamFakeWorld()
    let stepStarted = Gate()
    let stepFinished = Gate()
    let releaseStep = Gate()
    let releaseReply = Gate()
    world.nextPerformHook = { _ in
      stepStarted.open()
      await releaseStep.wait()
      stepFinished.open()
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},{"do":"draw","clear":true},"#)
        await releaseReply.wait()
        return (#"{"steps":[]}"#, 1)
      }
    ])
    loop.start(goal: "Draw a circle", granted: [], brain: brain)
    await stepStarted.wait()
    loop.stop("User stopped.")
    releaseStep.open()
    releaseReply.open()
    await stepFinished.wait()
    await waitUntil { world.performed.count == 1 && !loop.state.isActive }
    expect(world.performed.count == 1)
    expect(loop.state == .stopped("User stopped."))
  }

  @MainActor private func failedArrangeNotDedupedAndNewTaskAllowsRepeat() async throws {
    let world = StreamFakeWorld()
    world.outcomes = [
      StepOutcome(moved: nil, note: "Refused once.", didWork: false),
      StepOutcome(moved: nil, note: "Placed.", didWork: true),
    ]
    let loop = AgentLoop(world: world)
    let arrange = #"{"do":"arrange","windows":[{"app":"Notes","at":"left"}]}"#
    let brain = ScriptedStreamBrain([
      .init { (arrange, 10) },
      .init { (arrange, 10) },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Put Notes left", granted: ["Notes"], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 2, "Failed arrange must NOT be deduped (A8)")

    // New request resets dedup so asking "again" works.
    let brain2 = ScriptedStreamBrain([
      .init { (arrange + "".replacingOccurrences(of: "", with: ""), 10) },
      .init { (#"{"do":"answer","text":"Done again."}"#, 5) },
    ])
    loop.start(goal: "Put Notes left again", granted: ["Notes"], brain: brain2)
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 3, "New task must allow repeating arrange (A8)")
  }

  @MainActor private func drawShapesHeldBackWhenEarlierStepPendingOrNeedsApproval() async throws {
    // [click button (needs approval / strict A9), draw] -> zero shapes streamed, draw runs once via perform.
    let world = StreamFakeWorld(streamsSketch: true)
    let releaseReply = Gate()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"click","id":3},{"do":"draw","shapes":[{"t":"box","p":[1,2,10,10]}],"#)
        await releaseReply.wait()
        let rest = #"},{"do":"draw","clear":true}]}"#
        // Complete the JSON cleanly:
        let tail = #""clear":false}]}"#
        _ = rest
        ResponseTimingHook.onTextDelta?(tail)
        return (#"{"steps":[{"do":"click","id":3},{"do":"draw","shapes":[{"t":"box","p":[1,2,10,10]}],"clear":false}]}"#, 15)
      }
    ])
    loop.start(goal: "Click and draw", granted: ["Notes"], brain: brain)
    try await Task.sleep(for: .milliseconds(25))
    expect(world.streamedShapes.isEmpty, "Draw shapes must NOT stream while earlier click waits (A3)")
    releaseReply.open()
    await waitUntil { if case .confirming = loop.state { true } else { false } }
    expect(world.streamedShapes.isEmpty, "Draw shapes must NOT stream before approval (A3)")
    loop.respond(true)
    await waitUntil { !loop.state.isActive || world.performed.count == 2 }
    loop.stop("Done")
    expect(world.streamedShapes.isEmpty, "Held-back draw step runs whole via perform, never half-streamed (A3)")
    expect(world.performed.filter { if case .draw = $0 { true } else { false } }.count == 1)

    // [open (ungranted with everyday approvals), draw] -> zero shapes streamed.
    let world2 = StreamFakeWorld(streamsSketch: true)
    let release2 = Gate()
    let loop2 = AgentLoop(world: world2)
    loop2.approvals = { .all }
    let brain2 = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"open","app":"Safari"},{"do":"draw","shapes":[{"t":"oval","p":[1,2,10,10]}]}]}"#)
        await release2.wait()
        return (#"{"steps":[{"do":"open","app":"Safari"},{"do":"draw","shapes":[{"t":"oval","p":[1,2,10,10]}]}]}"#, 12)
      }
    ])
    loop2.start(goal: "Open and draw", granted: [], brain: brain2)
    try await Task.sleep(for: .milliseconds(25))
    expect(world2.streamedShapes.isEmpty, "Draw shapes must NOT stream behind unapproved open (A3)")
    release2.open()
    await waitUntil { if case .confirming = loop2.state { true } else { false } }
    loop2.respond(false)
    await waitUntil { !loop2.state.isActive }
    expect(world2.streamedShapes.isEmpty)
  }

  @MainActor private func streamAbortWithoutStaleDoesNotHang() async throws {
    let world = StreamFakeWorld()
    let releaseBrain = Gate()
    let brainStarted = Gate()
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        brainStarted.open()
        await releaseBrain.wait()
        return (#"{"do":"answer","text":"Late."}"#, 5)
      },
      .init { (#"{"do":"answer","text":"Recovered."}"#, 5) },
    ])
    loop.start(goal: "Wait cleanly", granted: ["Notes"], brain: brain)
    await brainStarted.wait()
    // Abort the sink WITHOUT changing planGeneration, isPaused, or needsImmediateReplan (A2).
    loop.abortActiveStreamWithoutStaleForTests()
    await waitUntil { !loop.state.isActive }
    releaseBrain.open()
    expect(loop.state == .finished("Recovered."))
  }

  @MainActor private func additionDuringStreamPreventsPrematureAnswerOrFinish() async throws {
    let world = StreamFakeWorld()
    let firstDone = Gate()
    let releaseReply = Gate()
    world.nextPerformHook = { step in
      if case .draw = step { firstDone.open() }
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"#)
        await firstDone.wait()
        await releaseReply.wait()
        let tail = #"{"do":"answer","text":"Only box done."}],"finish":{"say":"Only box done."}}"#
        ResponseTimingHook.onTextDelta?(tail)
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"# + tail, 15)
      },
      .init { (#"{"do":"answer","text":"Added sun too."}"#, 8) },
    ])
    loop.start(goal: "Draw a box", granted: ["Notes"], brain: brain)
    await firstDone.wait()
    _ = loop.appendClause("and add a sun", source: .typed)
    releaseReply.open()
    await waitUntil { !loop.state.isActive }
    expect(brain.calls.count == 2, "Must replan after clause added during stream (A7)")
    expect(loop.state == .finished("Added sun too."))
  }

  @MainActor private func arrangeFollowedByClickObservesFreshScreen() async throws {
    let world = StreamFakeWorld()
    var observesBeforeClick = 0
    world.nextPerformHook = { step in
      if case .arrange = step {
        // Simulate arrange bringing another app to the front.
        world.screen = ScreenState(app: "Safari", window: "Web", lines: [
          .control(ScreenControl(id: 5, kind: .tab, label: "Home"))
        ])
      }
      if case .click = step {
        observesBeforeClick = world.observeCount
      }
    }
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init { (#"{"steps":[{"do":"arrange","windows":[{"app":"Notes","at":"left"}]},{"do":"click","id":5}]}"#, 12) },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Arrange and click", granted: ["Notes", "Safari"], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(world.observeCount >= 2, "Must re-observe after arrange before clicking (A5), got \(world.observeCount)")
    let clicks = world.performed.filter { if case .click = $0 { true } else { false } }
    expect(clicks.isEmpty || observesBeforeClick >= 2, "Must never click using stale screen after arrange (A5)")
  }

  @MainActor private func buttonsWaitEvenWithApprovalsOffWhileSafeControlsRunEarly() async throws {
    // Even with everyday == false and serious == false, buttons/checkbox/menu wait (A9).
    let world = StreamFakeWorld()
    let releaseReply = Gate()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: false) }
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"click","id":1},{"do":"click","id":5},"#)
        await releaseReply.wait()
        return (#"{"steps":[{"do":"click","id":1},{"do":"click","id":5}]}"#, 10)
      },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop.start(goal: "Inspect overview", granted: ["Notes"], brain: brain)
    try await Task.sleep(for: .milliseconds(25))
    expect(world.performed.isEmpty, "Plain button must wait for whole reply even with approvals off (A9)")
    releaseReply.open()
    await waitUntil { !loop.state.isActive }
    expect(world.performed == [.click(1), .click(5)])

    // A tab click runs early even before the reply finishes.
    let world2 = StreamFakeWorld()
    let tabRan = Gate()
    let release2 = Gate()
    world2.nextPerformHook = { step in
      if case .click(5) = step { tabRan.open() }
    }
    let loop2 = AgentLoop(world: world2)
    loop2.approvals = { Approvals(everyday: false, serious: false) }
    let brain2 = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"click","id":5},"#)
        await release2.wait()
        return (#"{"steps":[{"do":"click","id":5},{"do":"click","id":6}]}"#, 10)
      },
      .init { (#"{"do":"answer","text":"Done."}"#, 5) },
    ])
    loop2.start(goal: "Switch tab", granted: ["Notes"], brain: brain2)
    await tabRan.wait()
    expect(world2.performed == [.click(5)], "Safe tab click should run early")
    release2.open()
    await waitUntil { !loop2.state.isActive }
    expect(world2.performed == [.click(5), .click(6)])
  }

  @MainActor private func secondParallelAttemptCannotWinAfterFirstActed() async throws {
    // The first one acts and then fails, while the second one already has an answer (A4).
    for fails in [true, false] {
      let arbiter = StreamArbiter(), attempts = LockCounter()
      let bothRun = Gate(), secondAnswered = Gate()
      let ask: @Sendable () async throws -> (String, tokens: Int) = {
        if attempts.next() == 1 {
          ResponseTimingHook.onTextDelta?(#"{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}"#)
          await bothRun.wait()
          expect(arbiter.tryAct(attemptID: 1), "The one that is heard may act")
          secondAnswered.open()
          try? await Task.sleep(for: .milliseconds(20))
          if fails { throw Problem("Acting attempt failed") }
          return ("FIRST", 5)
        }
        ResponseTimingHook.onTextDelta?(#"{"do":"wait"}"#)
        bothRun.open()
        await secondAnswered.wait()
        return ("SECOND", 5)
      }
      let answer: String
      do {
        answer = try await AgentLoop.patiently(.milliseconds(10), [], arbiter: arbiter, ask).0
      } catch { answer = error.localizedDescription }
      expect(answer == (fails ? "Acting attempt failed" : "FIRST"), "Only the acting attempt counts, got \(answer)")
      expect(!arbiter.tryAct(attemptID: 2), "Another attempt never acts")
      expect(!arbiter.sink.takeEvents().events.contains { $0.attemptID == 2 }, "Another attempt is not heard")
    }

    // The second one answers first: nothing of the first one may run any more.
    let arbiter = StreamArbiter()
    let (one, two) = (arbiter.claimAttempt(), arbiter.claimAttempt())
    arbiter.receive(#"{"do":"wait"}"#, from: one)
    expect(arbiter.tryAcceptResult(attemptID: two) && !arbiter.tryAct(attemptID: one))
    expect(!arbiter.tryAcceptResult(attemptID: one))

    // The middle of a reply is never read as if it were one.
    let middle = StreamArbiter()
    let (first, second) = (middle.claimAttempt(), middle.claimAttempt())
    middle.receive(#"{"steps":["#, from: first)
    middle.receive(#"{"steps":["#, from: second)
    middle.resetIfIdle(first)
    middle.receive(#"{"do":"draw","clear":true}"#, from: second)
    expect(middle.sink.takeEvents().events.isEmpty && !middle.tryAct(attemptID: second))
    expect(middle.tryAcceptResult(attemptID: second), "Its whole reply still counts")

    // The first one breaks off: what it sent is forgotten, and the next one is heard.
    let again = StreamArbiter()
    let (old, new) = (again.claimAttempt(), again.claimAttempt())
    again.receive(#"{"do":"wait"}"#, from: old)
    let taken = again.sink.takeEvents()
    again.resetIfIdle(old)
    expect(!again.tryAct(attemptID: old), "A step already taken out of the queue is void")
    again.receive(#"{"do":"wait"}"#, from: new)
    let later = again.sink.takeEvents()
    expect(later.epoch != taken.epoch && later.events.map(\.attemptID) == [new] && again.tryAct(attemptID: new))
  }

  @MainActor private func worldFinishAndPlannedTargetHooksWired() async throws {
    let initial = ScreenState(app: "Notes", window: "Doc", lines: [
      .control(ScreenControl(id: 1, kind: .button, label: "Info")),
      .text("Already here"),
    ])
    let world = StreamFakeWorld(screen: initial)
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init { (#"{"steps":[{"do":"click","id":1},{"do":"click","id":1}],"finish":{"say":"All done","see":["Already here"]}}"#, 15) },
      .init { (#"{"do":"answer","text":"Finished."}"#, 5) },
    ])
    loop.start(goal: "Check finish hook", granted: ["Notes"], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(world.sawNextIsPlanned.contains(true), "Expected setNextIsPlanned(true) before observe (B2)")
    expect(world.lastPlannedTargetCheck != nil, "Expected setPlannedTargetCheck before observe (B2)")
    if let finishCheck = world.lastFinishCheck {
      expect(!finishCheck(initial), "Text already on initial screen must never prove finish (B2)")
      let updated = ScreenState(app: "Notes", window: "Doc", lines: [
        .control(ScreenControl(id: 1, kind: .button, label: "Info")),
        .text("Already here"),
        .text("New state"),
      ])
      expect(!finishCheck(updated))
    } else {
      fatalError("Expected setFinishCheck to be wired in isReached (B2)")
    }
  }

  @MainActor private func streamRiskyStepWaitsForFullReplyAndApproval() async throws {
    let world = StreamFakeWorld()
    let safeRan = Gate()
    let releaseReply = Gate()
    world.nextPerformHook = { step in
      if case .click(5) = step { safeRan.open() }
    }
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"click","id":5},{"do":"click","id":3},"#)
        await releaseReply.wait()
        return (#"{"steps":[{"do":"click","id":5},{"do":"click","id":3}]}"#, 10)
      }
    ])
    loop.start(goal: "Switch tab and review", granted: ["Notes"], brain: brain)
    await safeRan.wait()
    expect(world.performed == [.click(5)], "Risky Send click must NOT run early")
    releaseReply.open()
    await waitUntil { if case .confirming = loop.state { true } else { false } }
    loop.respond(false)
    await waitUntil { !loop.state.isActive }
    expect(world.performed == [.click(5)])
  }

  @MainActor private func streamChainGateHoldsEarlyExecution() async throws {
    let world = StreamFakeWorld()
    let releaseReply = Gate()
    let loop = AgentLoop(world: world)
    let brain = ScriptedStreamBrain([
      .init {
        ResponseTimingHook.onTextDelta?(#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]},"#)
        await releaseReply.wait()
        return (#"{"steps":[{"do":"draw","shapes":[{"t":"box","p":[1,2,3,4]}]}],"finish":{"say":"Held done."}}"#, 10)
      }
    ])
    loop.start(goal: "Draw a box", granted: [], brain: brain, isHeld: true)
    try await Task.sleep(for: .milliseconds(30))
    expect(world.performed.isEmpty, "Nothing may run while chain gate is held")
    releaseReply.open()
    try await Task.sleep(for: .milliseconds(30))
    expect(world.performed.isEmpty, "Still held after reply finishes")
    loop.releaseActions()
    await waitUntil { !loop.state.isActive }
    expect(world.performed.count == 1)
    expect(loop.state == .finished("Held done."))
  }

  @MainActor private func shortRateLimitWaitsShowsNoteAndContinues() async throws {
    let world = StreamFakeWorld()
    let loop = AgentLoop(world: world)
    var sawBusyNote = false
    loop.onSessionChange = { _ in
      if loop.statusNote == "ChatGPT is busy, going on in a moment" { sawBusyNote = true }
    }
    let brain = ScriptedStreamBrain([
      .init {
        throw CatalogError.rateLimited(.chatGPT, retryAfter: 0.05, detail: "Slow down")
      },
      .init { (#"{"do":"answer","text":"Continued."}"#, 5) },
    ])
    loop.start(goal: "Draw a house", granted: [], brain: brain)
    await waitUntil { !loop.state.isActive }
    expect(sawBusyNote, "Expected busy note while waiting out short 429")
    expect(loop.statusNote == nil)
    expect(brain.calls.count == 2)
    expect(loop.state == .finished("Continued."))
  }

  @MainActor private func retryDoesNotFireAfterStepRan() async throws {
    let attempts = LockCounter(), arbiter = StreamArbiter()
    do {
      _ = try await AgentLoop.patiently(.milliseconds(25), [.milliseconds(10)], arbiter: arbiter) {
        ResponseTimingHook.onTextDelta?(#"{"do":"wait"}"#)
        expect(arbiter.tryAct(attemptID: attempts.next()))
        throw Problem("HTTP 500 boom")
      }
      fatalError("Expected error after action already started")
    } catch {
      expect(attempts.value == 1, "Must not retry or hedge once a step has run (got \(attempts.value))")
    }
  }
}

private final class LockCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func next() -> Int { lock.withLock { count += 1; return count } }
  var value: Int { lock.withLock { count } }
}

private final class LockList: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  func append(_ value: String) { lock.withLock { items.append(value) } }
  var all: [String] { lock.withLock { items } }
}

private final class SequenceChatStreamTransport: HTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var responses: [(Int, [String: String], [String])]
  private var recordedBodies: [Data] = []
  var bodies: [Data] { lock.withLock { recordedBodies } }

  init(_ responses: [(Int, [String: String], [String])]) {
    self.responses = responses
  }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (status, headers, lines) = lock.withLock {
      if let body = request.httpBody { recordedBodies.append(body) }
      return responses.removeFirst()
    }
    let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    return (Data(lines.joined(separator: "\n").utf8), resp)
  }

  func streamLines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
    try await streamLines(for: request, limits: .default, onEvent: nil)
  }

  func streamLines(
    for request: URLRequest, limits: HTTPStreamLimits, onEvent: (@Sendable (HTTPTransportEvent) -> Void)?
  ) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
    let (status, headers, lines) = lock.withLock {
      if let body = request.httpBody { recordedBodies.append(body) }
      return responses.removeFirst()
    }
    let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    let stream = AsyncThrowingStream<String, Error> { cont in
      for line in lines { cont.yield(line) }
      cont.finish()
    }
    return (resp, stream)
  }

  func head(url: URL, userAgent: String, timeout: TimeInterval) async {}
}
