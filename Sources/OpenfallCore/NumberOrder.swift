import CoreGraphics
import Foundation

/// "Show numbers", "click 12", "hide numbers": what is on screen is clicked by its number, without a
/// model and without a hand. Whole phrases only, and numbers mean something only while they are shown.
public enum NumberOrder: Equatable, Sendable {
  case show, hide
  case click(Int)
  /// Opens the row or file with that number, as a double click does.
  case open(Int)

  /// `text` is in small letters, without politeness and marks at its end. `shown` is how many numbers
  /// are on screen.
  public static func parse(_ text: String, shown: Int) -> NumberOrder? {
    if shows.contains(text) { return .show }
    guard shown > 0 else { return nil }
    if hides.contains(text) { return .hide }
    let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    guard let match = verbs.first(where: { words.starts(with: $0.0) }) else {
      return number(words[...], afterVerb: false, shown: shown).map(NumberOrder.click)
    }
    return number(words.dropFirst(match.0.count), afterVerb: true, shown: shown).map(match.1 ? NumberOrder.open : NumberOrder.click)
  }

  private static func number(_ words: ArraySlice<String>, afterVerb: Bool, shown: Int) -> Int? {
    var words = words
    if words.first == "the" { words.removeFirst() }
    if words.first == "number" { words.removeFirst() } else if !afterVerb, words.count == 1, Int(words.first!) == nil,
      small[words.first!] == nil, tens[words.first!] == nil
    {
      return nil
    }
    let value: Int? = switch words.count {
    case 1: Int(words.first!) ?? small[words.first!] ?? tens[words.first!] ?? (afterVerb ? misheard[words.first!] : nil)
    // "twenty one"
    case 2: tens[words.first!].flatMap { ten in small[words.last!].flatMap { $0 < 10 ? ten + $0 : nil } }
    default: nil
    }
    return value.flatMap { (1...shown).contains($0) ? $0 : nil }
  }

  private static let shows: Set<String> = [
    "show numbers", "show the numbers", "show me numbers", "show me the numbers", "number everything", "show click numbers",
    "show numbers on screen", "show numbers on the screen",
  ]
  private static let hides: Set<String> = [
    "hide numbers", "hide the numbers", "remove numbers", "remove the numbers", "clear numbers", "clear the numbers",
    "no numbers", "numbers off",
  ]
  /// The longest first.
  private static let verbs: [([String], Bool)] = [
    (["double", "click", "on"], true), (["double", "click"], true), (["open"], true),
    (["click", "on"], false), (["tap", "on"], false), (["click"], false), (["tap"], false), (["press"], false),
    (["select"], false), (["choose"], false), (["pick"], false), (["hit"], false),
  ]
  private static let small = Dictionary(
    uniqueKeysWithValues: [
      "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen",
      "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ].enumerated().map { ($1, $0 + 1) })
  private static let tens = Dictionary(
    uniqueKeysWithValues: ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"].enumerated().map {
      ($1, ($0 + 2) * 10)
    })
  private static let misheard = ["to": 2, "too": 2, "for": 4, "won": 1, "ate": 8, "tree": 3, "sex": 6]
}

/// Which of the things on screen get a number, and where it stands.
public enum NumberPlaces {
  public static let most = 150
  public static let height = 16.0

  /// The indices of the frames to number, in their order. Something that lies on another at the same
  /// place, like the link in a row, is the same to the eye and gets none.
  public static func chosen(_ frames: [CGRect], in area: CGRect) -> [Int] {
    var result: [Int] = []
    for (index, frame) in frames.enumerated() where result.count < most {
      guard frame.width >= 6, frame.height >= 6, area.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
      let isTwin = result.contains { other in
        let both = frames[other].intersection(frame)
        return !both.isNull && both.width * both.height > 0.75 * max(frames[other].width * frames[other].height, frame.width * frame.height)
      }
      if !isTwin { result.append(index) }
    }
    return result
  }

  public static func width(of number: Int) -> CGFloat { CGFloat(String(number).count) * 7.5 + 8 }

  /// A badge for each of `frames`, at a corner where no other lies. Y grows downwards.
  public static func badges(for frames: [CGRect], in area: CGRect) -> [CGRect] {
    var result: [CGRect] = []
    for (index, frame) in frames.enumerated() {
      let size = CGSize(width: width(of: index + 1), height: height)
      let left = frame.minX - 5, right = frame.maxX - size.width + 5
      let top = frame.minY - 7, bottom = frame.maxY - size.height + 7
      let corners = [(left, top), (right, top), (left, bottom), (right, bottom)].map { x, y in
        CGRect(
          origin: CGPoint(
            x: min(max(x, area.minX), area.maxX - size.width), y: min(max(y, area.minY), area.maxY - size.height)),
          size: size)
      }
      result.append(corners.first { corner in !result.contains { $0.intersects(corner) } } ?? corners[0])
    }
    return result
  }
}
