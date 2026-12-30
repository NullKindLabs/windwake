import Foundation
import NaturalLanguage

/// Numbered word indexing (via `NLTokenizer` so spaceless scripts like Japanese work),
/// symbol-preserving range reconstruction, and safe result sanitization.
public struct JobWords: Sendable, Equatable {
  public struct Token: Sendable, Equatable {
    public let index: Int  // 1-based
    public let text: String
    public let normalized: String
    public let range: Range<String.Index>
  }

  public let original: String
  public let tokens: [Token]

  public init(_ text: String) {
    self.original = text
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    var ranges: [Range<String.Index>] = []
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
      // `anna@example.com` and `3:30` are one word although the tokenizer may see two.
      if let last = ranges.last, Self.isJoined(text[last], text[last.upperBound..<range.lowerBound], text[range]) {
        ranges[ranges.count - 1] = last.lowerBound..<range.upperBound
      } else {
        ranges.append(range)
      }
      return true
    }
    self.tokens = ranges.enumerated().map { offset, range in
      let grown = Self.withSymbols(range, in: text)
      let slice = String(text[grown])
      return Token(
        index: offset + 1, text: slice,
        normalized: slice.precomposedStringWithCanonicalMapping.lowercased(), range: grown)
    }
  }

  private static func isJoined(_ left: Substring, _ gap: Substring, _ right: Substring) -> Bool {
    guard !gap.isEmpty, !isSpaceless(left), !isSpaceless(right) else { return false }
    if gap.allSatisfy({ "@.:/-_'’&+#%".contains($0) }) { return true }
    return gap == "," && left.last?.isNumber == true && right.first?.isNumber == true
  }

  /// Scripts written without spaces: a word there never reaches into its neighbour.
  private static func isSpaceless(_ text: Substring) -> Bool {
    text.unicodeScalars.contains {
      switch $0.value {
      case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x9FFF: true
      default: false
      }
    }
  }

  /// `$50`, `C++` and `30%` keep what belongs to them; sentence punctuation stays outside.
  private static func withSymbols(_ range: Range<String.Index>, in text: String) -> Range<String.Index> {
    func belongs(_ mark: Character) -> Bool {
      "+#%&@*=~^°_-/§".contains(mark) || mark.isCurrencySymbol
    }
    var low = range.lowerBound, high = range.upperBound
    while low > text.startIndex, belongs(text[text.index(before: low)]) { low = text.index(before: low) }
    while high < text.endIndex, belongs(text[high]) { high = text.index(after: high) }
    return low..<high
  }

  /// Compact numbered form for the model prompt: `"1:Open 2:the 3:calendar"`.
  public var numbered: String {
    tokens.map { "\($0.index):\($0.text)" }.joined(separator: " ")
  }

  /// Normalized token strings from any text using `JobWords`.
  public static func normalize(_ text: String) -> [String] {
    JobWords(text).tokens.map(\.normalized)
  }

  /// Reconstructs exact original text for a sorted list of 1-based token indices.
  public func text(for indices: [Int]) -> String {
    let sorted = Array(Set(indices)).sorted().filter { $0 >= 1 && $0 <= tokens.count }
    guard !sorted.isEmpty else { return "" }
    var spans: [ClosedRange<Int>] = []
    for idx in sorted {
      if let last = spans.last, idx == last.upperBound + 1 {
        spans[spans.count - 1] = last.lowerBound...idx
      } else {
        spans.append(idx...idx)
      }
    }
    return spans.map { span in
      String(original[tokens[span.lowerBound - 1].range.lowerBound..<tokens[span.upperBound - 1].range.upperBound])
    }.joined(separator: " ")
  }

  /// Parses `"1-3"` or `"1-3,9-12"` and reconstructs exact user text from the original request.
  public func extract(spec: String) -> (text: String, indices: [Int])? {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !tokens.isEmpty else { return nil }
    var indices: [Int] = []
    for part in trimmed.split(separator: ",", omittingEmptySubsequences: false) {
      let piece = part.trimmingCharacters(in: .whitespaces)
      guard !piece.isEmpty else { return nil }
      if let dash = piece.firstIndex(of: "-") {
        guard piece.lastIndex(of: "-") == dash,
          let a = Int(piece[..<dash]), let b = Int(piece[piece.index(after: dash)...]),
          a >= 1, b >= a, b <= tokens.count
        else { return nil }
        indices.append(contentsOf: a...b)
      } else {
        guard let a = Int(piece), a >= 1, a <= tokens.count else { return nil }
        indices.append(a)
      }
    }
    let unique = Array(Set(indices)).sorted()
    return (text(for: unique), unique)
  }

  /// Strips only control chars and bidi overrides while keeping `\n`, `\t`, ZWJ, and ZWNJ.
  /// Neutralizes `{{ }}` and cuts at a word boundary.
  public static func sanitizeResult(_ raw: String, limit: Int) -> String {
    let bidiOverrides: Set<UInt32> = [
      0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
      0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF,
    ]
    var cleaned = ""
    for scalar in raw.unicodeScalars {
      if bidiOverrides.contains(scalar.value) { continue }
      if scalar.properties.generalCategory == .control, scalar.value != 0x0A, scalar.value != 0x09 {
        continue
      }
      cleaned.unicodeScalars.append(scalar)
    }
    let neutralized = cleaned
      .replacingOccurrences(of: "{{", with: "{ {")
      .replacingOccurrences(of: "}}", with: "} }")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard neutralized.count > limit else { return neutralized }
    let cut = neutralized.index(neutralized.startIndex, offsetBy: limit)
    let prefix = neutralized[..<cut]
    if let space = prefix.lastIndex(where: \.isWhitespace), space > neutralized.startIndex {
      return prefix[..<space].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
    return String(prefix) + "…"
  }

  /// Single-pass `{{id}}` substitution using already-sanitized result strings.
  public static func substitute(_ text: String, with results: [Int: String]) -> String {
    var out = ""
    var cursor = text.startIndex
    for match in text.matches(of: /\{\{(\d+)\}\}/) {
      out += text[cursor..<match.range.lowerBound]
      if let id = Int(match.1), let value = results[id] { out += value } else { out += text[match.range] }
      cursor = match.range.upperBound
    }
    out += text[cursor...]
    return out
  }
}
