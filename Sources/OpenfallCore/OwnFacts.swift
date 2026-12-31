import Foundation

/// Things the user wants Windwake to know, in their own words: "my sister is Asha".
public struct OwnFacts: Codable, Equatable, Sendable {
  public struct Fact: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var text: String
    public init(id: UUID = UUID(), text: String) { (self.id, self.text) = (id, text) }
  }
  public private(set) var items: [Fact] = []
  static let most = 60, longest = 240
  public init() {}

  /// Keeps `text`. "My sister is Maya" takes the place of what was said about "my sister" before.
  public mutating func keep(_ text: String) {
    let text = ScreenState.clean(text, Self.longest)
    guard !text.isEmpty else { return }
    let subject = Self.subject(text)
    items.removeAll { $0.text.caseInsensitiveCompare(text) == .orderedSame || subject != nil && Self.subject($0.text) == subject }
    items.append(Fact(text: text))
    if items.count > Self.most { items.removeFirst(items.count - Self.most) }
  }
  public mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }

  /// Forgets whatever has all words of `text` that say something. Returns what is gone.
  public mutating func forget(_ text: String) -> [Fact] {
    let wanted = Self.telling(text)
    guard !wanted.isEmpty else { return [] }
    let gone = items.filter { wanted.isSubset(of: Self.telling($0.text)) }
    items.removeAll(where: gone.contains)
    return gone
  }

  /// What the model gets; the newest when it is too much.
  public var lines: [String] {
    var room = 2_000
    return items.reversed().prefix { room -= $0.text.count; return room >= 0 }.reversed().map(\.text)
  }

  private static func subject(_ text: String) -> String? {
    let said = AgentPolicy.words(ScreenState.folded(text))
    guard ["my", "our"].contains(said.first), let verb = said.firstIndex(where: { ["is", "are", "was"].contains($0) }), (2...5).contains(verb) else {
      return nil
    }
    return said[..<verb].joined(separator: " ")
  }
  private static func telling(_ text: String) -> Set<String> {
    Set(AgentPolicy.words(ScreenState.folded(text))).subtracting([
      "my", "our", "i", "me", "you", "is", "are", "was", "am", "the", "a", "an", "of", "to", "in", "on", "at", "and", "that", "it", "s", "m",
      "about", "what", "know", "remember", "do", "does", "have", "has",
    ])
  }
}

/// "Remember that my sister is Asha", "forget my sister", "what do you know about me?"
public enum FactOrder: Equatable, Sendable {
  case keep(String), forget(String)
  case forgetAll, list
  /// A password or a code: it is neither kept nor sent.
  case secret

  public init?(_ text: String) {
    guard text.count <= 400 else { return nil }
    let said = text.trimmingCharacters(in: .whitespacesAndNewlines).replacing("’", with: "'")
    guard let first = said.first, "rfwspocnkdRFWSPOCNKD".contains(first) else { return nil }
    let bare = said.trimmingCharacters(in: CharacterSet(charactersIn: " .!?")).replacing(/^(?i:please |ok |okay |can you |could you )+/, with: "")
    if bare.wholeMatch(of: /(?i:what (?:do|did) you (?:know|remember)(?: about me)?|what have you remembered(?: about me)?|show(?: me)? what you (?:know|remember)(?: about me)?)/) != nil {
      self = .list
    } else if bare.wholeMatch(of: /(?i:forget (?:everything|all)(?: you know| you remember)?(?: about me)?)/) != nil {
      self = .forgetAll
    } else if let match = bare.wholeMatch(of: /(?i:forget (?:that |about |what you know about |what i said about )?)((?i:my|our|i|i'm|we)\b.+)/) {
      self = .forget(String(match.1))
    } else if let match = bare.wholeMatch(of: /(?i:remember|keep in mind|note|don't forget)(?i:,? that,? )(.{3,})/) ?? bare.wholeMatch(of: /(?i:remember)(?i::? )((?i:my|our|i|i'm|we)\b.{3,})/) {
      let fact = String(match.1)
      let words = AgentPolicy.words(ScreenState.folded(fact))
      // "Remember that I have to call Asha at five" wants to be reminded, and "remember my morning as …"
      // gives a name. Both are for the model.
      let isTask = fact.contains(/\b(?i:remind|(?:i|we) (?:have|need|want|got|must|should|will|am going)\b(?: to)?|(?:i|we)'(?:ll|ve got)|don't forget)\b/)
      guard words.count >= 2, !isTask, fact.contains(/\s(?i:as)\s/) == false || words.contains("is") || words.contains("are") else { return nil }
      self = Lesson.isSensitive(field: fact) ? .secret : .keep(fact)
    } else {
      return nil
    }
  }
}
