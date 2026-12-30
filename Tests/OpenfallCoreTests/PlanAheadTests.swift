import Foundation

@testable import OpenfallCore

/// A made-up travel page: typing a city opens a list of suggestions above the rest, which moves all
/// numbers, and "Search" leads to another page.
@MainActor private final class TripWorld: AgentWorld {
  var to = ""
  var picked = ""
  var isListOpen = false
  var page = "form"
  var performed: [AgentStep] = []
  /// The list comes only after this many looks.
  var listDelay = 0
  /// "Search" shows this instead of the results.
  var trouble: String?
  var extra: [ScreenLine] = []
  var isDirect = false
  /// Shown in the address bar, when there is one.
  var site = ""
  /// Clicking "Search" does nothing.
  var isDead = false
  /// Typing changes to this site.
  var nextSite: String?
  private var looks = 0

  func resolveApp(_ name: String) -> String? { name }
  func observe() async throws -> ScreenState {
    var lines: [ScreenLine] = []
    var id = 0
    func add(_ kind: ScreenControl.Kind, _ label: String, _ value: String = "", focused: Bool = false) {
      id += 1
      lines.append(.control(ScreenControl(id: id, kind: kind, label: label, value: value, isFocused: focused)))
    }
    if page == "results" {
      lines.append(.text("12 trips to \(picked)"))
      add(.button, "Cheapest")
      add(.button, "Book")
      return ScreenState(app: "Browser", window: "Results", isBrowser: true, lines: lines)
    }
    if isListOpen {
      looks += 1
      if looks > listDelay {
        add(.item, "Lisbon (LIS), Portugal")
        add(.item, "Lisbon Falls, Maine")
        add(.item, "Porto (OPO), Portugal")
      }
    }
    add(.field, "From", "Bern")
    add(.field, "To", picked.isEmpty ? to : picked, focused: isListOpen)
    add(.checkbox, "Direct only", isDirect ? "on" : "")
    add(.button, "Search")
    lines += extra
    if !site.isEmpty {
      lines.append(
        .control(ScreenControl(id: id + 1, kind: .field, label: "Address", value: site, isAddressBar: true, isBrowserUI: true)))
    }
    return ScreenState(app: "Browser", window: "Trips", isBrowser: true, lines: lines)
  }
  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    performed.append(step)
    switch step {
    case .type(let id, let text, _) where screen.control(id)?.label == "To":
      (to, isListOpen, looks) = (text, true, 0)
    case .click(let id):
      let label = screen.control(id)?.label ?? ""
      if label.contains("(") { (picked, isListOpen) = (String(label.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces), false) }
      if label == "Direct only" { isDirect.toggle() }
      if label == "Search", !isDead {
        if let trouble { extra = [.text(trouble)] } else { page = "results" }
      }
    case .type where nextSite != nil: site = nextSite!
    default: break
    }
  }
}

/// One conversation that breaks off, is slow, or both.
private actor Shaky {
  private(set) var calls = 0
  let ask: @Sendable (Int) async throws -> String
  init(_ ask: @escaping @Sendable (Int) async throws -> String) { self.ask = ask }
  func answer() async throws -> (String, tokens: Int) {
    calls += 1
    let call = calls
    return (try await ask(call), 1)
  }
}

@MainActor struct PlanAheadTests {
  private let done = #"{"do":"answer","text":"looked"}"#

  func all() async throws {
    try readsNamesAndTheEnd()
    findsByName()
    knowsWhenAnAnswerIsWanted()
    asksLess()
    try await fillsAFormThatMovesInOneReply()
    try await waitsForWhatComesLate()
    try await looksFirstBeforeAnythingSerious()
    try await staysOnePageAhead()
    try await saysDoneOnlyWithProof()
    try await oneYesHoldsForTheForm()
    try await dropsWhatHasNoGround()
    keepsWhatIsPrivate()
    try await survivesAShakyLine()
  }

  private func run(
    _ world: TripWorld, _ replies: [String], goal: String = "pick a direct trip to Lisbon"
  ) async throws -> (loop: AgentLoop, brain: AgentScriptedBrain) {
    let brain = AgentScriptedBrain(replies: replies)
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals() }
    loop.start(goal: goal, granted: ["Browser"], brain: brain)
    for _ in 0..<1200 where loop.state.isActive {
      if case .confirming = loop.state { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    return (loop, brain)
  }

  func readsNamesAndTheEnd() throws {
    let plan = try AgentPrompt.parsePlan(
      #"{"steps":[{"do":"url","text":"https://example.com"},{"do":"type","name":"To","text":"Lisbon"},{"do":"click","name":"Lisbon","kind":"item"}],"finish":{"say":"Set.","see":"Lisbon"}}"#)
    expect(plan.items.count == 3 && plan.finish == PlannedFinish(say: "Set.", see: "Lisbon"))
    expect(plan.items[1] == .later(LaterStep(.type(text: "Lisbon", submit: false), name: "To")))
    expect(plan.items[2] == .later(LaterStep(.click, name: "Lisbon", kind: .item)))
    // A number is from the screen the model saw, and says nothing about the page it goes to.
    let mixed = try AgentPrompt.parsePlan(
      #"{"steps":[{"do":"open","app":"Notes"},{"do":"click","id":2}],"finish":{"say":"a","see":"b"}}"#)
    expect(mixed.items.count == 1 && mixed.finish == nil, "a shortened list cannot be the end")
    // Without a proof there is no end, and one step can bring its end too.
    expect(try AgentPrompt.parsePlan(#"{"do":"click","id":1,"finish":{"say":"Done"}}"#).finish == nil)
    expect(try AgentPrompt.parsePlan(#"{"do":"click","id":1,"finish":{"say":"Done","see":"x"}}"#).finish != nil)
    expect(try AgentPrompt.parsePlan(#"{"do":"click","id":1,"finish":{"say":"Done","see":["x"," ","y"]}}"#).finish == PlannedFinish(say: "Done", see: "x", "y"))
    expect(try AgentPrompt.parsePlan(#"{"do":"click","id":1,"finish":{"say":"Done","see":7}}"#).finish == nil)
    expect(throws: Problem.self) { _ = try AgentPrompt.parsePlan(#"{"do":"type","name":"To"}"#) }
  }

  func findsByName() {
    func screen(_ labels: [String], kind: ScreenControl.Kind = .button, hidden: Set<Int> = []) -> ScreenState {
      ScreenState(
        app: "A", window: "w",
        lines: labels.enumerated().map { .control(ScreenControl(id: $0.offset + 1, kind: kind, label: $0.element)) },
        hidden: hidden)
    }
    expect(screen(["Open", "Open file"]).named("open", kind: nil, forTyping: false) == .one(1), "the whole name wins")
    expect(screen(["Lisbon (LIS)", "Porto"]).named("Lisbon", kind: nil, forTyping: false) == .one(1))
    expect(screen(["Lisbon (LIS)", "Lisbon Falls"]).named("Lisbon", kind: nil, forTyping: false) == .several)
    expect(screen(["Sizes", "Size"]).named("Size", kind: nil, forTyping: false) == .one(2), "no pieces of words")
    expect(screen(["Next", "Next"], hidden: [1]).named("Next", kind: nil, forTyping: false) == .one(1))
    expect(screen(["To"]).named("To", kind: nil, forTyping: true) == .none, "a button takes no text")
  }

  func knowsWhenAnAnswerIsWanted() {
    for goal in [
      "what is on my calendar", "find me the cheapest flight", "open the board and tell me what failed",
      "how many jobs are red", "Is the build green?", "go to the shop and check the price of tea",
      "summarize this page", "open Mail and see who wrote",
    ] { expect(PlanAhead.wantsAnswer(goal), goal) }
    for goal in [
      "show me only the Kappa jobs", "open the settings tab", "turn on dark mode", "pick a direct trip to Lisbon",
      "create a new thread and choose the fast model",
    ] { expect(!PlanAhead.wantsAnswer(goal), goal) }
  }

  func asksLess() {
    func asks(_ step: AgentStep, _ controls: [ScreenControl], goal: String, browser: Bool = true) -> Bool {
      let verdict = AgentPolicy.decide(
        step, on: ScreenState(app: "A", window: "w", isBrowser: browser, lines: controls.map { .control($0) }),
        goal: goal, granted: ["A"], approvals: Approvals())
      return if case .confirm = verdict { true } else { false }
    }
    let to = ScreenControl(id: 1, kind: .field, label: "To")
    for submit in [false, true] {
      expect(!asks(.type(id: 1, text: "LIS", submit: submit), [to], goal: "find trips to Lisbon"), "a code for a city")
    }
    for text in ["sam@example.com", "+41 79 555 01 23", "sk1a2b3c4d5e6f7g8h9"] {
      expect(asks(.type(id: 1, text: text, submit: false), [to], goal: "find trips to Lisbon"), text)
      expect(!asks(.type(id: 1, text: text, submit: false), [to], goal: "find trips for \(text)"), "given: \(text)")
    }
    let draft = ScreenControl(id: 2, kind: .area, label: "Ask anything", value: "half a thought")
    func search(_ isFocused: Bool) -> ScreenControl {
      ScreenControl(id: 3, kind: .field, label: "Search models", value: "fast", isSearch: true, isFocused: isFocused)
    }
    expect(!asks(.press(.enter), [draft, search(true)], goal: "choose the fast model"), "Return in the list, not the draft")
    let active = ScreenControl(id: 2, kind: .area, label: "Ask anything", value: "half a thought", isFocused: true)
    expect(asks(.press(.enter), [active, search(false)], goal: "choose the fast model"), "this would send the draft")
    let note = ScreenControl(id: 4, kind: .area, label: "Write a message")
    expect(asks(.type(id: 4, text: "On my way", submit: true), [note], goal: "look at my chat"))
  }

  func fillsAFormThatMovesInOneReply() async throws {
    let world = TripWorld()
    let (loop, brain) = try await run(
      world,
      [
        #"{"steps":[{"do":"type","id":2,"text":"Lisbon"},{"do":"click","name":"Lisbon (LIS)"},{"do":"click","id":3},{"do":"click","id":4}],"finish":{"say":"Here are the trips.","see":"trips to Lisbon"}}"#
      ])
    expect(loop.state == .finished("Here are the trips."), "\(loop.state)")
    expect(world.performed == [.type(id: 2, text: "Lisbon", submit: false), .click(1), .click(3), .click(4)])
    let calls = await brain.callCount
    expect(calls == 1, "one reply for the whole task")
  }

  func waitsForWhatComesLate() async throws {
    let world = TripWorld()
    world.listDelay = 6
    let (loop, _) = try await run(
      world, [#"{"steps":[{"do":"type","id":2,"text":"Lisbon"},{"do":"click","name":"Lisbon (LIS)"}]}"#, done])
    expect(world.picked == "Lisbon" && loop.state == .finished("looked"))
    // What never comes is not pressed, and what was meant to follow is left too.
    let other = TripWorld()
    let (end, brain) = try await run(
      other, [#"{"steps":[{"do":"type","id":2,"text":"Rome"},{"do":"click","name":"Rome"},{"do":"click","name":"Search"}]}"#, done])
    expect(other.performed.count == 1 && end.state == .finished("looked"))
    let prompts = await brain.prompts
    expect(prompts.last?.contains("it did not appear") == true && prompts.last?.contains("1 more after it") == true)
  }

  func looksFirstBeforeAnythingSerious() async throws {
    let world = TripWorld()
    world.picked = "Lisbon"
    let (_, brain) = try await run(
      world, [#"{"steps":[{"do":"click","id":4},{"do":"click","name":"Book"}]}"#, done], goal: "book a trip to Lisbon")
    expect(world.performed == [.click(4)], "a button nobody has seen is not pressed when it matters")
    let prompts = await brain.prompts
    expect(prompts.last?.contains("the screen has to be looked at first") == true)
    // Two things with the name: the model chooses, not chance.
    let several = TripWorld()
    let (_, asked) = try await run(
      several, [#"{"steps":[{"do":"type","id":2,"text":"Lisbon"},{"do":"click","name":"Lisbon"}]}"#, done])
    let text = await asked.prompts.last
    expect(several.performed.count == 1 && text?.contains("several things are called") == true)
  }

  func staysOnePageAhead() async throws {
    let seen = ScreenState(app: "A", window: "w", lines: [.control(ScreenControl(id: 1, kind: .button, label: "Go"))])
    let now = ScreenState(app: "B", window: "w", lines: [.control(ScreenControl(id: 1, kind: .button, label: "Go now"))])
    expect(PlanAhead.resolve(PlannedStep(item: .now(.click(1)), shown: seen), on: now) == .drop("another app is in front"))
    // The same button with a question in front of it.
    let save = ScreenControl(id: 1, kind: .button, label: "Save")
    let before = ScreenState(app: "A", window: "w", lines: [.control(save)])
    let asked = ScreenState(
      app: "A", window: "w", lines: [.control(save), .control(ScreenControl(id: 2, kind: .button, label: "Cancel"))])
    expect(PlanAhead.resolve(PlannedStep(item: .now(.click(1)), shown: before), on: asked) == .drop("the screen has to be looked at first"))
    // Return: into a field it picks or searches, into a message it would send.
    func enter(_ control: ScreenControl) -> Bool {
      let screen = ScreenState(app: "A", window: "w", lines: [.control(control)])
      return PlanAhead.resolve(PlannedStep(item: .now(.press(.enter)), shown: seen), on: screen) == .step(.press(.enter))
    }
    expect(enter(ScreenControl(id: 1, kind: .field, label: "To", isFocused: true)))
    expect(!enter(ScreenControl(id: 1, kind: .area, label: "Text", isFocused: true)))
    expect(!enter(ScreenControl(id: 1, kind: .field, label: "Message", isFocused: true)))
    // Never into a password, whatever it is called.
    let secret = ScreenState(
      app: "A", window: "w", lines: [.control(ScreenControl(id: 1, kind: .field, label: "Code", isSecure: true))])
    expect(
      PlanAhead.resolve(PlannedStep(item: .later(LaterStep(.type(text: "1", submit: false), name: "Code")), shown: seen), on: secret)
        == .drop("password fields are off limits"))
  }

  func saysDoneOnlyWithProof() async throws {
    let go = #"{"do":"click","id":4,"finish":{"say":"Here are the trips.","see":"trips to Lisbon"}}"#
    for trouble in ["Something went wrong", "Nothing found"] {
      let world = TripWorld()
      world.picked = "Lisbon"
      world.trouble = trouble
      let (loop, brain) = try await run(world, [go, done])
      expect(loop.state == .finished("looked"), "\(trouble): the model looks again")
      let calls = await brain.callCount
      expect(calls == 2)
    }
    func reached(_ now: [ScreenLine], see: String = "Kappa", goal: String = "show only Kappa", before: [ScreenLine] = [.text("Kappa")]) -> Bool {
      PlanAhead.isReached(
        PlannedFinish(say: "x", see: see), from: ScreenState(app: "A", window: "w", lines: before),
        to: ScreenState(app: "A", window: "w", lines: now), goal: goal)
    }
    expect(!reached([.text("Kappa")]), "it was there before")
    expect(reached([.text("14 Kappa jobs")]))
    // As SCREEN shows it: short lines together. All must be there, and one must be new.
    expect(reached([.text("Job number 18"), .text("Kappa")], see: "Job number 18 | Kappa"))
    expect(!reached([.text("Kappa"), .text("Job number 2")], see: "Kappa | Job number 18"))
    expect(!reached([.text("Kappa"), .text("Orion")], see: "Kappa | Orion", before: [.text("Kappa"), .text("Orion")]))
    expect(reached([.text("Opened job 143")], see: "Opened 143") && !reached([.text("Opened job 1434")], see: "Opened 143"))
    expect(!reached([.text("Opened the list of all the jobs, 143 of them")], see: "Opened 143"), "too far apart")
    expect(!reached([.text("Sent 13")], see: "Sent", before: [.text("Sent 12")]), "something else counted on")
    expect(!reached([.text("Payment scheduled to be completed")], see: "Payment completed"))
    let rows: [ScreenLine] = [.text("Order 7"), .text("Closed"), .text("Order 8"), .text("Open")]
    expect(!reached(rows, see: "Order 7 | Open"), "that is the next order")
    expect(reached(rows, see: "Order 7 | Closed") && !reached(rows, see: "Closed | Order 7"))
    let other = PlanAhead.isReached(
      PlannedFinish(say: "x", see: "Order 7 | Open"), from: ScreenState(app: "A", window: "Home", lines: []),
      to: ScreenState(app: "A", window: "Orders", lines: rows), goal: "open order 7")
    expect(!other, "a new page is no excuse")
    func titled(_ old: String, _ new: String, see: String, goal: String = "go to the next page") -> Bool {
      PlanAhead.isReached(
        PlannedFinish(say: "x", see: see), from: ScreenState(app: "A", window: old, lines: []), to: ScreenState(app: "A", window: new, lines: []),
        goal: goal)
    }
    expect(titled("Page 1", "Page 2", see: "Page 2") && !titled("Page 1", "Page 2", see: "Page 3"))
    expect(!titled("Inbox (12)", "Inbox (13)", see: "Inbox"), "that is new mail")
    expect(!titled("Sent (12)", "Sent (13)", see: "Sent 13", goal: "send Sam a note"))
    let far7 = [ScreenLine.text("Order 7"), .text("Open")] + (1...9).map { .text("Row \($0)") }
    expect(!reached(far7 + [.text("Open today")], see: "Order 7 | Open", before: far7), "the news is elsewhere")
    expect(!reached([.text("Sent an hour ago"), .text("Sam")], see: "Sent", goal: "send Sam a note", before: [.text("Sent a minute ago"), .text("Sam")]))
    expect(!reached([.text("Not opened: job 143")], see: "Opened 143"))
    expect(!reached([.text("Opened 7 of 143")], see: "Opened 143"), "another number is another thing")
    let far = (1...12).map { ScreenLine.text("Row \($0)") }
    expect(!reached([.text("Order 9")] + far + [.text("Paid")], see: "Order 9 | Paid"), "the state of another row")
    expect(reached([.text("Order 9"), .text("Blue lamp"), .text("Paid")] + far, see: "Order 9 | Paid"))
    for (line, see) in [("Message not sent", "sent"), ("Kappa isn’t selected", "selected"), ("Your draft was never saved", "saved")] {
      expect(!reached([.text(line)], see: see), line)
    }
    expect(reached([.text("No unread mail")], see: "No unread mail"))
    expect(!reached([.text("Kappa 7"), .text("Error: could not filter")]))
    expect(!reached([.text("14 Kappa jobs")], goal: "how many Kappa jobs are there"), "a question is answered from the screen")
    expect(!reached([.text("Kappa now"), .control(ScreenControl(id: 1, kind: .button, label: "Cancel"))]), "it asks something")
    // A tag that is switched on now.
    func tag(_ value: String) -> [ScreenLine] { [.control(ScreenControl(id: 1, kind: .item, label: "Kappa", value: value))] }
    expect(reached(tag("selected"), before: tag("")))
    // A message that still stands in its field was not sent.
    let field: [ScreenLine] = [.control(ScreenControl(id: 1, kind: .area, label: "Message", value: "On my way"))]
    expect(!reached(field, see: "On my way", goal: "tell Sam I'm on my way"))
    expect(reached([.text("On my way")], see: "On my way", goal: "tell Sam I'm on my way"))
  }

  func oneYesHoldsForTheForm() async throws {
    let world = TripWorld()
    world.site = "trips.example/form"
    let type = #"{"do":"type","id":1,"text":"sam@example.com"}"#
    let again = #"{"do":"type","id":1,"text":"kim@example.com"}"#
    let (loop, _) = try await run(world, [type, again, done])
    guard case .confirming = loop.state else { return expect(false, "\(loop.state)") }
    loop.respond(true)
    for _ in 0..<400 where loop.state.isActive {
      if case .confirming = loop.state { return expect(false, "asked again for the same thing") }
      try await Task.sleep(for: .milliseconds(5))
    }
    expect(world.performed.count == 2)
    // A number is another matter than an address, and is asked about each time.
    let numbers = TripWorld()
    numbers.site = "trips.example/form"
    let (third, _) = try await run(numbers, [
      type, #"{"do":"type","id":1,"text":"kim@example.com,DE89 3704 0044 0532 0130 00"}"#, #"{"do":"type","id":1,"text":"4111 1111 1111 1111"}"#, done,
    ])
    var questions = 0
    for _ in 0..<600 where third.state.isActive {
      if case .confirming = third.state { questions += 1; third.respond(true) }
      try await Task.sleep(for: .milliseconds(5))
    }
    expect(questions == 3, "\(questions)")
    // Two forms on one page, and two records at one address.
    func page(_ address: String) -> ScreenState {
      ScreenState(app: "Browser", window: "Form", isBrowser: true, lines: [
        .control(ScreenControl(id: 9, kind: .field, label: "Address", value: address, isAddressBar: true, isBrowserUI: true)),
        .control(ScreenControl(id: 1, kind: .field, label: "Name")), .control(ScreenControl(id: 2, kind: .field, label: "Email")),
        .control(ScreenControl(id: 3, kind: .button, label: "Save")), .control(ScreenControl(id: 4, kind: .field, label: "Email")),
        .control(ScreenControl(id: 5, kind: .button, label: "Save")),
      ])
    }
    let first = page("trips.example/edit?id=1")
    expect(first.form(around: 1) == first.form(around: 2) && first.form(around: 1) != first.form(around: 4))
    expect(first.form(around: 1) != page("trips.example/edit?id=2").form(around: 1))
    // Another site is another question.
    let other = TripWorld()
    other.site = "trips.example/form"
    other.nextSite = "elsewhere.example/form"
    let (end, _) = try await run(other, [type, again, done])
    end.respond(true)
    for _ in 0..<400 where other.performed.isEmpty || end.state == .thinking || end.state == .acting {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard case .confirming = end.state else { return expect(false, "\(end.state)") }
    expect(other.performed.count == 1)
    end.stop()
  }

  func dropsWhatHasNoGround() async throws {
    // "Search" does nothing: what follows was meant for the page it opens, not for this one.
    let world = TripWorld()
    world.picked = "Lisbon"
    world.isDead = true
    let (loop, _) = try await run(
      world, [#"{"steps":[{"do":"click","id":4},{"do":"type","name":"To","text":"Porto"}]}"#, done])
    expect(world.performed == [.click(4)] && loop.state == .finished("looked"), "\(world.performed)")
    // An app that is not there: the rest does not happen in the one in front.
    final class NoApps: AgentWorld {
      var performed: [AgentStep] = []
      func resolveApp(_ name: String) -> String? { nil }
      func observe() async throws -> ScreenState {
        ScreenState(
          app: "Browser", window: "Trips", isBrowser: true,
          lines: [.control(ScreenControl(id: 1, kind: .field, label: "To"))])
      }
      func perform(_ step: AgentStep, on screen: ScreenState) async throws { performed.append(step) }
    }
    let empty = NoApps()
    let brain = AgentScriptedBrain(replies: [
      #"{"steps":[{"do":"open","app":"Ghost"},{"do":"type","name":"To","text":"Porto"}]}"#, done,
    ])
    let other = AgentLoop(world: empty)
    other.approvals = { Approvals() }
    other.start(goal: "write Porto in Ghost", granted: ["Browser"], brain: brain)
    for _ in 0..<600 where other.state.isActive { try await Task.sleep(for: .milliseconds(5)) }
    expect(empty.performed.isEmpty && other.state == .finished("looked"), "\(empty.performed) \(other.state)")
  }

  func keepsWhatIsPrivate() {
    func asks(
      _ text: String, in label: String = "Name", page: String = "", carried: Int = 0, goal: String = "find a trip",
      tab: String = "", kind: ScreenControl.Kind = .field, submit: Bool = false
    ) -> Bool { reason(text, in: label, page: page, carried: carried, goal: goal, tab: tab, kind: kind, submit: submit) != nil }
    func reason(
      _ text: String, in label: String = "Name", page: String = "", carried: Int = 0, goal: String = "find a trip",
      tab: String = "", kind: ScreenControl.Kind = .field, submit: Bool = false
    ) -> String? {
      let screen = ScreenState(
        app: "A", window: "w", isBrowser: true,
        lines: [.text(page), .control(ScreenControl(id: 1, kind: kind, label: label, isSearch: label == "Search")), .text(tab)],
        browserLines: [2])
      let mail = ScreenState(app: "Mail", window: "", lines: [.text("About Project Blue Heron, call Sam in Lisbon. Code 48213, from your account page, sam@example.com")])
      let verdict = AgentPolicy.decide(
        .type(id: 1, text: text, submit: submit), on: screen, goal: goal, granted: ["A"], approvals: Approvals(),
        elsewhere: [mail.allWords], carried: carried)
      return if case .confirm(let reason) = verdict { reason } else { nil }
    }
    expect(asks("Project Blue Heron") && asks("Project Blue Heron", in: "Search"), "three words read in the mail")
    expect(asks("sam@example.com", in: "Search"), "a search field reads along too")
    expect(!asks("Project Blue Heron", goal: "find a trip for project blue heron"))
    expect(!asks("Project Blue Heron", page: "News of Project Blue Heron"), "the page has it already")
    expect(asks("Project Blue Heron flights", in: "Search") && asks("my 48213 trip"), "inside other words too")
    expect(reason("sam@example.com") != reason("Project Blue Heron"), "a yes to an address is none to a text")
    expect(asks(Array(repeating: "word", count: 350).joined(separator: " ") + " Project Blue Heron", goal: "write something word"))
    let far = ScreenState(app: "Mail", window: "", lines: [.text(String(repeating: "blah ", count: 400) + "deep secret plan")])
    expect(far.allWords.contains("deep secret plan"), "a long mail is read to its end")
    expect(!asks("trips from your account page"), "everyday words are nobody's secret")
    expect(asks("Project Blue Heron", tab: "Project Blue Heron"), "the page does not see the other tabs")
    expect(asks("Project Blue Heron", in: "Search", kind: .area, submit: true))
    expect(!asks("cheap trips", in: "Search", kind: .area, submit: true))
    expect(!asks("Lisbon") && asks("Lisbon", carried: 6), "a word is a word; many of them are a text")
    expect(!asks("LIS") && !asks("cheap flights with a window seat", in: "Search"))
  }

  func survivesAShakyLine() async throws {
    let (fast, long) = (Duration.milliseconds(30), Duration.seconds(5))
    func ask(_ patience: Duration, _ line: Shaky) async throws -> String {
      try await AgentLoop.patiently(patience, [.milliseconds(1), .milliseconds(1)]) { try await line.answer() }.0
    }
    let broken = Shaky { call in
      if call < 3 { throw URLError(.networkConnectionLost) }
      return "third"
    }
    expect(try await ask(long, broken) == "third")
    // The first answer never comes; the second try beside it does.
    let stuck = Shaky { call in
      if call == 1 { try await Task.sleep(for: .seconds(20)) }
      return "call \(call)"
    }
    let began = ContinuousClock.now
    expect(try await ask(fast, stuck) == "call 2")
    expect(ContinuousClock.now - began < .seconds(2))
    // What is really wrong is said at once.
    let refused = Shaky { _ in throw Problem("ChatGPT HTTP 401") }
    do {
      _ = try await ask(long, refused)
      expect(false)
    } catch {}
    let calls = await refused.calls
    expect(calls == 1)
    expect(AgentLoop.isPassing(Problem("ChatGPT HTTP 503: busy")) && !AgentLoop.isPassing(Problem("ChatGPT HTTP 400: bad")))
  }
}
