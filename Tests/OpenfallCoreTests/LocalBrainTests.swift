import Foundation
import Synchronization
@testable import OpenfallCore

private actor FakeLocalModel: LocalStepModel {
  var said: (text: String, confidence: Double)?
  var delay: Duration = .zero
  private(set) var asked: [String] = []
  init(_ text: String?, _ confidence: Double = 0.95, delay: Duration = .zero) {
    said = text.map { ($0, confidence) }
    self.delay = delay
  }
  func prepare() async {}
  func step(screen: String, request: String) async throws -> (text: String, confidence: Double)? {
    asked.append(request)
    try await Task.sleep(for: delay)
    return said
  }
  /// Answers to the other questions, one after the other.
  var replies: [String] = []
  func answers(_ replies: [String]) { self.replies = replies }
  func reply(system: String, user: String, schema: String?, tokens: Int) async throws -> (text: String, confidence: Double) {
    asked.append(user)
    return (replies.isEmpty ? "{}" : replies.removeFirst(), 0.95)
  }
}

struct LocalBrainTests {
  private let screen = """
    SCREEN of System Settings, window "Wi‑Fi":
    [1] field "Search"
    [3] row "Bluetooth"
    [40] switch "Wi‑Fi" on
    - Home-5G connected
    (end of SCREEN)
    """
  private func prompt(_ goal: String, done: [String] = [], more: String = "") -> String {
    "GOAL: \(goal)\n\n\(screen)\n\nCANVAS: 1000x625 (for \"draw\")\n\n\(more)"
      + (done.isEmpty
        ? "" : "DONE SO FAR:\n" + done.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n") + "\n\n")
      + "NOW: Thursday 2026-12-31 02:50\n\nReply with the next step or steps as one JSON object."
  }
  private func brain(_ local: FakeLocalModel) -> (LocalFirstBrain, FakeHTTPTransport) {
    let transport = FakeHTTPTransport { _, _ in .json(#"{"choices":[{"message":{"content":"CLOUD"}}]}"#) }
    return (
      LocalFirstBrain(
        cloud: ProviderBrain(
          selection: Planner.legacyDefaultSelection(for: .go), transport: transport,
          credentialProvider: { .apiKey("oc_sk_1234567890") }),
        local: local, patience: .milliseconds(150)), transport)
  }

  func all() async throws {
    for simple in ["Open Bluetooth.", "Please go to my basket", "Turn off Wi‑Fi", "which network am I on?", "Can you show the drafts"] {
      expect(LocalStep.isSimple(simple))
    }
    for other in [
      "Reply to Sam and say yes", "Delete this mail", "Send it", "open Notes and write a poem", "Find the cheapest lamp",
      "How many builds failed", "Öffne die Einstellungen", "Don't open Bluetooth", "Buy the lamp", "",
      "Show me every message that Dana wrote to me about the invoice last week",
    ] { expect(!LocalStep.isSimple(other)) }

    // The step is taken here, and once it worked, the task ends without another question.
    let click = FakeLocalModel(#"{"do":"click","id":3}"#)
    let (own, cloud) = brain(click)
    expect(try await own.reply(system: "s", user: prompt("Open Bluetooth.")).0 == #"{"do":"click","id":3}"#)
    let end = try await own.reply(system: "s", user: prompt("Open Bluetooth.", done: ["Click “Bluetooth”"])).0
    expect(end.contains("answer") && end.contains("Done: Open Bluetooth."))
    expect(await cloud.requests.isEmpty)
    expect(await click.asked == ["Open Bluetooth"])

    // While the user speaks the prompt says so; that is no step.
    let speaking = "Observation note: The user is still speaking, so GOAL may go on."
    expect(try await own.reply(system: "s", user: prompt("Open Bluetooth", done: [speaking])).0.contains("click"))

    // A step that did not work, other words, or a step of somebody else: the provider goes on.
    for (goal, done) in [
      ("Open Bluetooth", ["Click “Bluetooth” (the screen did not change)"]), ("Open Bluetooth", ["FAILED: Click “Bluetooth”"]),
      ("Open the sound page", ["Click “Bluetooth”"]), ("Open Bluetooth", ["Click “A”", "Click “B”"]),
    ] {
      let (brain, _) = brain(click)
      _ = try await brain.reply(system: "s", user: prompt("Open Bluetooth"))
      expect(try await brain.reply(system: "s", user: prompt(goal, done: done)).0 == "CLOUD")
    }

    // What the small model may not decide, or got wrong, goes to the provider.
    let refused: [(String, String?, Double, Duration, String)] = [
      ("Open Bluetooth", #"{"do":"hard"}"#, 1, .zero, ""),
      ("Open Bluetooth", #"{"do":"click","id":3}"#, 0.4, .zero, ""),
      ("Open Bluetooth", #"{"do":"click","id":99}"#, 1, .zero, ""),
      ("Search for fonts", #"{"do":"type","id":3,"text":"fonts","submit":true}"#, 1, .zero, ""),
      ("Open Bluetooth", "nonsense", 1, .zero, ""),
      ("Open Bluetooth", nil, 1, .zero, ""),
      ("Open Bluetooth", #"{"do":"click","id":3}"#, 1, .seconds(5), ""),
      ("Open Bluetooth", #"{"do":"click","id":3}"#, 1, .zero, "NOTES:\nprice 40\n\n"),
      ("Send the mail", #"{"do":"click","id":3}"#, 1, .zero, ""),
      ("Which network am I on", #"{"do":"answer","text":"You are on Office-12."}"#, 1, .zero, ""),
      ("Which network am I on", #"{"do":"answer","text":"I do not know, maybe Bluetooth."}"#, 1, .zero, ""),
      ("Open my wishlist", #"{"do":"open","app":"Notes"}"#, 1, .zero, ""),
      ("Search for fonts", #"{"do":"type","id":1,"text":"shoes","submit":true}"#, 1, .zero, ""),
      ("Who is the king", #"{"do":"search","text":"who is the king"}"#, 1, .zero, ""),
      ("Go to good.example", #"{"do":"url","text":"https://evil.example"}"#, 1, .zero, ""),
    ]
    for (goal, text, confidence, delay, more) in refused {
      let (brain, _) = brain(FakeLocalModel(text, confidence, delay: delay))
      expect(try await brain.reply(system: "s", user: prompt(goal, more: more)).0 == "CLOUD")
      expect(brain.localReplies == 0)
    }
    let (asks, _) = brain(FakeLocalModel(#"{"do":"answer","text":"You are on Home-5G."}"#))
    expect(try await asks.reply(system: "s", user: prompt("Which network am I on?")).0.contains("Home-5G"))

    expect(LlamaServer.confidence(in: [("{\"do\":", -9), (" \"", 0), ("click", log(0.9)), ("\",\"id\":", -9), ("3", log(0.8)), ("}", -9)]) > 0.79)
    let (goes, _) = brain(FakeLocalModel(#"{"do":"url","text":"wikipedia.org"}"#))
    expect(try await goes.reply(system: "s", user: prompt("Go to wikipedia.org")).0.contains("wikipedia.org"))
    expect(LlamaServer.confidence(in: [("x", 0)]) == 0)
    print("Passed LocalBrainTests")
  }
}

/// `--local-steps RUNTIME MODEL < CASES`: what the real model on this Mac makes of made-up screens. Each
/// line is `{"screen":…,"goal":…}`; the answers come out the same way. Nothing on the desktop is touched.
func localStepsCheck(runtime: URL, model: URL) async {
  struct Case: Decodable { let screen, goal: String }
  let server = LlamaServer(runtime: runtime, model: model)
  let began = Date()
  guard await server.load() else { print("It did not load."); exit(1) }
  print(#"{"load":\#(Date().timeIntervalSince(began))}"#)
  while let line = readLine() {
    guard let one = try? JSONDecoder().decode(Case.self, from: Data(line.utf8)) else { continue }
    let user = "GOAL: \(one.goal)\n\n\(one.screen)\n\nReply with the next step or steps as one JSON object."
    guard let turn = LocalStep.Turn(prompt: user) else { continue }
    let start = Date()
    var step: String?
    var raw = ""
    if LocalStep.isSimple(turn.request), let said = try? await server.step(screen: turn.screen, request: turn.request) {
      raw = "\(String(format: "%.2f", said.confidence)) \(said.text)"
      if said.confidence >= LocalStep.leastConfidence { step = LocalStep.checked(said.text, for: turn) }
    }
    let result: [String: Any] = [
      "goal": one.goal, "step": step ?? "", "raw": raw, "seconds": Date().timeIntervalSince(start),
    ]
    print(LocalStep.json(result) ?? "")
  }
  await server.stop()
  try? await Task.sleep(for: .milliseconds(300))
  exit(0)
}

/// A window whose pages open on a click.
@MainActor private final class SettingsWorld: AgentWorld {
  var page = "Wi‑Fi"
  var isStuck = false
  var performed: [AgentStep] = []
  func resolveApp(_ name: String) -> String? { name }
  func observe() async throws -> ScreenState {
    ScreenState(
      app: "Player", window: page,
      lines: [
        .control(ScreenControl(id: 3, kind: .item, label: "Bluetooth")),
        .control(ScreenControl(id: 4, kind: .item, label: "Sound")), .text("This is \(page)"),
      ])
  }
  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    performed.append(step)
    if case .click(3) = step, !isStuck { page = "Bluetooth" }
  }
}

extension LocalBrainTests {
  private func only(_ replies: [String], apps: [String] = ["Notes"]) async -> (LocalOnlyBrain, FakeLocalModel) {
    let model = FakeLocalModel(nil)
    await model.answers(replies)
    return (LocalOnlyBrain(local: model, apps: { AgentPolicy.appsNamed(in: $0, installed: apps) }), model)
  }

  /// The model on this Mac alone: what it is asked, and what is made of its answers.
  @MainActor func onlyThisMac() async throws {
    typealias Part = LocalOnlyBrain.Part
    func parts(_ list: (Part.Kind, String)...) -> [Part] { list.map { Part(kind: $0.0, what: $0.1) } }
    // A note is not read for facts, and what was looked up is.
    let note = parts((.open, "Notes"), (.click, "New note"), (.write, "buy milk"))
    expect(LocalOnlyBrain.completed(note, for: "note buy milk", apps: ["Notes"]) == note)
    expect(
      LocalOnlyBrain.completed(parts((.open, "Brave"), (.search, "lamp price"), (.write, "the price")), for: "x", apps: ["Notes"])
        == parts((.search, "lamp price"), (.find, "lamp price"), (.open, "Notes"), (.write, "the price")))
    expect(
      LocalOnlyBrain.completed(parts((.click, "New note"), (.fill, "milk")), for: "x", apps: ["Notes"])
        == parts((.open, "Notes"), (.click, "New note"), (.write, "milk")))

    // "What Dana wants" is read first, never made up.
    expect(
      LocalOnlyBrain.completed(parts((.open, "Notes"), (.click, "New note"), (.write, "what Dana wants")), for: "x", apps: ["Notes"])
        .first == Part(kind: .find, what: "what Dana wants"))
    expect(LocalOnlyBrain.completed(parts((.open, "Mail"), (.click, "Mail")), for: "What's new? Check my mail", apps: ["Mail"])
      == parts((.open, "Mail"), (.find, "What's new? Check my mail")))
    expect(LocalOnlyBrain.completed(parts((.open, "Safari"), (.click, "Drafts")), for: "Show the drafts") == parts((.click, "Drafts")))
    let turn = try require(LocalStep.Turn(prompt: prompt("x") , isWhole: true))
    let prices = try require(LocalStep.Turn(prompt: "GOAL: x\n\nSCREEN of Shop:\n- small $1,799 | large $2,699\n(end of SCREEN)\n\n", isWhole: true))
    expect(LocalOnlyBrain.isBacked("The large one costs $900 more.", by: "small $1,799 | large $2,699", in: prices))
    expect(!LocalOnlyBrain.isBacked("The large one costs $800 more.", by: "small $1,799 | large $2,699", in: prices))
    expect(!LocalOnlyBrain.isBacked("It costs $42.", by: "$42", in: prices))
    expect(!LocalOnlyBrain.isReal("Dear [your name], thanks", facts: [], in: turn))
    expect(!LocalOnlyBrain.isReal("It is $43", facts: ["It is $42"], in: turn) && LocalOnlyBrain.isReal("It is $42", facts: ["It is $42"], in: turn))
    expect(!LocalStep.isSimple("What's on sale at the lamp shop? Check my mail"))
    expect(LocalStep.checked(#"{"do":"click","id":3}"#, for: try require(LocalStep.Turn(prompt: prompt("Which network am I on")))) == nil)

    // A note through the real loop. The button of an empty note changes nothing, and that is fine.
    let mac = FakeMac()
    let split = #"{"parts":[{"kind":"open","what":"Notes"},{"kind":"click","what":"New note"},{"kind":"write","what":"buy milk"}]}"#
    var (brain, _) = await only([split, #"{"id":1}"#, #"{"id":2,"text":"Buy milk"}"#])
    var loop = AgentLoop(world: mac)
    func finish() async throws {
      let end = ContinuousClock.now + .seconds(8)
      while loop.state.isActive, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }
    loop.start(goal: "Write a note in Notes that says buy milk", granted: ["Notes"], brain: brain)
    try await finish()
    expect(mac.note == "Buy milk" && mac.performed.count == 3, "\(mac.performed) \(loop.state)")

    // What it says it read has to stand on the screen; an address bar takes no text.
    let made = FakeMac()
    (brain, _) = await only([
      #"{"parts":[{"kind":"find","what":"What does the lamp cost?"}]}"#, #"{"quote":"$42","answer":"It costs $42."}"#,
      #"{"id":0}"#,
    ])
    loop = AgentLoop(world: made)
    loop.start(goal: "What does the lamp cost and why", granted: ["Finder"], brain: brain)
    try await finish()
    guard case .finished(let text) = loop.state else { fatalError("\(loop.state)") }
    expect(!text.contains("42") && made.performed.allSatisfy { if case .scroll = $0 { true } else { false } }, text)
    print("Passed LocalBrainTests this Mac only")
  }

  /// While the gate is closed nothing goes to a provider, whoever asks, and it opens again.
  func gate() async throws {
    let gate = CloudGate.shared
    defer { gate.set(isClosed: false) }
    let transport = EphemeralHTTPTransport(protocolClasses: [Unreachable.self])
    let addresses = [
      "https://opencode.ai/inference/go/v1/chat/completions", "https://api.openai.com/v1/responses",
      "https://auth.openai.com/oauth/token", "https://OPENCODE.ai/inference/v1/models",
    ].map { URL(string: $0)! }
    for isClosed in [true, false] {
      gate.set(isClosed: isClosed)
      Unreachable.seen.withLock { $0 = 0 }
      for address in addresses {
        var said: [String] = []
        do { _ = try await transport.data(for: URLRequest(url: address)) } catch { said.append(error.localizedDescription) }
        do { _ = try await transport.streamLines(for: URLRequest(url: address)) } catch { said.append(error.localizedDescription) }
        await transport.head(url: address, userAgent: "test", timeout: 1)
        expect(said.count == 2 && said.allSatisfy { ($0 == CloudGate.explanation) == isClosed }, "\(said)")
      }
      expect((Unreachable.seen.withLock { $0 } == 0) == isClosed)
    }
    gate.set(isClosed: true)
    do {
      _ = try await ProviderBrain(selection: Planner.legacyDefaultSelection(for: .go)) { .apiKey("oc_sk_1234567890") }
        .reply(system: "", user: "x")
      fatalError("It was sent.")
    } catch { expect(error.localizedDescription.contains("This Mac only"), error.localizedDescription) }
    print("Passed LocalBrainTests gate")
  }

  /// Whole tasks through the real loop: the Mac's own step ends the task, a step without effect goes on
  /// with the provider.
  @MainActor func wholeTasks() async throws {
    for isStuck in [false, true] {
      let world = SettingsWorld()
      world.isStuck = isStuck
      let transport = FakeHTTPTransport { _, _ in
        .json(##"{"choices":[{"message":{"content":"{\"do\":\"answer\",\"text\":\"From the provider.\"}"}}]}"##)
      }
      let brain = LocalFirstBrain(
        cloud: ProviderBrain(
          selection: Planner.legacyDefaultSelection(for: .go), transport: transport,
          credentialProvider: { .apiKey("oc_sk_1234567890") }),
        local: FakeLocalModel(#"{"do":"click","id":3}"#))
      let loop = AgentLoop(world: world)
      loop.start(goal: "Open Bluetooth", granted: ["Player"], brain: brain)
      let end = ContinuousClock.now + .seconds(8)
      while loop.state.isActive, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
      expect(world.performed == [.click(3)])
      guard case .finished(let text) = loop.state else { fatalError("not finished: \(loop.state)") }
      expect(text == (isStuck ? "From the provider." : "Done: Open Bluetooth."))
      expect(await transport.requests.isEmpty == !isStuck)
    }
    print("Passed LocalBrainTests whole tasks")
  }
}

/// Counts what would have gone out, and lets nothing through.
private final class Unreachable: URLProtocol, @unchecked Sendable {
  static let seen = Mutex(0)
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.seen.withLock { $0 += 1 }
    client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
  }
  override func stopLoading() {}
}
