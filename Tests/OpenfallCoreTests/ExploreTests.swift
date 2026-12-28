import Foundation

@testable import OpenfallCore

/// A page like many dashboards: a strip of tags cut off at the right, and a long list that only holds
/// the rows in view.
@MainActor private final class BoardWorld: AgentWorld {
  var top = 0
  var rows = 300
  var strip = 0
  var opened: [String] = []
  var performed: [AgentStep] = []
  var revealed: [String] = []
  var apps = ["Sketchpad (Beta)", "Notes"]
  var isOpen = true
  /// The search box only opens a larger one.
  var hasOverlay = false
  var isOverlayOpen = false
  var typed: [String] = []
  var onScroll: (() -> Void)?
  private var outcome: StepOutcome?

  func resolveApp(_ name: String) -> String? { AppNames.openTarget(name, installedApps: apps) }
  func installedApps() -> [String] { apps }
  func takeOutcome() -> StepOutcome? {
    defer { outcome = nil }
    return outcome
  }
  func reveal(line: Int, on screen: ScreenState) async throws {
    revealed.append(ScreenState.content(screen.lines[line]))
    strip = 1
  }
  func observe() async throws -> ScreenState {
    guard isOpen else { return ScreenState(app: ScreenState.noApp, window: "", lines: [.text("(no app)")]) }
    let tags = ["All", "Pinned", "Kappa", "Orion"]
    var lines: [ScreenLine] = tags.enumerated().map {
      .control(ScreenControl(id: $0.offset + 1, kind: .item, label: $0.element))
    }
    for row in top..<min(rows, top + 10) { lines.append(.text("Job \(row)")) }
    lines.append(
      .control(
        ScreenControl(id: 5, kind: .field, label: "Search", isSearch: true, isFocused: false)))
    if isOverlayOpen {
      lines.append(
        .control(
          ScreenControl(
            id: 6, kind: .field, label: "Search all jobs", value: typed.last ?? "", isSearch: true,
            isFocused: true)))
    }
    return ScreenState(
      app: "Board", window: "Jobs", lines: lines, hidden: strip == 0 ? [2, 3] : [0, 1])
  }
  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    performed.append(step)
    switch step {
    case .open(let name):
      opened.append(name)
      isOpen = true
    case .scroll(let direction, nil):
      let old = top
      top = max(0, min(rows - 10, top + (direction == "down" ? 8 : -8)))
      outcome = StepOutcome(moved: top != old, note: top == old ? "nothing moved" : nil)
      onScroll?()
    case .type(5, _, _) where hasOverlay && !isOverlayOpen:
      isOverlayOpen = true
      throw FieldMoved()
    case .type(_, let text, _): typed.append(text)
    default: break
    }
  }
}

private actor Script: AgentBrain {
  var replies: [String]
  private(set) var prompts: [String] = []
  private(set) var harder: [Bool] = []
  init(_ replies: [String]) { self.replies = replies }
  func reply(system: String, user: String) async throws -> (String, tokens: Int) {
    try next(user, false)
  }
  func next(_ user: String, _ isHarder: Bool) throws -> (String, tokens: Int) {
    prompts.append(user)
    harder.append(isHarder)
    guard !replies.isEmpty else { throw Problem("no more replies") }
    return (replies.removeFirst(), 1)
  }
  nonisolated func thinkingHarder() -> any AgentBrain { Harder(script: self) }
  private struct Harder: AgentBrain {
    let script: Script
    func reply(system: String, user: String) async throws -> (String, tokens: Int) {
      try await script.next(user, true)
    }
  }
}

@MainActor struct ExploreTests {
  func all() async throws {
    try parsesNewSteps()
    rendersWhatIsHidden()
    listsWhatDidNotFit()
    findsLines()
    judgesNewClicks()
    knowsSearchAddresses()
    try await findsOffScreenTagWithoutScrolling()
    try await findsFarDownInOneStep()
    try await looksUpwardsFromTheEnd()
    try await saysWhenItIsNotThere()
    try await stopsLookingAtOnce()
    try await scrollsAsOftenAsItMoves()
    try await thinksHarderOnlyWhenStuck()
    try await opensByTheListOfNames()
    try await typesInTheFieldThatOpened()
    knowsOtherNames()
    try await asksForLittleThought()
  }

  private func run(
    _ world: BoardWorld, _ script: Script, goal: String, granted: [String] = ["Board"]
  ) async throws -> AgentLoop {
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: true, standing: []) }
    loop.start(goal: goal, granted: granted, brain: script)
    for _ in 0..<1000 where loop.state.isActive { try await Task.sleep(for: .milliseconds(5)) }
    expect(!loop.state.isActive)
    return loop
  }

  func parsesNewSteps() throws {
    func step(_ json: String) throws -> AgentStep { try AgentPrompt.parse(json).0 }
    expect(try step(#"{"do":"find","text":"Kappa"}"#) == .find("Kappa"))
    expect(try step(#"{"do":"scroll","direction":"right","id":4}"#) == .scroll("right", in: 4))
    expect(try step(#"{"do":"scroll","direction":"down"}"#) == .scroll("down"))
    expect(try step(#"{"do":"click","text":"More tags"}"#) == .clickText("More tags"))
    expect(try step(#"{"do":"click","id":3,"double":true}"#) == .openItem(3))
    expect(try step(#"{"do":"click","id":3,"text":"x"}"#) == .click(3))
    expect(try step(#"{"do":"press","key":"pageDown"}"#) == .press(.pageDown))
    expect((try? step(#"{"do":"scroll","direction":"sideways"}"#)) == nil)
    expect((try? step(#"{"do":"click"}"#)) == nil)
    expect((try? step(#"{"do":"find"}"#)) == nil)
  }

  func rendersWhatIsHidden() {
    let lines: [ScreenLine] = [
      .text("Top"), .control(ScreenControl(id: 1, kind: .item, label: "Pinned")),
      .control(ScreenControl(id: 2, kind: .item, label: "Kappa")), .text("Rest"),
    ]
    let some = ScreenState(app: "Board", window: "", lines: lines, hidden: [2])
    expect(
      some.rendered == """
        - Top
        [1] item "Pinned"
        --- out of view: ---
        [2] item "Kappa"
        --- in view: ---
        - Rest

        """)
    // What moved reads differently, so that scrolling is seen to work.
    expect(some.rendered != ScreenState(app: "Board", window: "", lines: lines, hidden: [1]).rendered)
    expect(!ScreenState(app: "Board", window: "", lines: lines).rendered.contains("view"))
    expect(ScreenState(app: "Board", window: "", lines: lines, isPartial: true).rendered.contains("there is more here"))
  }

  func listsWhatDidNotFit() {
    var lines: [ScreenLine] = (0..<900).map {
      .control(ScreenControl(id: $0 + 1, kind: .link, label: "Pipeline result number \($0)"))
    }
    lines[850] = .control(ScreenControl(id: 851, kind: .button, label: "Export Kappa report"))
    let screen = ScreenState(app: "Board", window: "", lines: lines, inView: 0..<20)
    let plain = screen.rendered
    expect(!plain.contains("Kappa") && plain.contains("more below"))
    let asked = screen.rendered(lookingFor: "open the kappa report please")
    expect(asked.contains("ALSO ON THIS PAGE") && asked.contains("[851] button \"Export Kappa report\""))
    // "result" is on every line and says nothing.
    expect(!screen.rendered(lookingFor: "show me the result").contains("ALSO ON THIS PAGE"))
    expect(asked.count < 21_000)
    // A page that fits is not repeated.
    expect(
      !ScreenState(app: "Board", window: "", lines: Array(lines[840..<860]))
        .rendered(lookingFor: "kappa").contains("ALSO"))
  }

  func findsLines() {
    let screen = ScreenState(
      app: "Board", window: "",
      lines: [
        .control(ScreenControl(id: 1, kind: .field, label: "Search or type kappa", isBrowserUI: true)),
        .text("The kappa build is old"), .control(ScreenControl(id: 2, kind: .item, label: "Kappa")),
        .control(ScreenControl(id: 3, kind: .field, label: "Password", value: "orion", isSecure: true)),
        .text("Übersicht"), .text("Twice"), .text("twice"),
      ], hidden: [2])
    expect(screen.find("KAPPA") == 2)
    expect(screen.find("kappa build") == 1)
    expect(screen.find("ubersicht") == 4)
    expect(screen.find("app") == 1 || screen.find("app") == 2)
    expect(screen.find("orion") == nil && screen.find("nowhere") == nil && screen.find(" ") == nil)
    expect(screen.line(named: "Übersicht") == 4 && screen.line(named: "Twice") == nil)
    // A number is not part of a longer one.
    let jobs = ScreenState(
      app: "Board", window: "", lines: [.text("Open 1434"), .text("Open 2143"), .text("No.143b")])
    expect(jobs.find("Open 143") == nil && jobs.find("143") == 2 && jobs.find("1434") == 0)
    // Text out of view cannot be clicked by its words.
    expect(screen.line(named: "Kappa") == nil)
    expect(ScreenState.contains("lofi  beats to relax", "Lofi beats") && !ScreenState.contains("lofi", "Lofi beats"))
  }

  func judgesNewClicks() {
    let screen = ScreenState(
      app: "Shop", window: "", isBrowser: true,
      lines: [.text("Pay now"), .control(ScreenControl(id: 1, kind: .item, label: "Delete project"))])
    let approvals = Approvals(everyday: false, serious: true, standing: [])
    func verdict(_ step: AgentStep, granted: Set<String> = ["Shop"]) -> AgentPolicy.Verdict {
      let judged = step.judged(on: screen)
      return AgentPolicy.decide(
        judged.step, on: judged.screen, goal: "look around", granted: granted, approvals: approvals)
    }
    // Text that works like a button keeps the rules of a button, and so does a double click.
    if case .confirm = verdict(.clickText("Pay now")) {} else { expect(false) }
    if case .confirm = verdict(.openItem(1)) {} else { expect(false) }
    expect(verdict(.clickText("More")) == .allow && verdict(.find("x")) == .allow)
    if case .refuse = verdict(.clickText("More"), granted: []) {} else { expect(false) }
    if case .refuse = AgentPolicy.judge(.clickText("x").judged(on: ScreenState(app: "Terminal", window: "", lines: [])).step, on: ScreenState(app: "Terminal", window: "", lines: []), goal: "", granted: ["Terminal"]) {} else { expect(false) }
    // After an approval the text must still be there, once.
    expect(screen.approvedStep(.clickText("Pay now"), shownOn: screen, userActed: false) == .clickText("Pay now"))
    let gone = ScreenState(app: "Shop", window: "", isBrowser: true, lines: [.text("Thanks")])
    expect(gone.approvedStep(.clickText("Pay now"), shownOn: screen, userActed: false) == nil)
  }

  func knowsSearchAddresses() {
    let approvals = Approvals(everyday: false, serious: true, standing: [])
    let nowhere = ScreenState(app: ScreenState.noApp, window: "", lines: [])
    func isAllowed(_ address: String, _ goal: String) -> Bool {
      AgentPolicy.decide(
        .url(URL(string: address)!), on: nowhere, goal: goal, granted: [], approvals: approvals) == .allow
    }
    let goal = "go to youtube and play a video of blue harbor"
    expect(isAllowed("https://www.youtube.com/results?search_query=blue+harbor", goal))
    expect(isAllowed("https://www.youtube.com/results?search_query=blue%20harbor", goal))
    // Words from somewhere else, more than the search, another site, no encryption.
    expect(!isAllowed("https://www.youtube.com/results?search_query=secret+token", goal))
    expect(!isAllowed("https://www.youtube.com/results?search_query=blue&x=harbor", goal))
    expect(!isAllowed("https://www.youtube.com/watch?v=blue", goal))
    expect(!isAllowed("https://youtube.example.com/results?search_query=blue", goal))
    expect(!isAllowed("http://www.youtube.com/results?search_query=blue", goal))
    expect(!isAllowed("https://shop.example.com/?delete=blue", goal))
    expect(AgentPrompt.system.contains("YouTube"))
  }

  func findsOffScreenTagWithoutScrolling() async throws {
    let world = BoardWorld()
    let script = Script([
      #"{"do":"find","text":"Kappa"}"#, #"{"do":"click","id":3}"#, #"{"do":"answer","text":"ok"}"#,
    ])
    let loop = try await run(world, script, goal: "show the kappa jobs")
    expect(loop.state == .finished("ok"))
    expect(world.revealed == ["Kappa"] && world.performed == [.click(3)])
    let prompts = await script.prompts
    expect(prompts[0].contains("--- out of view: ---"))
    expect(prompts[1].contains("found “Kappa” and brought it into view"))
  }

  func findsFarDownInOneStep() async throws {
    let world = BoardWorld()
    let script = Script([#"{"do":"find","text":"Job 97"}"#, #"{"do":"answer","text":"ok"}"#])
    let loop = try await run(world, script, goal: "find job 97")
    expect(loop.state == .finished("ok") && (88...97).contains(world.top))
    let prompts = await script.prompts
    expect(prompts.count == 2 && prompts[1].contains("Job 97") && prompts[1].contains("found “Job 97”"))
    expect(loop.log.count == 1 && loop.log[0].text == "Look for “Job 97”")
  }

  /// The list was left far down: what is not below is looked for above next, not below again.
  func looksUpwardsFromTheEnd() async throws {
    let world = BoardWorld()
    (world.rows, world.top) = (100, 60)
    let find = #"{"do":"find","text":"Job 7"}"#
    let script = Script([find, find, #"{"do":"answer","text":"ok"}"#])
    let loop = try await run(world, script, goal: "find job 7")
    expect(loop.state == .finished("ok") && world.top <= 7, "\(loop.state) \(world.top)")
    let prompts = await script.prompts
    // Further up than one search reaches: it does not turn around halfway.
    let long = BoardWorld()
    (long.rows, long.top) = (260, 245)
    let patient = Script([find, find, find, #"{"do":"answer","text":"ok"}"#])
    _ = try await run(long, patient, goal: "find job 7")
    expect(long.top <= 7, "\(long.top)")
    expect(prompts[1].contains("find looks upwards next") && prompts[2].contains("found “Job 7”"))
  }

  func saysWhenItIsNotThere() async throws {
    let world = BoardWorld()
    world.rows = 30
    let script = Script([#"{"do":"find","text":"Zeta"}"#, #"{"do":"answer","text":"no"}"#])
    _ = try await run(world, script, goal: "find zeta")
    let end = await script.prompts[1]
    expect(end.contains("not found") && end.contains("does not scroll further"))
    // Endless pages end the search, and it does not say that it saw everything.
    let endless = BoardWorld()
    endless.rows = 100_000
    let other = Script([#"{"do":"find","text":"Zeta"}"#, #"{"do":"answer","text":"no"}"#])
    _ = try await run(endless, other, goal: "find zeta")
    expect(endless.performed.count == 20)
    expect(await other.prompts[1].contains("there may be more below"))
  }

  func stopsLookingAtOnce() async throws {
    let world = BoardWorld()
    world.rows = 100_000
    let script = Script([#"{"do":"find","text":"Zeta"}"#])
    let loop = AgentLoop(world: world)
    var scrolls = 0
    world.onScroll = {
      scrolls += 1
      if scrolls == 3 { loop.stop() }
    }
    loop.start(goal: "find zeta", granted: ["Board"], brain: script)
    for _ in 0..<200 where loop.state.isActive { try await Task.sleep(for: .milliseconds(5)) }
    try await Task.sleep(for: .milliseconds(50))
    expect(scrolls == 3)
  }

  func scrollsAsOftenAsItMoves() async throws {
    let world = BoardWorld()
    let down = #"{"do":"scroll","direction":"down"}"#
    let script = Script(Array(repeating: down, count: 5) + [#"{"do":"answer","text":"ok"}"#])
    let loop = try await run(world, script, goal: "read on")
    expect(loop.state == .finished("ok") && world.top == 40)
    expect(await !script.prompts[5].contains("did not change"))
  }

  func thinksHarderOnlyWhenStuck() async throws {
    let world = BoardWorld()
    world.rows = 10
    let script = Script([
      #"{"do":"scroll","direction":"down"}"#, #"{"do":"find","text":"Kappa"}"#,
      #"{"do":"answer","text":"ok"}"#,
    ])
    _ = try await run(world, script, goal: "kappa")
    expect(await script.harder == [false, true, false])
    expect(await script.prompts[1].contains("nothing moved"))
    // Found where it already was: nothing changed on the screen, and nothing went wrong.
    let shown = BoardWorld()
    let other = Script([
      #"{"do":"find","text":"Job 2"}"#, #"{"do":"find","text":"Zeta"}"#, #"{"do":"answer","text":"ok"}"#,
    ])
    shown.rows = 10
    _ = try await run(shown, other, goal: "job 2")
    expect(await other.harder == [false, false, true])
  }

  func opensByTheListOfNames() async throws {
    let world = BoardWorld()
    world.isOpen = false
    let script = Script([
      #"{"do":"open","app":"Catch pad"}"#, #"{"do":"open","app":"Sketchpad (Beta)"}"#,
      #"{"do":"answer","text":"ok"}"#,
    ])
    let loop = try await run(world, script, goal: "open catch pad", granted: [])
    expect(loop.state == .finished("ok") && world.opened == ["Sketchpad (Beta)"])
    let prompts = await script.prompts
    expect(!prompts[0].contains("INSTALLED APPS") && !prompts[0].contains("Finder"))
    expect(prompts[1].contains("INSTALLED APPS: Sketchpad (Beta), Notes"))
  }

  func typesInTheFieldThatOpened() async throws {
    let world = BoardWorld()
    world.hasOverlay = true
    let script = Script([
      #"{"do":"type","id":5,"text":"kappa","submit":true}"#, #"{"do":"answer","text":"ok"}"#,
    ])
    let loop = try await run(world, script, goal: "search for kappa")
    expect(loop.state == .finished("ok") && world.typed == ["kappa"])
    expect(
      world.performed == [
        .type(id: 5, text: "kappa", submit: true), .type(id: 6, text: "kappa", submit: true),
      ])
    expect(await script.prompts.count == 2)
    // Never into a field that is not one for searching or has another name.
    let field = ScreenControl(id: 1, kind: .field, label: "Search", isSearch: true)
    let chat = ScreenState(
      app: "Board", window: "",
      lines: [.control(ScreenControl(id: 2, kind: .area, label: "Message", isFocused: true))])
    expect(chat.successor(of: field) == nil)
  }

  func knowsOtherNames() {
    defer { AppNames.register(aliases: [:]) }
    AppNames.register(
      aliases: [
        "Z9 Paint (Beta)": ["Z9 Paint"], "Quill": ["Fine Quill Studio"], "Shell+": ["Terminal"],
      ], blocked: ["Shell+"])
    let apps = ["Z9 Paint (Beta)", "Quill", "Shell+", "Microsoft Teams", "Teams Helper", "OneNote", "Paint Box"]
    func open(_ name: String) -> String? { AppNames.openTarget(name, installedApps: apps) }
    for name in ["Z9 Paint (Beta)", "z9 paint", "Z 9 Paint", "z9paint", "z nine paint"] {
      expect(open(name) == "Z9 Paint (Beta)")
    }
    expect(open("fine quill studio") == "Quill" && open("quill") == "Quill")
    expect(open("teams") == "Microsoft Teams" && open("one note") == "OneNote")
    expect(open("paint") == nil && open("quil") == nil && open("") == nil)
    // Two apps with the same claim open neither.
    expect(AppNames.openTarget("notes app", installedApps: ["Notes App", "NotesApp"]) == "Notes App")
    expect(AppNames.openTarget("n otes app", installedApps: ["Notes App", "NotesApp"]) == nil)
    // Off limits by any name.
    expect(AgentPolicy.isBlocked(app: "Shell+") && AgentPolicy.isBlocked(app: "Terminal (Preview)"))
    expect(!AgentPolicy.isBlocked(app: "Quill"))
    expect(AgentPolicy.isBlocked(bundleID: "com.apple.Terminal") && AgentPolicy.isBlocked(bundleID: "dev.warp.Warp-Beta"))
    expect(!AgentPolicy.isBlocked(bundleID: "com.apple.Notes") && !AgentPolicy.isBlocked(bundleID: nil))
    // A word that is also a name gives access only where the app is meant.
    expect(AppNames.mentioned(in: "write with a fine quill please", installedApps: apps).isEmpty)
    expect(AppNames.mentioned(in: "open quill and write", installedApps: apps) == ["Quill"])
    expect(AppNames.mentioned(in: "in z9 paint draw a line", installedApps: apps) == ["Z9 Paint (Beta)"])
    // At once, while it is being said.
    let names = SpokenNames(apps: apps)
    for said in ["open Z9 Paint", "open z nine paint", "Open Z 9 paint"] {
      expect(SpokenSteps(said, names: names).items.map(\.step) == [.open("Z9 Paint (Beta)")])
    }
    expect(SpokenSteps("open shell+", names: names).items.isEmpty)
    expect(names.vocabulary.contains("Z9 Paint") && !names.vocabulary.contains("Z9 Paint (Beta)"))
  }

  func asksForLittleThought() async throws {
    let account = ProviderAccountRef(provider: .chatGPT, accountID: "a", displayLabel: "me")
    func selection(_ id: String) -> ModelSelection {
      ModelSelection(
        account: account,
        model: ModelDescriptor(
          id: id, displayName: id, provider: .chatGPT, transport: .responses,
          capabilities: ModelCapabilities(isVerified: true)))
    }
    func effort(_ request: URLRequest) -> String? {
      let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      return (body?["reasoning"] as? [String: Any])?["effort"] as? String
    }
    let done = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"do\":\"wait\"}"}]}]}}"#
    func brain(_ transport: FakeHTTPTransport, _ id: String) -> ProviderBrain {
      ProviderBrain(selection: selection(id), transport: transport) { .oauthAccessToken("oat_secret") }
    }
    let good = FakeHTTPTransport(responses: [.sse(["event: response.completed", done, ""]), .sse(["event: response.completed", done, ""])])
    let usual = brain(good, "model-a")
    _ = try await usual.reply(system: "s", user: "u")
    _ = try await usual.thinkingHarder().reply(system: "s", user: "u")
    expect(await good.requests.map(effort) == ["low", "medium"])
    // A model without the setting is asked once more without it, and never bothered again.
    let old = FakeHTTPTransport(responses: [
      .json(#"{"error":{"message":"Unsupported parameter: 'reasoning.effort'"}}"#, statusCode: 400),
      .sse(["event: response.completed", done, ""]), .sse(["event: response.completed", done, ""]),
    ])
    let plain = brain(old, "model-b")
    _ = try await plain.reply(system: "s", user: "u")
    _ = try await plain.reply(system: "s", user: "u")
    expect(await old.requests.map(effort) == ["low", nil, nil])
    // Any other refusal stays one.
    let bad = FakeHTTPTransport(responses: [.json(#"{"error":{"message":"Bad input"}}"#, statusCode: 400)])
    expect((try? await brain(bad, "model-c").reply(system: "s", user: "u")) == nil)
    expect(await bad.requests.count == 1)
  }
}
