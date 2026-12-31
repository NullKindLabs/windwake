import CoreGraphics
import Foundation
@testable import OpenfallCore

/// Clicking by number: what counts as an order, and where the numbers stand.
struct NumberOrderTests {
  func all() {
    orders()
    neverByChance()
    notTheApp()
    places()
  }

  private func parse(_ text: String, _ shown: Int = 40) -> NumberOrder? {
    guard case .number(let order) = ScreenOrder.parse(text, numbers: shown, resolve: { $0 == "notes" ? "Notes" : nil }) else {
      return nil
    }
    return order
  }

  private func orders() {
    for text in ["Show numbers", "show the numbers.", "Please show numbers", "can you show me the numbers?"] {
      expect(parse(text, 0) == .show, "\(text) shows them")
    }
    expect(parse("Hide numbers") == .hide && parse("hide numbers", 0) == nil, "gone when there are some")
    for text in ["click 12", "Click twelve.", "click on number 12", "press the number twelve", "tap 12", "number 12", "12", "twelve", "please click 12"] {
      expect(parse(text) == .click(12), "\(text) clicks 12, not \(String(describing: parse(text)))")
    }
    expect(parse("click twenty one") == .click(21) && parse("click thirty-four") == .click(34), "longer numbers")
    expect(parse("double click 7") == .open(7) && parse("open number seven") == .open(7), "opened")
    expect(parse("click to") == .click(2) && parse("click for") == .click(4) && parse("to") == nil, "misheard only behind a verb")
  }

  private func neverByChance() {
    expect(parse("click 12", 0) == nil && parse("12", 0) == nil, "nothing without numbers on screen")
    expect(parse("click 41") == nil && parse("click 0") == nil, "only a number that is there")
    for text in [
      "don't click 12", "click 12?", "click the blue button", "open notes", "click 3 files", "two minutes", "add 12 to it",
      "click twelve hundred", "click five six", "press enter", "what is 12", "one of them",
    ] { expect(parse(text) == nil, "\(text) is no number to click") }
  }

  /// Apple has an app of that name.
  private func notTheApp() {
    let names = SpokenNames(apps: ["Numbers", "Notes"])
    for text in ["show numbers", "Show Numbers.", "hide numbers", "click 12"] {
      expect(SpokenSteps(text, names: names).items.isEmpty, "\(text) opens nothing while it is said")
    }
    expect(!SpokenSteps("open Numbers", names: names).items.isEmpty, "the app still opens")
  }

  private func places() {
    let window = CGRect(x: 100, y: 100, width: 600, height: 400)
    let row = CGRect(x: 110, y: 120, width: 200, height: 24)
    let frames = [
      row, row.insetBy(dx: 2, dy: 1), CGRect(x: 110, y: 150, width: 20, height: 20), CGRect(x: 110, y: 700, width: 50, height: 20),
      CGRect(x: 300, y: 300, width: 2, height: 2), CGRect(x: 100, y: 100, width: 600, height: 400),
    ]
    expect(NumberPlaces.chosen(frames, in: window) == [0, 2, 5], "what is seen, once")
    let many: [CGRect] = (0..<400).map { (index: Int) -> CGRect in
      CGRect(x: 100 + (index % 40) * 14, y: 100 + (index / 40) * 30, width: 12, height: 12)
    }
    let clock = ContinuousClock()
    var badges: [CGRect] = []
    let time = clock.measure { badges = NumberPlaces.badges(for: NumberPlaces.chosen(many, in: window).map { many[$0] }, in: window) }
    expect(badges.count == NumberPlaces.most, "not more than one can take in")
    expect(badges.allSatisfy(window.contains), "all on the screen")
    expect(time < .milliseconds(60), "placed at once: \(time)")
    let pair = NumberPlaces.badges(for: [row, CGRect(x: 110, y: 121, width: 90, height: 22)], in: window)
    expect(!pair[0].intersects(pair[1]), "none lies on another")
  }
}
