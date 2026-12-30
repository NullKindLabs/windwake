import CoreGraphics
import Foundation
@testable import OpenfallCore

struct SpokenStepsTests {
  private let names = SpokenNames(
    apps: [
      "Brave Browser", "Google Chrome", "Microsoft Teams", "Microsoft Word", "Slack", "Notes",
      "Visual Studio Code", "Terminal", "Music", "Home", "Safari",
    ], browsers: ["Brave Browser", "Google Chrome", "Safari"],
    sites: SiteBook([
      KnownSite(
        url: URL(string: "https://ci.example.test/board")!, title: "CI Dashboard", visits: 40)
    ]))

  private func read(_ text: String, _ scene: SpokenScene = SpokenScene()) -> SpokenSteps {
    SpokenSteps(text, names: names, scene: scene)
  }
  /// Short names for the steps: "open Slack", "visit Wikipedia @Brave Browser".
  private func brief(_ steps: SpokenSteps) -> [String] {
    steps.items.map {
      let end = $0.isClosed ? "" : "…"
      switch $0.step {
      case .open(let app): return "open \(app)" + end
      case .visit(let name, _, let browser): return "visit \(name) @\(browser ?? "-")" + end
      case .search(let query, let place, _, let browser):
        return "search \(place ?? "web"): \(query) @\(browser ?? "-")" + end
      }
    }
  }
  private func check(
    _ text: String, _ wanted: [String], rest: String? = nil, open: Bool = false,
    line: UInt = #line
  ) {
    let steps = read(text)
    expect(brief(steps) == wanted, "\(text) → \(brief(steps)) rest \(steps.rest ?? "-")", line: line)
    expect(steps.rest == rest, "\(text) → rest \(steps.rest ?? "-")", line: line)
    expect(steps.isOpenEnded == open, "\(text) → open-ended \(steps.isOpenEnded)", line: line)
  }

  /// The sentence this was made for, as it grows word by word.
  func growsWithTheSentence() {
    check("Hey", [], open: true)
    check("Hey, open", [], rest: "Hey open", open: true)
    check("Hey, open Brave", ["open Brave Browser…"])
    check("Hey, open Brave and", ["open Brave Browser"], open: true)
    check("Hey open Brave and then go to", ["open Brave Browser"], rest: "and then go to", open: true)
    check(
      "Hey open Brave and then go to Wikipedia",
      ["open Brave Browser", "visit Wikipedia @Brave Browser…"])
    check(
      "Hey open Brave and then go to Wikipedia and then search about cricket",
      [
        "open Brave Browser", "visit Wikipedia @Brave Browser",
        "search Wikipedia: cricket @Brave Browser…",
      ])
    // As it is really said, and really heard.
    let all = [
      "open Brave Browser", "visit Wikipedia @Brave Browser",
      "search Wikipedia: cricket @Brave Browser…",
    ]
    check("Hey, open Brave and then in Brave, you can open Wikipedia and then search for cricket.", all)
    check("hey open brave and then in way brave you can open wikipedia and then search for cricket", all)
    check("Hey open Brave go to Wikipedia search about cricket", all)
  }

  func readsNames() {
    check("Open Teams and Slack", ["open Microsoft Teams", "open Slack…"])
    check("Please open the Slack app for me", ["open Slack…"])
    check("Open VS Code", ["open Visual Studio Code…"])
    check("Open YouTube in Chrome", ["visit YouTube @Google Chrome…"])
    check("Go to youtube.com and", ["visit YouTube @-"], open: true)
    check("Go to news.example.com", ["visit news.example.com @-…"])
    check("Open my CI dashboard", ["visit CI Dashboard @-…"])
    check("Hey Brave and", ["open Brave Browser"], open: true)
    check("Hey Brave", [], rest: "Hey Brave")
    check("Can you open Google Chrome", ["open Google Chrome…"])
  }

  func searches() {
    check("Search for cats and dogs", ["search web: cats and dogs @-…"])
    check(
      "Search for salt and pepper and tell me the price", ["search web: salt and pepper @-"],
      rest: "and tell me the price")
    check("Search YouTube for lo-fi music", ["search YouTube: lo-fi music @-…"])
    check("Search for lo-fi music on YouTube", ["search YouTube: lo-fi music @-…"])
    check("Search for flights in Chrome please", ["search web: flights @Google Chrome…"])
    check("Go to Wikipedia and search the web for tea", ["visit Wikipedia @-", "search web: tea @-…"])
    check("Search for the", [], rest: "Search for the", open: true)
    check("Search for", [], rest: "Search for", open: true)
    check("Search for it", [], rest: "Search for it")
    // The words of a search keep their case and are encoded whole.
    let url = read("Search for C++ & Rust 100%").items.first.map { item -> String in
      if case .search(_, _, let url, _) = item.step { return url.absoluteString }
      return ""
    }
    expect(url == "https://www.google.com/search?q=C%2B%2B%20Rust%20100%25", url ?? "")
  }

  /// Everything that only looks like a step belongs to a task, or to nobody.
  func leavesTheRestAlone() {
    check("Open Brave settings", [], rest: "Open Brave settings")
    check("Open the Wikipedia article about cats", [], rest: "Open the Wikipedia article about cats")
    check("How do I open Brave", [], rest: "How do I open Brave")
    check("He said open Brave", [], rest: "He said open Brave")
    check("Open Terminal", [], rest: "Open Terminal")
    check("Open the file I saved", [], rest: "Open the file I saved")
    check("Go to home", [], rest: "Go to home")
    check("Open Slack and search for the invoice", ["open Slack"], rest: "and search for the invoice")
    check(
      "Go to Gmail and search for invoices", ["visit Gmail @-"], rest: "and search for invoices")
    check(
      "Open Teams and say hi to Sam", ["open Microsoft Teams"], rest: "and say hi to Sam")
    for text in [
      "Don't open Brave", "Open Brave no wait", "Never open Slack", "Open Slack actually Notes",
      "Do not go to YouTube", "Open Brave and then cancel",
    ] {
      let steps = read(text)
      expect(steps.items.isEmpty && steps.isRevised, text)
    }
    // No name two apps share, and no app that is off limits.
    let two = SpokenNames(apps: ["Microsoft Remote", "Google Remote"])
    expect(SpokenSteps("open Remote", names: two).items.isEmpty)
  }

  func correctsItself() {
    func corrected(_ text: String) -> [String]? {
      SpokenSteps.corrected(text, names: names).map(brief)
    }
    expect(corrected("Open Brave, no, open Chrome")! == ["open Google Chrome…"])
    expect(corrected("Open Brave, no, Chrome")! == ["open Google Chrome…"])
    expect(corrected("Open Brave. No wait, I mean Slack.")! == ["open Slack…"])
    expect(corrected("Open Brave, no, the other one") == nil)
    expect(corrected("Open Brave, don't open Chrome") == nil)
    expect(corrected("Open Brave") == nil)
  }

  /// The final text is written by another recognizer: only what is really new is left to do.
  func doesNothingTwice() {
    let live = read("Hey open brave and then go to wikipedia and then search about crickets")
    let done = live.items.map(\.step)
    let final = read("Okay, open Brave, and then go to Wikipedia, and then search about cricket.")
    expect(SpokenSteps.remaining(final.items, done: done).isEmpty)
    let more = read("Open Brave and then go to Wikipedia and then search for football")
    expect(SpokenSteps.remaining(more.items, done: done).count == 1)
    let other = read("Open Chrome")
    expect(SpokenSteps.remaining(other.items, done: Array(done.prefix(1))) == [.open("Google Chrome")])
    let twice = read("Open Slack and open Notes and open Slack")
    expect(SpokenSteps.remaining(twice.items, done: [.open("Slack"), .open("Notes")]) == [.open("Slack")])
  }

  /// "Open Brave." A moment later: "Go to Wikipedia." Then: "Search for cricket."
  func remembersTheScene() {
    var scene = read("Open Brave").scene
    expect(brief(read("Go to Wikipedia", scene)) == ["visit Wikipedia @Brave Browser…"])
    scene = read("Go to Wikipedia", scene).scene
    expect(brief(read("Search for cricket", scene)) == ["search Wikipedia: cricket @Brave Browser…"])
    expect(read("Search for cricket", read("Open Slack").scene).items.isEmpty)
  }

  func isQuick() {
    let many = SpokenNames(
      apps: (0..<400).map { "Some App \($0)" } + ["Brave Browser"], browsers: ["Brave Browser"])
    let clock = ContinuousClock()
    let time = clock.measure {
      for _ in 0..<200 {
        _ = SpokenSteps(
          "Hey open Brave and then go to Wikipedia and then search about cricket", names: many)
      }
    }
    expect(time < .milliseconds(400), "\(time)")
  }

  func marksCertainAndGrowingNames() {
    let apps = SpokenNames(
      apps: ["Brave Browser", "Google Chrome", "Visual Studio Code", "Notes", "Wikipedia"],
      browsers: ["Brave Browser", "Google Chrome"])
    // Full unambiguous .open app name is certain and not growing.
    let brave = SpokenSteps("open Brave Browser", names: apps).items
    expect(brave.count == 1 && brave[0].isCertain && !brave[0].mayGrow, "Brave Browser certain")
    // Single word app name is never certain.
    let notes = SpokenSteps("open Notes", names: apps).items
    expect(notes.count == 1 && !notes[0].isCertain, "Notes single word not certain")
    // Site visit is never certain, even when multi-word or matching an app name.
    let wikiVisit = SpokenSteps("go to Wikipedia", names: apps).items
    expect(wikiVisit.count == 1 && !wikiVisit[0].isCertain, "visit never certain")
    let googleVisit = SpokenSteps("go to Google", names: apps).items
    expect(googleVisit.count == 1 && !googleVisit[0].isCertain && googleVisit[0].mayGrow, "Google grows")
    // Prefix of a longer name mayGrow and is never certain.
    let studioNames = SpokenNames(apps: ["Visual Studio", "Visual Studio Code"])
    let vs = SpokenSteps("open Visual Studio", names: studioNames).items
    expect(vs.count == 1 && !vs[0].isCertain && vs[0].mayGrow, "Visual Studio grows")
    let vsc = SpokenSteps("open Visual Studio Code", names: studioNames).items
    expect(vsc.count == 1 && vsc[0].isCertain && !vsc[0].mayGrow, "Visual Studio Code certain")
    // Correction cancels earlier steps.
    let revised = SpokenSteps("open Brave Browser, actually Safari", names: apps)
    expect(revised.isRevised && revised.items.isEmpty)
  }

  func ignoresLateMisheardFinal() {
    let done: [SpokenStep] = [.open("Brave Browser")]
    let misheard = read("Open grade browser")
    // Same/misheard command is ignored both when turnIsWhole is true and false.
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: true, done: done, finalSteps: misheard,
        finalText: "Open grade browser") == .ignore)
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: false, done: done, finalSteps: misheard,
        finalText: "Open grade browser") == .ignore)
    // Echo prefix fragment ("Browser bro") is stripped, while real short words ("no", "go") stay.
    let echo = read("Open Brave Browser bro")
    expect(echo.items.map(\.step) == [.open("Brave Browser")] && echo.rest == nil, "strips echo bro")
    let withNo = SpokenSteps.tokens("Open Brave, no")
    expect(SpokenSteps.strippingEchoFragment(withNo).last?.key == "no", "keeps no")
    // Executed prefix + genuine continuation runs ONLY the continuation, even when turn was clear and whole.
    let followUp = read("Open Brave Browser and check my email")
    let cont = SpokenSteps.compareLateFinal(
      turnWasClear: true, turnIsWhole: true, done: done, finalSteps: followUp,
      finalText: "Open Brave Browser and check my email")
    if case .continueWith(let remaining, let rest) = cont {
      expect(remaining.isEmpty && rest == "and check my email", "continuation kept: \(cont)")
    } else {
      expect(false, "expected .continueWith, got \(cont)")
    }
    // Conflicting target does NOT run automatically: asks with "Do it", even with a rest or shared later step.
    let otherApp = read("Open Google Chrome")
    let conflict = SpokenSteps.compareLateFinal(
      turnWasClear: true, turnIsWhole: true, done: done, finalSteps: otherApp,
      finalText: "Open Google Chrome")
    if case .confirmConflict(let newText, let prompt) = conflict {
      expect(newText == "Open Google Chrome" && prompt.contains("Brave Browser") && prompt.contains("Google Chrome"))
    } else {
      expect(false, "expected .confirmConflict, got \(conflict)")
    }
    let conflictWithRest = read("Open Google Chrome and check my email")
    if case .confirmConflict = SpokenSteps.compareLateFinal(
      turnWasClear: true, turnIsWhole: true, done: done, finalSteps: conflictWithRest,
      finalText: "Open Google Chrome and check my email")
    {
    } else {
      expect(false, "expected .confirmConflict even with rest")
    }
    let conflictSharedLater = read("Open Notes and open Brave Browser")
    if case .confirmConflict = SpokenSteps.compareLateFinal(
      turnWasClear: true, turnIsWhole: true, done: done, finalSteps: conflictSharedLater,
      finalText: "Open Notes and open Brave Browser")
    {
    } else {
      expect(false, "expected .confirmConflict even with shared later step")
    }
    // Completely unrelated risky command is NOT ignored when !turnIsWhole.
    let unrelated = read("Delete all files")
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: false, done: done, finalSteps: unrelated,
        finalText: "Delete all files") != .ignore)
    // Incomplete tail is NOT ignored.
    let openEnded = read("Open Brave Browser and")
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: true, done: done, finalSteps: openEnded,
        finalText: "Open Brave Browser and") != .ignore)
    // Misheard non-step rewrites after a clear, whole local turn are ignored.
    let notesDone = [SpokenStep.open("Notes")]
    let nose = read("Open nose")
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: true, done: notesDone, finalSteps: nose,
        finalText: "Open nose") == .ignore)
    let north = read("Open North")
    expect(
      SpokenSteps.compareLateFinal(
        turnWasClear: true, turnIsWhole: true, done: notesDone, finalSteps: north,
        finalText: "Open North") == .ignore)
    // Steps before a correction word are returned so dropping "actually" cannot resurrect them.
    let retracted = SpokenSteps.beforeRevision(
      "Open Notes, actually open Calculator", names: names)
    expect(retracted == [.open("Notes")], "expected [.open(Notes)], got \(retracted)")
    let multiRetracted = SpokenSteps.beforeRevision(
      "Open Notes, no, Safari, actually open Calculator", names: names)
    expect(multiRetracted.count == 2 && multiRetracted[0] == .open("Notes"))
  }

  func judgesIndirectQuestionsComplete() {
    expect(
      SpeechClauseSafetyClassifier.classify(
        "tell me what 7 times 9 is", isUncertain: false, isFinal: true) == .safe)
    expect(
      SpeechClauseSafetyClassifier.classify(
        "Open Calculator, and then tell me what 7 times 9 is", isUncertain: false, isFinal: true)
        == .safe)
    expect(
      SpeechClauseSafetyClassifier.classify(
        "find out where the nearest cafe is", isUncertain: false, isFinal: true) == .safe)
    // Genuinely unfinished phrases stay incomplete.
    if case .incomplete = SpeechClauseSafetyClassifier.classify(
      "open the", isUncertain: false, isFinal: true) {} else { expect(false, "open the incomplete") }
    if case .incomplete = SpeechClauseSafetyClassifier.classify(
      "tell me what is", isUncertain: false, isFinal: true) {} else {
      expect(false, "tell me what is incomplete")
    }
  }
}

struct PointerPathTests {
  func fliesShortAndStaysOnCourse() {
    let a = CGPoint(x: 100, y: 100)
    let b = CGPoint(x: 1500, y: 800)
    expect(PointerPath.duration(from: a, to: b) <= 0.30)
    expect(PointerPath.duration(from: a, to: CGPoint(x: 140, y: 100)) >= 0.12)
    expect(PointerPath.duration(from: a, to: a) == 0)
    expect(PointerPath.duration(from: a, to: b, isStill: true) == 0)
    let bend = PointerPath.control(from: a, to: b)
    let middle = CGPoint(x: 800, y: 450)
    expect(abs(PointerPath.distance(bend, middle) - 46) < 0.01)
  }
  func aimsAndLabels() {
    expect(PointerPath.aim(in: CGRect(x: 10, y: 10, width: 80, height: 20)) == CGPoint(x: 50, y: 20))
    expect(
      PointerPath.aim(in: CGRect(x: 0, y: 0, width: 1000, height: 40)) == CGPoint(x: 120, y: 20))
    expect(PointerPath.flipped(CGPoint(x: 5, y: 10), mainHeight: 900) == CGPoint(x: 5, y: 890))
    expect(PointerPath.label("Click\n  Send") == "Click Send")
    expect(PointerPath.label(String(repeating: "a", count: 90)).count == 34)
  }
}
