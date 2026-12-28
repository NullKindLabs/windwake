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
