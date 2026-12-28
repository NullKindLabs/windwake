import Foundation

import OpenfallCore

/// Answers with what each prompt calls for, and keeps the prompts.
private actor HearingBrain: AgentBrain {
  private var replies: [String]
  private(set) var prompts: [String] = []
  private var isOpen: Bool
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(_ replies: [String], isOpen: Bool = true) {
    self.replies = replies
    self.isOpen = isOpen
  }

  func open() {
    isOpen = true
    for waiter in waiting { waiter.resume() }
    waiting = []
  }

  func reply(system: String, user: String) async throws -> (String, tokens: Int) {
    prompts.append(user)
    if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    return (replies.count > 1 ? replies.removeFirst() : replies[0], 1)
  }
}

@MainActor private final class ChatWorld: AgentWorld {
  var app = "Microsoft Teams"
  var button = "Send"
  var performed: [AgentStep] = []

  func resolveApp(_ name: String) -> String? { name }
  func observe() async throws -> ScreenState {
    ScreenState(
      app: app, window: "Chat",
      lines: [
        .control(ScreenControl(id: 1, kind: .item, label: "Sam")),
        .control(ScreenControl(id: 2, kind: .area, label: "Type a message", value: "")),
        .control(ScreenControl(id: 3, kind: .button, label: button)),
      ])
  }
  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    performed.append(step)
    if case .open(let name) = step { app = name }
  }
}

/// A task that starts while its request is still being said.
@MainActor struct HearingTests {
  private let pick = #"{"do":"click","id":1}"#
  private let type = #"{"do":"type","id":2,"text":"Hi"}"#
  private let send = #"{"do":"click","id":3}"#
  private let done = #"{"do":"answer","text":"Done."}"#
  private let teams = ["Microsoft Teams"]

  private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<600 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    fatalError("Timed out waiting for \(what)")
  }

  private func start(_ world: ChatWorld, _ brain: HearingBrain, already: [String] = []) -> AgentLoop {
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true) }
    loop.start(
      goal: "Go to Teams, find Sam", granted: teams, brain: brain, isHearing: true, already: already)
    return loop
  }

  private func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }

  func startsAtOnceAndHoldsWhatCannotBeUndone() async throws {
    for (reply, step) in [
      (type, AgentStep.type(id: 2, text: "Hi", submit: false)), (send, .click(3)),
      (#"{"do":"press","key":"enter"}"#, .press(.enter)),
    ] {
      let world = ChatWorld()
      let brain = HearingBrain([pick, reply, done])
      let loop = start(world, brain)
      try await waitUntil("the first step") { world.performed == [.click(1)] }
      try await settle()
      expect(world.performed == [.click(1)] && loop.state.isActive, "held: \(step)")
      let prompts = await brain.prompts
      expect(prompts.count == 2, "waiting asks the model nothing")
      expect(prompts[0].contains("still speaking"))

      // The last words change nothing, so the step that waited runs without a new decision.
      expect(loop.hear("Go to Teams, find Sam", isComplete: true))
      expect(!loop.isHearing)
      if reply == type {
        try await waitUntil("the held step") { !loop.state.isActive }
        expect(world.performed == [.click(1), step])
        let count = await brain.prompts.count
        expect(count == 3)
      } else {
        // Sending was never asked for, so it now asks as it always does.
        try await waitUntil("approval or step") {
          if case .confirming = loop.state { true } else { world.performed.count == 2 }
        }
      }
      loop.stop()
    }
  }

  func doesNotEndBeforeTheLastWord() async throws {
    let world = ChatWorld()
    let brain = HearingBrain([done, type, done])
    let loop = start(world, brain)
    try await waitUntil("the first decision") { await brain.prompts.count == 1 }
    try await settle()
    expect(loop.state.isActive, "an answer to half a request is not given")
    expect(loop.hear("Go to Teams, find Sam and say hi to him", isComplete: true))
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed == [.type(id: 2, text: "Hi", submit: false)])
    expect(loop.goal == "Go to Teams, find Sam and say hi to him")
    let last = await brain.prompts[1]
    expect(last.contains("say hi to him") && !last.contains("still speaking"))
  }

  func wordsAddedKeepTheWorkGoing() async throws {
    let world = ChatWorld()
    let brain = HearingBrain([pick, type, done], isOpen: false)
    let loop = start(world, brain)
    try await waitUntil("a decision under way") { await brain.prompts.count == 1 }
    expect(loop.hear("Go to Teams and find Sam and say hi", isComplete: false))
    await brain.open()
    try await waitUntil("the step") { world.performed == [.click(1)] }
    try await settle()
    expect(world.performed.count == 1 && loop.isHearing, "typing still waits")
    expect(loop.discardedPlanCount == 0)
    loop.hear("Go to Teams and find Sam and say hi", isComplete: true)
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed.count == 2)
  }

  func misheardWordsDropThePlan() async throws {
    let world = ChatWorld()
    let brain = HearingBrain([pick, done], isOpen: false)
    let loop = start(world, brain)
    try await waitUntil("a decision under way") { await brain.prompts.count == 1 }
    expect(loop.hear("Go to Teams, find Pam", isComplete: true))
    await brain.open()
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed.isEmpty, "Sam was never meant")
    let prompts = await brain.prompts
    expect(prompts.count == 2 && prompts[1].contains("misheard"))
  }

  func approvalsWaitForTheWholeRequest() async throws {
    let world = ChatWorld()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: true, serious: true) }
    loop.start(
      goal: "Go to Teams, find Sam", granted: teams,
      brain: HearingBrain([#"{"do":"open","app":"Notes"}"#, done]), isHearing: true)
    try await settle()
    expect(world.performed.isEmpty && loop.state == .thinking, "nobody is asked while speaking")
    loop.hear("Go to Teams, find Sam and open Notes", isComplete: true, granted: ["Notes"])
    try await waitUntil("end") { !loop.state.isActive }
  }

  func stopPauseAndSilence() async throws {
    // Stop works while a step waits, and nothing can be heard after it.
    var world = ChatWorld()
    var loop = start(world, HearingBrain([type]))
    try await settle()
    loop.stop()
    expect(!loop.isHearing && !loop.hear("Go to Teams, find Sam and say hi", isComplete: true))
    try await settle()
    expect(world.performed.isEmpty)

    // A pause outlives the last word.
    world = ChatWorld()
    loop = start(world, HearingBrain([type, type, done]))
    try await settle()
    expect(loop.yieldToUser())
    expect(loop.hear("Go to Teams, find Sam and say hi", isComplete: true))
    try await settle()
    expect(world.performed.isEmpty && loop.isPaused)
    loop.resume()
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed.count == 1)

    // The end never comes.
    world = ChatWorld()
    loop = AgentLoop(world: world)
    loop.hearingTimeout = .milliseconds(40)
    loop.start(goal: "Go to Teams", granted: teams, brain: HearingBrain([type]), isHearing: true)
    try await waitUntil("the deadline") { !loop.state.isActive }
    expect(world.performed.isEmpty)

    // The screen changed while the step waited: it is decided again.
    world = ChatWorld()
    let brain = HearingBrain([type, done])
    loop = start(world, brain)
    try await settle()
    world.app = "Notes"
    loop.hear("Go to Teams, find Sam", isComplete: true)
    try await waitUntil("end") { !loop.state.isActive }
    let count = await brain.prompts.count
    expect(world.performed.isEmpty && count == 2)
  }

  func knowsWhatWasDoneBefore() async throws {
    let brain = HearingBrain([done])
    let loop = start(ChatWorld(), brain, already: ["open Teams"])
    try await waitUntil("a prompt") { await brain.prompts.count == 1 }
    let prompt = await brain.prompts[0]
    expect(prompt.contains("Already done before you began: open Teams"))
    loop.stop()
  }

  func aPlainTaskIsNotHearing() async throws {
    let world = ChatWorld()
    let loop = AgentLoop(world: world)
    loop.start(goal: "Say hi", granted: teams, brain: HearingBrain([type, done]))
    expect(!loop.isHearing && !loop.hear("Say hi to all", isComplete: true))
    try await waitUntil("end") { !loop.state.isActive }
    expect(world.performed.count == 1)
  }

  func joinsTheRequest() {
    expect(EarlyRequest.covers("Go to Teams and then find Sam and", ["Go to Teams", "find Sam"]))
    expect(EarlyRequest.covers("go to teams, find sam", ["Go to Teams"]))
    // What was held back between or before the clauses must not go missing.
    expect(!EarlyRequest.covers("Delete it and go to Teams", ["Go to Teams"]))
    expect(!EarlyRequest.covers("Go to Teams, don't tell Alice, find Sam", ["Go to Teams", "find Sam"]))
    expect(!EarlyRequest.covers("Go to", ["Go to Teams"]) && !EarlyRequest.covers("Go", []))

    var request = EarlyRequest(clauses: ["Go to Teams.", "find Sam"])
    request.add("say hi")
    expect(request.text == "Go to Teams, find Sam, say hi")
    // The next phrase brings only its own words, or the whole request once more.
    expect(request.end("Go to Teams and open the", isUncertain: true) == "Go to Teams and open the")
    expect(request.end("files tab", isUncertain: false) == "Go to Teams and open the files tab")
    expect(
      request.end("Go to Teams and open the files tab now", isUncertain: false)
        == "Go to Teams and open the files tab now")
    expect(request.isUncertain, "one unclear phrase is enough to ask")
  }

  func tellsHowARequestEnds() {
    func ending(_ text: String, _ isUncertain: Bool = false) -> EarlyRequest.Ending {
      EarlyRequest.ending(of: text, isUncertain: isUncertain)
    }
    expect(ending("Go to Teams and find Sam") == .complete)
    expect(ending("Go to Teams and open the") == .unfinished && ending("um") == .unfinished)
    expect(ending("never mind") == .takenBack)
    expect(ending("Go to Teams and find Sam", true) == .review)
    expect(ending("Go to Teams and delete the chat") == .review)
  }

  func leavesTimeToCallOffWhatIsRisky() {
    func delay(_ text: String, patient: Bool = false) -> Duration {
      EarlyRequest.delay(of: .agent, for: text, isPatient: patient)
    }
    expect(delay("find the chat with Sam") == .milliseconds(300))
    expect(delay("delete this email") == .milliseconds(650))
    expect(delay("find the chat with Sam", patient: true) == .milliseconds(1300))
    expect(EarlyRequest.delay(of: .open("Notes"), for: "Open Notes", isPatient: false) == .zero)
  }

  func all() async throws {
    leavesTimeToCallOffWhatIsRisky()
    joinsTheRequest()
    tellsHowARequestEnds()
    try await startsAtOnceAndHoldsWhatCannotBeUndone()
    try await doesNotEndBeforeTheLastWord()
    try await wordsAddedKeepTheWorkGoing()
    try await misheardWordsDropThePlan()
    try await approvalsWaitForTheWholeRequest()
    try await stopPauseAndSilence()
    try await knowsWhatWasDoneBefore()
    try await aPlainTaskIsNotHearing()
  }
}
