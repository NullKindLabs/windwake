import Foundation

import OpenfallCore

/// A screen the test changes while the agent waits, and that remembers who has control.
@MainActor private final class ControlWorld: AgentWorld {
  var window = "Chat with Alice"
  var draft = "On my way"
  var button = "Send"
  var status = "Online"
  var observations = 0
  var performed: [AgentStep] = []
  var hasControl = false
  var performDelay: Duration?
  /// A step too far along to be called back.
  var finishesAnyway = false
  /// Observations made while the user had control: each would steal the front.
  var intrusions = 0

  func resolveApp(_ name: String) -> String? { name }

  func setUserHasControl(_ hasControl: Bool) { self.hasControl = hasControl }

  func observe() async throws -> ScreenState {
    observations += 1
    if hasControl { intrusions += 1 }
    return ScreenState(
      app: "Messages", window: window,
      lines: [
        .text(status),
        .control(ScreenControl(id: 1, kind: .area, label: "Message", value: draft)),
        .control(ScreenControl(id: 2, kind: .button, label: button)),
      ])
  }

  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    if let performDelay {
      let end = ContinuousClock.now + performDelay
      while ContinuousClock.now < end {
        if hasControl, !finishesAnyway { throw Problem("The user took control.") }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    performed.append(step)
  }
}

@MainActor struct UserControlTests {
  private let send = #"{"do":"click","id":2}"#
  private let done = #"{"do":"answer","text":"Done."}"#

  private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<600 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    fatalError("Timed out waiting for \(what)")
  }

  private func start(
    _ world: ControlWorld, _ replies: [String], goal: String = "Look at my chat"
  ) -> (AgentLoop, AgentScriptedBrain) {
    let brain = AgentScriptedBrain(replies: replies)
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    loop.start(goal: goal, granted: ["Messages"], brain: brain)
    return (loop, brain)
  }

  private func isConfirming(_ loop: AgentLoop) -> Bool {
    if case .confirming = loop.state { true } else { false }
  }

  // MARK: Approvals

  /// An approval must never be used on a screen the user has not approved it for.
  func approvalIsRecheckedAgainstTheScreen() async throws {
    let changes: [(String, @MainActor (ControlWorld) -> Void)] = [
      ("another chat", { $0.window = "Chat with the boss" }),
      ("another draft", { $0.draft = "I quit" }),
      ("another button", { $0.button = "Delete" }),
    ]
    for (what, change) in changes {
      let world = ControlWorld()
      let (loop, brain) = start(world, [send, done])
      try await waitUntil("approval: \(what)") { isConfirming(loop) }
      change(world)
      loop.respond(true)
      try await waitUntil("end: \(what)") { !loop.state.isActive }
      expect(world.performed.isEmpty, "\(what) must not get the approved step")
      guard case .failed(let reason)? = loop.log.first?.outcome else { fatalError("no entry: \(what)") }
      expect(reason.contains("Screen changed while waiting for approval"))
      let prompts = await brain.prompts
      expect(prompts.last?.contains("the screen changed while waiting for approval") == true)
    }

    // New text elsewhere, such as an incoming message, does not void the approval.
    let world = ControlWorld()
    let (loop, _) = start(world, [send, done])
    try await waitUntil("approval") { isConfirming(loop) }
    let before = world.observations
    world.status = "Typing…"
    loop.respond(true)
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed == [.click(2)])
    expect(world.observations > before, "the screen is read again before acting")
  }

  // MARK: Taking control

  func takeoverStopsAtOnceAndLeavesTheMacAlone() async throws {
    let world = ControlWorld()
    world.button = "Open"
    world.performDelay = .milliseconds(400)
    let click = #"{"do":"click","id":2}"#
    let (loop, brain) = start(world, [click, done], goal: "Open the chat")
    // Let through if policy asks first; this test is about what happens while acting.
    try await waitUntil("acting") {
      if isConfirming(loop) { loop.respond(true) }
      return loop.state == .acting
    }
    expect(loop.yieldToUser())
    expect(loop.isPaused && loop.userHasControl && world.hasControl)
    expect(!loop.yieldToUser(), "already yielded")
    try await waitUntil("interrupted") { loop.state == .thinking }
    let observations = world.observations
    try await Task.sleep(for: .milliseconds(60))
    expect(world.performed.isEmpty, "the step under way ended")
    expect(world.observations == observations && world.intrusions == 0)
    expect(loop.log.last?.outcome == .failed("Interrupted: you took control"))

    world.window = "Another chat"
    expect(loop.resume())
    expect(!loop.userHasControl && !world.hasControl)
    try await waitUntil("end") { !loop.state.isActive }
    expect(loop.state == .finished("Done."))
    let prompt = await brain.prompts.last ?? ""
    expect(prompt.contains("Interrupted by the user taking control"))
    expect(prompt.contains("Another chat"), "it plans from the screen the user left")
  }

  func takeoverDropsStepsPlannedForTheOldScreen() async throws {
    let world = ControlWorld()
    world.performDelay = .milliseconds(80)
    world.finishesAnyway = true
    let batch =
      #"{"steps":[{"do":"type","id":1,"text":"Hello"},{"do":"type","id":1,"text":"Again"}]}"#
    let (loop, _) = start(world, [batch, done], goal: "Type Hello in my chat")
    try await waitUntil("acting") {
      if isConfirming(loop) { loop.respond(true) }
      return loop.state == .acting
    }
    loop.yieldToUser()
    try await waitUntil("first step over") { loop.state == .thinking }
    loop.resume()
    try await waitUntil("end") {
      if isConfirming(loop) { loop.respond(true) }
      return !loop.state.isActive
    }
    expect(world.performed == [.type(id: 1, text: "Hello", submit: false)])
  }

  func takeoverIgnoresPromptsAndClearsOnStop() async throws {
    let world = ControlWorld()
    let (loop, _) = start(world, [send, done])
    expect(!AgentLoop(world: world).yieldToUser(), "nothing runs")
    try await waitUntil("approval") { isConfirming(loop) }
    // The pointer is on its way to the Allow button.
    expect(!loop.yieldToUser())
    expect(!loop.isPaused && !world.hasControl)
    loop.respond(true)
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed == [.click(2)])

    let stopped = ControlWorld()
    let (second, _) = start(stopped, [done])
    expect(second.yieldToUser())
    second.stop("Stopped.")
    expect(!second.userHasControl && !stopped.hasControl)
  }

  func detectorTellsUserFromAgentAndAccident() {
    var detector = UserTakeoverDetector()
    detector.begin(at: 0)
    // Still travelling after pressing Run.
    expect(!detector.register(.pointerMoved(distance: 500), isOwn: false, at: 1))
    // A nudge, then the same distance spread over seconds.
    expect(!detector.register(.pointerMoved(distance: 20), isOwn: false, at: 2))
    for second in 3..<12 {
      expect(!detector.register(.pointerMoved(distance: 20), isOwn: false, at: Double(second)))
    }
    expect(!detector.register(.pointerMoved(distance: 30), isOwn: false, at: 20))
    expect(detector.register(.pointerMoved(distance: 40), isOwn: false, at: 20.1))

    // The agent's own events, and the pointer jump they cause.
    expect(!detector.register(.click, isOwn: true, at: 30))
    expect(!detector.register(.pointerMoved(distance: 900), isOwn: false, at: 30.1))
    expect(detector.register(.pointerMoved(distance: 900), isOwn: false, at: 31))

    expect(detector.register(.click, isOwn: false, at: 40))
    expect(detector.register(.key(isEscape: false), isOwn: false, at: 40))
    expect(!detector.register(.key(isEscape: true), isOwn: false, at: 40))
    expect(!detector.register(.key(isEscape: false), isOwn: true, at: 40))
    expect(detector.register(.scroll(isMomentum: false), isOwn: false, at: 40))
    expect(!detector.register(.scroll(isMomentum: true), isOwn: false, at: 40))
    // Clicks count even right after the start.
    detector.begin(at: 50)
    expect(detector.register(.click, isOwn: false, at: 50))
  }

  // MARK: Repeated steps

  func retryRunsAgainButSendDoesNot() async throws {
    for (label, times) in [("Retry", 2), ("Try again", 2), ("Send", 1)] {
      let world = ControlWorld()
      world.button = label
      let (loop, _) = start(world, [send, send, done], goal: "\(label) in my chat, twice")
      try await waitUntil("end: \(label)") {
        if isConfirming(loop) { loop.respond(true) }
        return !loop.state.isActive
      }
      expect(world.performed.count == times, "\(label) ran \(world.performed.count) times")
      expect(loop.skippedDuplicateCount == 2 - times)
    }
  }

  /// A nudge of the mouse is over soon; work in another app is not ours to interrupt.
  func goesOnAfterTheUser() {
    let nudge = TakeoverReturn(.pointerMoved(distance: 80), at: 10)
    expect(!nudge.mayGoOn(at: 11, isAtTask: true) && nudge.mayGoOn(at: 11.3, isAtTask: true))
    expect(!nudge.mayGoOn(at: 11.3, isAtTask: true, isPressing: true))
    expect(!nudge.mayGoOn(at: 60, isAtTask: false), "the user is somewhere else")
    var typing = nudge
    typing.note(.key(isEscape: false), at: 12)
    typing.note(.pointerMoved(distance: 5), at: 13)
    expect(!typing.mayGoOn(at: 15, isAtTask: true) && typing.mayGoOn(at: 16.6, isAtTask: true))
  }

  /// The app needs the real mouse and window server, so its wiring is checked in the source.
  func appIsWiredForTakeover() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ name: String) throws -> String {
      try String(contentsOf: root.appendingPathComponent("Sources/Openfall/\(name)"), encoding: .utf8)
    }
    let world = try source("DesktopWorld.swift")
    // An untagged event would look like the user and pause the task by itself.
    let posts = world.components(separatedBy: "event.post").count - 1
    let tags = world.components(separatedBy: ".eventSourceUserData, value: Self.eventTag").count - 1
    expect(posts > 0 && posts == tags, "every posted event is tagged: \(posts) posted, \(tags) tagged")
    let controller = try source("AgentController.swift")
    for token in [".mouseMoved", ".leftMouseDown", ".scrollWheel", "loop.yieldToUser()"] {
      expect(controller.contains(token), "controller watches \(token)")
    }
    expect(try source("AgentCard.swift").contains("Agent Resume"))
  }

  func all() async throws {
    try await approvalIsRecheckedAgainstTheScreen()
    try await takeoverStopsAtOnceAndLeavesTheMacAlone()
    try await takeoverDropsStepsPlannedForTheOldScreen()
    try await takeoverIgnoresPromptsAndClearsOnStop()
    detectorTellsUserFromAgentAndAccident()
    try await retryRunsAgainButSendDoesNot()
    goesOnAfterTheUser()
    try appIsWiredForTakeover()
  }
}
