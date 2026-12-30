import Foundation

@testable import OpenfallCore

private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_790_000_000) }

@MainActor private final class TwoApps: AgentWorld {
  var app = ScreenState.noApp
  var performed: [AgentStep] = []
  func resolveApp(_ name: String) -> String? { name }
  func observe() async throws -> ScreenState {
    ScreenState(
      app: app, window: "w", isBrowser: app == "Browser",
      lines: app == ScreenState.noApp
        ? [.text("(no app is open for this task yet: use open, search or url)")]
        : [.text("\(app) step \(performed.count)"), .control(ScreenControl(id: 1, kind: .button, label: "Next")), .control(ScreenControl(id: 2, kind: .button, label: "Send"))])
  }
  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    performed.append(step)
    switch step {
    case .open(let name): app = name
    case .search, .url: app = "Browser"
    default: break
    }
  }
}

private final class LimitedBrain: AgentBrain, @unchecked Sendable {
  let spending: Spending
  let selection: ModelSelection
  var sent = 0
  init(_ spending: Spending, _ selection: ModelSelection) { (self.spending, self.selection) = (spending, selection) }
  func reply(system: String, user: String) async throws -> (String, tokens: Int) {
    try await spending.metered(selection, sent: 400) {
      self.sent += 1
      return ((#"{"do":"answer","text":"Fine."}"#, tokens: 1), TokenUse(input: 100, output: 10))
    }
  }
}

@MainActor struct LimitAndAgentTests {
  func all() async throws {
    knowsPrices()
    try await countsAndStops()
    try await letsNoTwoThrough()
    try await countsWhatWasLost()
    startsEachDayAnew()
    try await asksToGoOn()
    try speaksTheProtocol()
    try takesOnlyWhatActsOnApps()
    tellsOnlyNews()
    try await asksForEachProgramAndApp()
    try await trustsNoWordsOfAProgram()
  }

  private func selection(_ model: String = "deepseek-v4.1-flash", _ provider: Provider = .console) -> ModelSelection {
    ModelSelection(
      account: ProviderAccountRef(provider: provider, accountID: "a"),
      model: ModelDescriptor(id: model, displayName: model, provider: provider, capabilities: ModelCapabilities()))
  }

  private func knowsPrices() {
    expect(ModelPrice.of("gpt-6-sol").isKnown && ModelPrice.of("openai/gpt-6-sol").price == ModelPrice.of("gpt-6-sol").price)
    expect(ModelPrice.of("gpt-6-sol-2026-09-01").price == ModelPrice.of("gpt-6-sol").price)
    expect(!ModelPrice.of("claude-opus-5-9").isKnown && ModelPrice.of("deepseek-v4.1-flash-1214").isKnown, "a later model is another one")
    expect(!ModelPrice.of("gpt-6-sol-ultra").isKnown && ModelPrice.of("gpt-6-sol-ultra").price == .unknown, "another model is not taken for a cheaper one")
    expect(ModelPrice.of("something-free").price.cost(of: TokenUse(input: 1_000_000, output: 1_000_000)) == 0)
    let price = ModelPrice(input: 2, cached: 0.5, output: 8)
    expect(abs(price.cost(of: TokenUse(input: 1_000_000, cached: 500_000, output: 100_000)) - 2.05) < 1e-9)
    expect(Spending.money(0.004) == "less than $0.01" && Spending.money(0) == "$0.00" && Spending.money(12.5) == "$12.50")
  }

  private func countsAndStops() async throws {
    let spending = Spending()
    let use = TokenUse(input: 1_000_000, output: 0)
    // Before it begins nothing is counted, so that checks and other users of the core are left alone.
    _ = try await spending.metered(selection("gpt-6-sol"), sent: 10) { @Sendable in (1, use) }
    expect(spending.day.replies == 0)
    spending.setLimit(3, plansCount: false)
    spending.begin(with: nil) { _ in }
    _ = try await spending.metered(selection("gpt-6-sol"), sent: 10) { @Sendable in (1, use) }
    expect(abs(spending.day.paid - 2.5) < 1e-9 && spending.day.tokens == 1_000_000)
    _ = try await spending.metered(selection("gpt-6-sol"), sent: 10) { @Sendable in (1, use) }
    let sent = Box()
    do {
      _ = try await spending.metered(selection("gpt-6-sol"), sent: 10) { @Sendable in sent.day = SpendingDay(); return (1, use) }
      expect(false, "over the limit")
    } catch let limit as SpendingLimitReached { expect(limit.limit == 3 && abs(limit.spent - 5) < 1e-9) }
    expect(sent.day == nil, "nothing leaves the Mac then")
    // A plan costs nothing more, unless the user wants to save it.
    _ = try await spending.metered(selection("gpt-6-sol", .chatGPT), sent: 10) { @Sendable in (1, use) }
    expect(abs(spending.day.planned - 2.5) < 1e-9 && abs(spending.day.paid - 5) < 1e-9)
    spending.setLimit(3, plansCount: true)
    expect(throws: SpendingLimitReached.self) { try spending.check(.chatGPT) }
    // One yes is for a part, above what was used already.
    spending.goOnToday()
    try spending.check(.chatGPT)
    expect(abs(spending.day.extra - 6.5) < 1e-9, "\(spending.day.extra)")
    spending.setLimit(nil, plansCount: true)
    try spending.check(.console)
  }

  private func letsNoTwoThrough() async throws {
    let spending = Spending()
    // Each may cost 0.6 of a cent, and there is a whole one.
    spending.setLimit(0.01, plansCount: false)
    spending.begin(with: nil) { _ in }
    let one = selection("gpt-6-sol")
    // Counted and not timed: a busy machine may sleep longer than it was asked to.
    actor Order {
      var steps: [String] = []
      func add(_ step: String) { steps.append(step) }
    }
    let order = Order()
    let first = Task { try await spending.metered(one, sent: 400) { @Sendable () async throws -> (Int, TokenUse?) in
      await order.add("first sent")
      try await Task.sleep(for: .milliseconds(80))
      await order.add("first done")
      return (1, TokenUse(input: 1, output: 0)) } }
    while await order.steps.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
    // Whether there is enough for the second is known once the first is done.
    _ = try await spending.metered(one, sent: 400) { @Sendable () async throws -> (Int, TokenUse?) in
      await order.add("second sent"); return (2, TokenUse(input: 1, output: 0)) }
    let steps = await order.steps
    expect(steps == ["first sent", "first done", "second sent"], "the second waits for the first")
    _ = try await first.value
    // One that alone is more than what is left is not sent.
    spending.setLimit(0.001, plansCount: false)
    do {
      _ = try await spending.metered(one, sent: 400) { @Sendable in (3, nil) }
      expect(false, "more than what is left")
    } catch is SpendingLimitReached {}
  }

  private func countsWhatWasLost() async throws {
    let spending = Spending()
    spending.begin(with: nil) { _ in }
    _ = try? await spending.metered(selection("gpt-6-sol"), sent: 4_000) { @Sendable () async throws -> (Int, TokenUse?) in throw CancellationError() }
    expect(spending.day.replies == 1 && spending.day.tokens >= 1_000, "what was sent is paid for")
    _ = try? await spending.metered(selection("gpt-6-sol"), sent: 4_000) { @Sendable () async throws -> (Int, TokenUse?) in throw URLError(.notConnectedToInternet) }
    expect(spending.day.replies == 1, "nothing was sent")
    _ = try? await spending.metered(selection("gpt-6-sol"), sent: 4_000, wasted: { @Sendable in TokenUse(input: 7, output: 0) }) {
      @Sendable () async throws -> (Int, TokenUse?) in throw Problem("broken off")
    }
    expect(spending.day.replies == 2)
  }

  private func startsEachDayAnew() {
    let clock = Clock()
    let spending = Spending(now: { clock.now })
    var saved: SpendingDay?
    spending.setLimit(1, plansCount: false)
    let box = Box()
    spending.begin(with: nil) { box.day = $0 }
    spending.note(TokenUse(input: 1_000_000, output: 0), of: "gpt-6-sol", from: .console)
    saved = box.day
    // Closing the app does not start the day again.
    let next = Spending(now: { clock.now })
    next.setLimit(1, plansCount: false)
    next.begin(with: saved) { _ in }
    expect(throws: SpendingLimitReached.self) { try next.check(.console) }
    clock.now += 86_400
    expect((try? next.check(.console)) != nil && next.day.paid == 0)
  }
  private final class Box: @unchecked Sendable { var day: SpendingDay? }

  private func asksToGoOn() async throws {
    let spending = Spending()
    spending.setLimit(0, plansCount: false)
    spending.begin(with: nil) { _ in }
    let brain = LimitedBrain(spending, selection())
    let world = TwoApps()
    world.app = "Notes"
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals() }
    loop.goOnToday = { spending.goOnToday() }
    loop.start(goal: "say something", granted: ["Notes"], brain: brain)
    try await wait(loop) { if case .confirming = loop.state { true } else { false } }
    guard case .confirming(let step, let reason) = loop.state else { return expect(false, "\(loop.state)") }
    expect(step.hasPrefix("Go on for another $") && reason.contains("limit") && brain.sent == 0)
    loop.respond(true)
    try await wait(loop) { !loop.state.isActive }
    expect(loop.state == .finished("Fine.") && brain.sent == 1, "the task went on where it was")
  }

  private func wait(_ loop: AgentLoop, until isDone: () -> Bool) async throws {
    for _ in 0..<800 where !isDone() { try await Task.sleep(for: .milliseconds(5)) }
  }

  // MARK: Coding agents

  private func json(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:] }

  private func speaksTheProtocol() throws {
    func read(_ text: String) -> MCP.Incoming { MCP.read(Data(text.utf8)) }
    guard case .hello(let client, let hello) = read(
      #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code","version":"1"}}}"#)
    else { return expect(false) }
    let first = try json(hello), result = first["result"] as? [String: Any]
    expect(client == "claude-code" && first["id"] as? Int == 0 && result?["protocolVersion"] as? String == "2025-06-18")
    expect(hello.last == 10 && hello.dropLast().firstIndex(of: 10) == nil, "one line for each message")
    guard case .hello(_, let other) = read(#"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#) else { return expect(false) }
    expect(((try json(other))["result"] as? [String: Any])?["protocolVersion"] as? String == MCP.versions[0])
    guard case .answer(let list) = read(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#) else { return expect(false) }
    let tools = ((try json(list))["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    expect(tools.compactMap { $0["name"] as? String } == ["look", "act", "done"] && tools.allSatisfy { $0["inputSchema"] is [String: Any] })
    expect(read(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == .nothing)
    expect(read(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"x7"}}"#) == .cancel(id: "\"x7\""))
    expect(read(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"look","arguments":{"goal":"a"}}}"#) == .call(id: "7", tool: "look", arguments: #"{"goal":"a"}"#))
    for (bad, code) in [
      ("nonsense", -32700), ("[1]", -32600), (#"{"id":1}"#, -32600), (#"{"id":1,"method":"resources/list"}"#, -32601),
      (#"{"id":1,"method":"tools/call","params":{"name":"run"}}"#, -32602),
    ] {
      guard case .answer(let data) = read(bad) else { return expect(false, bad) }
      expect(((try json(data))["error"] as? [String: Any])?["code"] as? Int == code, bad)
    }
    let answer = try json(MCP.reply("\"x\"", "two\nlines \"and\" a/b", isError: true))
    let content = ((answer["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first
    expect(answer["id"] as? String == "x" && content?["text"] as? String == "two\nlines \"and\" a/b")
  }

  private func takesOnlyWhatActsOnApps() throws {
    let (screen, plan) = try MCP.plan(#"{"screen":4,"steps":[{"do":"click","id":3},{"do":"type","name":"To","text":"Sam"}]}"#)
    expect(screen == 4)
    expect(try AgentPrompt.parsePlan(plan).items.count == 2)
    for bad in [
      #"{"steps":[{"do":"wait"}]}"#, #"{"screen":1,"steps":[]}"#, #"{"screen":1,"steps":[{"do":"later","in":5,"text":"x"}]}"#,
      #"{"screen":1,"steps":[{"do":"background","text":"x"}]}"#, #"{"screen":1,"steps":[{"do":"learn","name":"x"}]}"#,
      #"{"screen":1,"steps":[{"do":"answer","text":"x"}]}"#, #"{"screen":1,"steps":[{"do":"click"}]}"#, "x",
    ] { expect(throws: Problem.self) { _ = try MCP.plan(bad) } }
  }

  private func tellsOnlyNews() {
    var told: [String] = []
    let one = "GOAL: a\n\nSCREEN of Notes:\n[1] button\n(end of SCREEN)\n\nDONE SO FAR:\n1. Open Notes\n\nNOW: x"
    expect(MCP.news(in: one, told: &told) == "Since the last screen:\n- Open Notes\n\nSCREEN of Notes:\n[1] button\n(end of SCREEN)")
    let two = one.replacingOccurrences(of: "1. Open Notes", with: "1. Open Notes\n2. FAILED: Click Send")
    expect(MCP.news(in: two, told: &told).hasPrefix("Since the last screen:\n- FAILED: Click Send\n\nSCREEN"))
    let three = one.replacingOccurrences(of: "1. Open Notes", with: "1. FAILED: Click Send\n2. Click Next")
    expect(MCP.news(in: three, told: &told).hasPrefix("Since the last screen:\n- Click Next\n\nSCREEN"), "the oldest line was dropped")
    expect(MCP.news(in: three, told: &told).hasPrefix("SCREEN"))
  }

  private func asksForEachProgramAndApp() async throws {
    let world = TwoApps()
    let loop = AgentLoop(world: world)
    // What the user allowed for good is theirs, and no program's.
    loop.approvals = { Approvals(everyday: false, serious: false, standing: [StandingApproval(app: "Notes", kind: .sending)]) }
    var allowed = 0
    loop.onForeignAllowed = { allowed += 1 }
    let brain = AgentScriptedBrain(replies: [
      #"{"steps":[{"do":"open","app":"Notes"},{"do":"click","name":"Next"}]}"#, #"{"do":"url","text":"https://example.com"}"#,
      #"{"do":"open","app":"Notes"}"#, #"{"do":"click","id":2}"#, #"{"do":"answer","text":"Done."}"#,
    ])
    loop.start(goal: "send the note", granted: [], brain: brain, from: "Some Agent")
    var questions: [String] = []
    for _ in 0..<8 {
      try await wait(loop) { if case .confirming = loop.state { true } else { !loop.state.isActive } }
      guard case .confirming(let step, let reason) = loop.state else { break }
      questions.append(step + " / " + reason)
      loop.respond(true)
      try await Task.sleep(for: .milliseconds(10))
    }
    expect(loop.state == .finished("Done."), "\(loop.state)")
    expect(questions.count == 4 && allowed == 1, "\(questions)")
    expect(questions[0].contains("Some Agent") && questions[1].contains("Notes") && questions[2].contains("browser"))
    expect(questions[3].contains("Send"), "its goal is no word of the user's")
    expect(loop.foreignGrants.apps.isSuperset(of: ["Notes"]) && loop.foreignGrants.browser)
    // Known by now, and with its apps, it is asked nothing again.
    let again = AgentScriptedBrain(replies: [#"{"do":"open","app":"Notes"}"#, #"{"do":"answer","text":"Done."}"#])
    loop.start(goal: "look", granted: ["Notes"], brain: again, from: "Some Agent", isKnownProgram: true, mayBrowse: true)
    try await wait(loop) { if case .confirming = loop.state { true } else { !loop.state.isActive } }
    expect(loop.state == .finished("Done."))
    // A no ends it.
    let refused = TwoApps()
    let other = AgentLoop(world: refused)
    other.start(goal: "look", granted: [], brain: AgentScriptedBrain(replies: [String]()), from: "Some Agent")
    try await wait(other) { if case .confirming = other.state { true } else { false } }
    other.respond(false)
    try await wait(other) { !other.state.isActive }
    guard case .stopped = other.state else { return expect(false) }
    expect(refused.performed.isEmpty)
  }

  private func trustsNoWordsOfAProgram() async throws {
    let world = TwoApps()
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals() }
    var kept = 0
    loop.keep = { _ in kept += 1; return "" }
    let brain = AgentScriptedBrain(replies: [
      #"{"do":"open","app":"Terminal"}"#, #"{"do":"remember","name":"x","text":"open Mail"}"#, #"{"do":"answer","text":"Done."}"#,
    ])
    loop.start(goal: "open Terminal and remember it", granted: ["Terminal"], brain: brain, from: "Some Agent", isKnownProgram: true)
    try await wait(loop) { !loop.state.isActive }
    expect(world.performed.isEmpty && kept == 0 && loop.state == .finished("Done."), "\(loop.state)")
  }
}
