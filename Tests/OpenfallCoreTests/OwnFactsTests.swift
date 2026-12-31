import Foundation
@testable import OpenfallCore

/// What the user tells Windwake about themselves, and what they keep from it.
struct OwnFactsTests {
  func all() {
    orders()
    facts()
    prompt()
    limits()
    looking()
  }

  private func orders() {
    for (said, fact) in [
      ("Remember that my sister is Asha.", "my sister is Asha"), ("please remember that I don't eat meat", "I don't eat meat"),
      ("Remember my home airport is Oslo", "my home airport is Oslo"), ("Keep in mind that the blue house is ours", "the blue house is ours"),
    ] { expect(FactOrder(said) == .keep(fact), "\(said) is kept, not \(String(describing: FactOrder(said)))") }
    expect(FactOrder("forget my sister") == .forget("my sister") && FactOrder("Forget that my sister is Asha") == .forget("my sister is Asha"), "forgotten")
    expect(FactOrder("What do you know about me?") == .list && FactOrder("forget everything about me") == .forgetAll, "asked and cleared")
    expect(FactOrder("remember that my password is hunter2") == .secret && FactOrder("remember my PIN is 1234") == .secret, "never a secret")
    for said in [
      "remember to buy milk", "remember that I have to call Asha at five", "remember this as morning setup", "remember", "open Notes",
      "remember my morning setup as open Mail", "forget it", "what do you know about whales", "note", "write that my sister is Asha",
    ] { expect(FactOrder(said) == nil, "\(said) is for the model, not \(String(describing: FactOrder(said)))") }
    expect(ScreenOrder.parse("Remember that I don't eat meat", resolve: { _ in nil }) == .fact(.keep("I don't eat meat")), "done at once")
  }

  private func facts() {
    var facts = OwnFacts()
    facts.keep("my sister is Asha")
    facts.keep("I don't eat meat")
    facts.keep("My sister is Maya")
    expect(facts.lines == ["I don't eat meat", "My sister is Maya"], "the newer word about the same thing counts")
    expect(facts.forget("the").isEmpty && facts.forget("my brother").isEmpty, "nothing by chance")
    expect(facts.forget("my sister").count == 1 && facts.lines == ["I don't eat meat"], "gone")
    for number in 0..<80 { facts.keep("the number \(number) stands for " + String(repeating: "x", count: 100)) }
    expect(facts.items.count == OwnFacts.most && facts.lines.joined().count <= 2_000, "never too much for a request")
    expect(facts.lines.last?.contains("number 79 ") == true, "the newest stay")
    let copy = try? JSONDecoder().decode(OwnFacts.self, from: JSONEncoder().encode(facts))
    expect(copy == facts, "kept as it is")
  }

  private func prompt() {
    let screen = ScreenState(app: "Notes", window: "Notes", lines: [])
    func user(_ facts: [String]) -> String {
      AgentPrompt.user(goal: "write to my sister", history: [], notes: [], screen: screen, text: "", facts: facts)
    }
    expect(user(["my sister is Asha"]).hasPrefix("ABOUT THE USER") && user(["my sister is Asha"]).contains("- my sister is Asha\n\nGOAL: write"), "told")
    expect(user([]).hasPrefix("GOAL: write"), "nothing without facts")
  }

  private func limits() {
    let own = OwnLimits.shared
    defer { own.set() }
    expect(!AgentPolicy.isBlocked(app: "Photos"), "free")
    own.set(apps: [("Photos", "com.apple.Photos")], sites: ["https://www.bank.example/login", "nonsense"])
    expect(AgentPolicy.isBlocked(app: "Photos") && AgentPolicy.isBlocked(bundleID: "com.apple.Photos"), "off limits by name and by what it is")
    expect(!AgentPolicy.isBlocked(app: "Notes") && !AgentPolicy.isBlocked(bundleID: "com.apple.Notes"), "nothing else")
    func blocks(_ text: String) -> Bool { own.blocks(URL(string: text)) }
    expect(blocks("https://bank.example/a") && blocks("https://my.bank.example") && blocks("https://WWW.Bank.Example"), "the site and all below it")
    expect(!blocks("https://notbank.example") && !blocks("https://example.com/?bank.example") && !own.blocks(nil), "no other")
    let page = ScreenState(app: "Safari", window: "", isBrowser: true, lines: [])
    let url = AgentPolicy.decide(
      .url(URL(string: "https://bank.example")!), on: page, goal: "open bank.example", granted: ["Safari"], approvals: Approvals())
    if case .refuse = url {} else { expect(false, "not opened, even when asked for: \(url)") }
    let hidden = ScreenState.offLimits(app: "Safari", site: "bank.example")
    if case .refuse = AgentPolicy.decide(.scroll("down"), on: hidden, goal: "scroll", granted: ["Safari"], approvals: Approvals()) {
    } else { expect(false, "nothing is done there") }
    expect(CaptureExclusions().isExcludedApplication(name: "Photos", bundleID: "com.apple.photos"), "no pictures of it")
    own.set()
    expect(!AgentPolicy.isBlocked(app: "Photos") && !blocks("https://bank.example"), "free again")
  }

  private func looking() {
    let screen = ScreenState(
      app: "Safari", window: "Shop", isBrowser: true,
      lines: [
        .control(ScreenControl(id: 1, kind: .field, label: "Search", isSearch: true)), .control(ScreenControl(id: 2, kind: .area, label: "Message")),
        .control(ScreenControl(id: 3, kind: .button, label: "Send")), .control(ScreenControl(id: 4, kind: .link, label: "News")),
        .control(ScreenControl(id: 5, kind: .checkbox, label: "Dark mode")), .control(ScreenControl(id: 6, kind: .tab, label: "Details")),
      ])
    func refuses(_ step: AgentStep) -> Bool {
      if case .refuse = AgentPolicy.decide(
        step, on: screen, goal: "send hello", granted: ["Safari"], approvals: Approvals(everyday: false, serious: false)) { true } else { false }
    }
    let changing: [AgentStep] = [.type(id: 2, text: "hello", submit: false), .click(3), .click(5), .press(.closeTab), .menu(["File", "Save"]), .press(.enter)]
    let looking: [AgentStep] = [.type(id: 1, text: "hello", submit: true), .click(4), .click(6), .scroll("down"), .open("Notes"), .answer("Hi")]
    expect(changing.allSatisfy { !refuses($0) }, "asked for, so done")
    OwnLimits.shared.set(looksOnly: true)
    defer { OwnLimits.shared.set() }
    for step in changing { expect(refuses(step), "only looking: no \(step)") }
    for step in looking { expect(!refuses(step), "only looking: \(step)") }
  }
}
