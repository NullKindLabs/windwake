import Foundation

import OpenfallCore

/// A chat app that is never quiet, as Teams is.
@MainActor private final class BusyChat: AgentWorld {
  var window = "(2) Chat with Alice"
  var draft = "Hi!"
  var rows: [String] = ["Reply to Bob"]
  var isBrowser = false
  var button = "Send"
  var performed: [(step: AgentStep, label: String)] = []

  func resolveApp(_ name: String) -> String? { name }

  func observe() async throws -> ScreenState {
    var lines: [ScreenLine] = []
    var id = 0
    func add(_ kind: ScreenControl.Kind, _ label: String, _ value: String = "") {
      id += 1
      lines.append(.control(ScreenControl(id: id, kind: kind, label: label, value: value)))
    }
    for row in rows { add(.item, row) }
    add(.area, "Type a message", draft)
    add(.button, button)
    add(.button, "Emoji")
    return ScreenState(app: "Microsoft Teams", window: window, isBrowser: isBrowser, lines: lines)
  }

  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    var label = ""
    if case .click(let id) = step { label = screen.control(id)?.label ?? "?" }
    performed.append((step, label))
    if label == "Send" { draft = "" }
  }
}

@MainActor struct ApprovalTests {
  private let send = #"{"do":"click","id":3}"#
  private let done = #"{"do":"answer","text":"Done."}"#

  private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<600 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    fatalError("Timed out waiting for \(what)")
  }

  private func start(
    _ world: BusyChat, _ replies: [String], standing: Set<StandingApproval> = [],
    serious: Bool = true, goal: String = "Look at my chat"
  ) -> AgentLoop {
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: serious, standing: standing) }
    loop.start(goal: goal, granted: ["Microsoft Teams"], brain: AgentScriptedBrain(replies: replies))
    return loop
  }

  private func isConfirming(_ loop: AgentLoop) -> Bool {
    if case .confirming = loop.state { true } else { false }
  }

  // MARK: What the user asked for

  func ordinaryWaysToAskForAMessageCount() {
    for goal in [
      "Go to Teams, he's a person called Priya, and then say hi to him.",
      "He's a person and then say hi to him.",
      "Open Teams to say hello to Sam", "say that I'm late to Sam", "Say thanks in the group chat",
      "wish her a happy birthday", "greet the new intern", "let Sam know that I'm late",
      "Open Slack and drop Sam a note", "write to Sam", "write him that I'm late", "thank Alice",
      "ping Sam", "send Sam a message", "tell Sam I'm late", "leave a comment on the ticket",
      "I want to say hi to Priya",
    ] { expect(AgentPolicy.wantsToSend(in: goal), "should want to send: \(goal)") }
    for goal in [
      "Say what is next to the button", "say which one is in the chat", "tell me what it says",
      "let me know what is new", "say it to me", "write a poem", "Look at my chat",
      "don't say hi to him", "never write to Sam", "read what Sam says to Alice",
      "find out how to say hi to somebody in Spanish", "give me a note about it",
      "I wish this was faster", "open the blog post", "Open Teams",
    ] { expect(!AgentPolicy.wantsToSend(in: goal), "should not want to send: \(goal)") }
  }

  func sayingHiNeedsNoApproval() async throws {
    let world = BusyChat()
    let loop = start(world, [send, done], goal: "Open Teams and say hi to Alice")
    try await waitUntil("end") {
      expect(!isConfirming(loop), "the user asked for this message")
      return !loop.state.isActive
    }
    expect(world.performed.map(\.label) == ["Send"])
  }

  // MARK: Approvals that last

  func allowForThisTaskAsksOnce() async throws {
    let world = BusyChat()
    let loop = start(world, [send, #"{"do":"click","id":4}"#, send, done])
    var kept: [StandingApproval] = []
    loop.onStandingApproval = { kept.append($0) }
    try await waitUntil("approval") { isConfirming(loop) }
    let expected = StandingApproval(app: "Microsoft Teams", kind: .sending)
    expect(loop.approvalOffer?.approval == expected && loop.approvalOffer?.canLast == true)
    world.draft = "Hi!"
    loop.allow(.task)
    var asked = 0
    try await waitUntil("end") {
      if isConfirming(loop) { asked += 1; loop.respond(false) }
      return !loop.state.isActive
    }
    expect(asked == 0 && kept.isEmpty)
    expect(world.performed.map(\.label).filter { $0 == "Send" }.count == 2)

    // It ends with the task.
    loop.start(
      goal: "Look at my chat", granted: ["Microsoft Teams"],
      brain: AgentScriptedBrain(replies: [send, done]))
    try await waitUntil("asks again") { isConfirming(loop) }
    loop.stop()
  }

  func alwaysAllowIsKeptAndStaysNarrow() async throws {
    let world = BusyChat()
    let loop = start(world, [send, done])
    var kept: [StandingApproval] = []
    loop.onStandingApproval = { kept.append($0) }
    try await waitUntil("approval") { isConfirming(loop) }
    loop.allow(.always)
    try await waitUntil("end") { !loop.state.isActive }
    expect(kept == [StandingApproval(app: "Microsoft Teams", kind: .sending)])

    func verdict(_ label: String, app: String = "Microsoft Teams") -> AgentPolicy.Verdict {
      AgentPolicy.decide(
        .click(1),
        on: ScreenState(
          app: app, window: "w",
          lines: [.control(ScreenControl(id: 1, kind: .button, label: label))]),
        goal: "Look at my chat", granted: [app],
        approvals: Approvals(everyday: false, serious: true, standing: Set(kept)))
    }
    func asks(_ verdict: AgentPolicy.Verdict) -> Bool { if case .confirm = verdict { true } else { false } }
    expect(verdict("Send") == .allow)
    expect(asks(verdict("Delete")), "another kind of step still asks")
    expect(asks(verdict("Send", app: "Mail")), "another app still asks")
    expect(asks(verdict("Pay now")), "money still asks")
  }

  func moneyAndBrowsersAreNeverAllowedForGood() async throws {
    let paying = StandingApproval(app: "Shop", kind: .paying)
    expect(!paying.canLast(isBrowser: false))
    let screen = ScreenState(
      app: "Shop", window: "w",
      lines: [.control(ScreenControl(id: 1, kind: .button, label: "Pay now"))])
    let verdict = AgentPolicy.decide(
      .click(1), on: screen, goal: "Buy it", granted: ["Shop"],
      approvals: Approvals(everyday: false, serious: true, standing: [paying]))
    guard case .confirm = verdict else { fatalError("a stored approval must not spend money") }

    let world = BusyChat()
    world.isBrowser = true
    let loop = start(world, [send, done])
    var kept: [StandingApproval] = []
    loop.onStandingApproval = { kept.append($0) }
    try await waitUntil("approval") { isConfirming(loop) }
    expect(loop.approvalOffer?.canLast == false, "one browser is every site")
    loop.allow(.always)
    try await waitUntil("end") { !loop.state.isActive }
    expect(kept.isEmpty)
  }

  // MARK: One approval, one step

  func anApprovalSurvivesABusyChat() async throws {
    let world = BusyChat()
    let loop = start(world, [send, done])
    try await waitUntil("approval") { isConfirming(loop) }
    // A message comes in above, which also shifts every number, and the counter goes up.
    world.rows = ["Reply to Bob", "Reply to Carol", "New messages"]
    world.window = "(3) Chat with Alice"
    loop.respond(true)
    try await waitUntil("end") {
      expect(!isConfirming(loop), "approved once is enough")
      return !loop.state.isActive
    }
    expect(world.performed.map(\.label) == ["Send"], "and it is still the same button")
  }

  func anApprovalDoesNotSurviveTheUserGoingElsewhere() async throws {
    let changes: [(String, @MainActor (BusyChat, AgentLoop) -> Void)] = [
      ("clicked another chat", { $0.rows = ["Reply to Dan"]; $1.noteUserInput() }),
      ("another window", { world, _ in world.window = "Chat with the boss" }),
      ("another text", { world, _ in world.draft = "I quit" }),
      ("two such buttons", { world, _ in world.rows = ["x"]; world.button = "Emoji" }),
    ]
    for (what, change) in changes {
      let world = BusyChat()
      let loop = start(world, [send, done])
      try await waitUntil("approval: \(what)") { isConfirming(loop) }
      change(world, loop)
      loop.respond(true)
      try await waitUntil("end: \(what)") { !loop.state.isActive }
      expect(world.performed.isEmpty, "\(what): the approved step must not run")
    }
  }

  func all() async throws {
    ordinaryWaysToAskForAMessageCount()
    try await sayingHiNeedsNoApproval()
    try await allowForThisTaskAsksOnce()
    try await alwaysAllowIsKeptAndStaysNarrow()
    try await moneyAndBrowsersAreNeverAllowedForGood()
    try await anApprovalSurvivesABusyChat()
    try await anApprovalDoesNotSurviveTheUserGoingElsewhere()
  }
}
