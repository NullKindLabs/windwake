import Foundation

/// What the user taught Windwake about how they talk: words to write differently, and names of their
/// own to call it by. It is used on every text a recognizer writes, live and final alike, so that
/// what was begun early and what is written in the end agree. With nothing taught it does nothing.
public final class OwnWords: @unchecked Sendable {
  public static let shared = OwnWords()

  public struct Word: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var said: String
    public var meant: String
    public init(id: UUID = UUID(), said: String, meant: String) { (self.id, self.said, self.meant) = (id, said, meant) }
  }

  private let lock = NSLock()
  private var pattern: NSRegularExpression?
  private var meanings: [String: String] = [:]
  private var expected: [String] = []
  private var names: NSRegularExpression?

  public init() {}

  /// Replaces all that was taught before. What cannot be used is left out.
  public func set(_ words: [Word], names: [String] = []) {
    var meanings: [String: String] = [:]
    for word in words.prefix(300) {
      let said = Self.oneLine(word.said), meant = Self.oneLine(word.meant)
      guard said.count <= 60, meant.count <= 500, said.contains(where: \.isLetter), !meant.isEmpty else { continue }
      meanings[Self.key(said)] = meant
    }
    // The longest first, so that "my work mail" goes before "my work".
    let pattern = Self.pattern(of: meanings.keys.sorted { ($0.count, $1) > ($1.count, $0) })
    let own = names.compactMap(Self.name)
    lock.withLock {
      (self.pattern, self.meanings) = (pattern, meanings)
      expected = (meanings.values.filter { $0.split(separator: " ").count <= 4 } + own).sorted()
      self.names = own.isEmpty
        ? nil
        : try? NSRegularExpression(
          pattern: #"^\s*(?:hey|hi|okay|ok|hello)[\s,.!]+(?:"# + own.map(Self.escaped).joined(separator: "|")
            + #")(?![\p{L}\p{N}])[\s,.!?:]*(.*)$"#,
          options: [.caseInsensitive, .dotMatchesLineSeparators])
    }
  }

  /// `text` with everything the user taught put right. Nothing that was put in is looked at again.
  public func applied(to text: String) -> String {
    let (pattern, meanings) = lock.withLock { (self.pattern, self.meanings) }
    guard let pattern else { return text }
    let whole = text as NSString
    var result = "", end = 0
    for match in pattern.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
      result += whole.substring(with: NSRange(location: end, length: match.range.location - end))
      let said = whole.substring(with: match.range)
      result += meanings[Self.key(said)] ?? said
      end = NSMaxRange(match.range)
    }
    return end == 0 ? text : result + whole.substring(from: end)
  }

  /// What follows a name of the user's own; nil without one.
  func command(in text: String) -> String? {
    guard let names = lock.withLock({ names }),
      let match = names.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    else { return nil }
    return (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// What a recognizer should expect to hear.
  public var vocabulary: [String] { lock.withLock { expected } }

  /// The name as it is used, without a "Hey" in front of it; nil when it cannot be one. It is only
  /// listened for behind a greeting, so even an everyday word may be one.
  public static func name(_ typed: String) -> String? {
    var words = oneLine(typed).split(separator: " ").map(String.init)
    if words.count > 1, ["hey", "hi", "okay", "ok", "hello"].contains(words[0].lowercased().filter(\.isLetter)) { words.removeFirst() }
    let name = words.joined(separator: " ")
    let isPlain = name.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "'" }
    return (2...30).contains(name.count) && words.count <= 4 && isPlain && name.contains(where: \.isLetter) ? name : nil
  }

  private static func pattern(of said: [String]) -> NSRegularExpression? {
    guard !said.isEmpty else { return nil }
    return try? NSRegularExpression(
      pattern: #"(?<![\p{L}\p{N}])(?:"# + said.map(escaped).joined(separator: "|") + #")(?![\p{L}\p{N}])"#,
      options: .caseInsensitive)
  }
  private static func escaped(_ words: String) -> String {
    words.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
  }
  private static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
  private static func key(_ text: String) -> String { oneLine(text).lowercased() }
}

/// "Brave kholo" and "band karo Notes": a Hindi order whose words Windwake knows in English, so that
/// it is done at once like "open Brave". Anything longer is a sentence and stays as it was said.
enum HindiOrders {
  static func english(_ text: String) -> String {
    let words = text.split(whereSeparator: \.isWhitespace)
    guard (2...7).contains(words.count) else { return text }
    let plain = words.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
    guard !plain.contains(where: joins.contains) else { return text }
    for (order, verb) in orders where plain.count > order.count {
      let rest: ArraySlice<Substring>
      if Array(plain.suffix(order.count)) == order {
        rest = words.dropLast(order.count)
      } else if Array(plain.prefix(order.count)) == order {
        rest = words.dropFirst(order.count)
      } else {
        continue
      }
      // "Brave ko kholo": the small word belongs to the verb.
      let object = rest.last.map { ["ko", "को"].contains($0.lowercased()) } == true ? rest.dropLast() : rest
      guard !object.isEmpty else { return text }
      return verb + " " + object.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",.!?। "))
    }
    return text
  }

  private static let joins: Set<String> = [
    "aur", "phir", "fir", "tab", "nahi", "mat", "and", "then", "और", "फिर", "नहीं", "मत",
  ]
  private static let orders: [([String], String)] = [
    (["khol", "do"], "open"), (["kholo"], "open"), (["kholiye"], "open"), (["chalu", "karo"], "open"),
    (["खोल", "दो"], "open"), (["खोलो"], "open"), (["खोलिए"], "open"), (["चालू", "करो"], "open"),
    (["band", "kar", "do"], "close"), (["band", "karo"], "close"), (["बंद", "कर", "दो"], "close"), (["बंद", "करो"], "close"),
    (["search", "karo"], "search for"), (["dhoondo"], "search for"), (["dhundo"], "search for"),
    (["सर्च", "करो"], "search for"), (["ढूंढो"], "search for"), (["खोजो"], "search for"),
  ]
}

/// Tells the voice of Windwake from the one of the user, by the words. While it reads an answer aloud
/// the microphone hears it too, and nothing of that may count as a request.
public struct OwnVoice: Sendable {
  private let words: Set<String>
  public init(reading text: String) { words = Set(Self.words(text)) }

  public func isEcho(_ heard: String) -> Bool {
    let heard = Self.words(heard)
    guard !heard.isEmpty else { return true }
    let own = heard.count { words.contains($0) }
    // Recognizers mishear a word here and there, more so from a speaker.
    return Double(own) >= Double(heard.count) * (heard.count < 4 ? 1 : 0.6)
  }
  private static func words(_ text: String) -> [String] {
    text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }
}
