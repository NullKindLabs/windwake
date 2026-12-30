import Foundation

/// A spoken request whose task began before its last word: the clauses heard so far, and what the
/// finished sentence makes of them.
public struct EarlyRequest: Equatable, Sendable {
  /// What to do once a phrase has ended.
  public enum Ending: Equatable, Sendable {
    /// The request is complete, and the task may do all of it.
    case complete
    /// It ends like something that goes on; it is taken as complete unless more follows soon.
    case perhapsComplete
    /// It cannot be a request yet.
    case unfinished
    /// The user should look at the words before they are used.
    case review
    case takenBack
  }

  /// Clauses of the request in the order they were said, those already done included.
  public private(set) var clauses: [String]
  /// What was heard when a phrase ended without ending the request.
  public private(set) var draft: String?
  /// Something heard so far was unclear, so the whole is shown before it is used.
  public private(set) var isUncertain = false

  public init(clauses: [String]) { self.clauses = clauses }

  /// Everything said so far.
  public var text: String { draft ?? Self.joined(clauses) }

  /// Adds a clause that became certain while the user goes on speaking.
  public mutating func add(_ clause: String) {
    if let draft {
      self.draft = Self.joined([draft, clause])
    } else if let last = clauses.last, AgentPolicy.words(clause).starts(with: AgentPolicy.words(last)) {
      // The same clause again, with the words that were still missing.
      clauses[clauses.count - 1] = clause
    } else {
      clauses.append(clause)
    }
  }

  /// Takes the finished words of a phrase, which hold the whole request or only its latest part.
  public mutating func end(_ words: String, isUncertain: Bool) -> String {
    self.isUncertain = self.isUncertain || isUncertain
    var whole = words
    if let draft, !AgentLoop.continues(words, draft) { whole = draft + " " + words }
    draft = whole
    return whole
  }

  public static func ending(of text: String, isUncertain: Bool) -> Ending {
    if SpokenRequest.isTakenBack(text) { return .takenBack }
    switch SpokenRequest.judge(text) {
    case .nothing, .unfinished: return .unfinished
    case .maybeUnfinished: return isUncertain ? .review : .perhapsComplete
    case .complete: break
    }
    switch SpeechClauseSafetyClassifier.classify(text, isUncertain: isUncertain, isFinal: true) {
    case .risky, .uncertain, .incomplete: return .review
    default: return .complete
    }
  }

  /// How long a spoken request is shown before its task starts. Plain ones start at once: the pause
  /// that ended the phrase was the time to go on, and their task still asks before anything serious.
  public static func delay(of route: BarRoute, for request: String, isPatient: Bool) -> Duration {
    let usual = route.delay(isPatient: isPatient)
    guard route == .agent, !isPatient, ending(of: request, isUncertain: false) == .complete else {
      return usual
    }
    return .zero
  }

  /// True when `clauses` are all that was said from the start of `heard` up to where they end. A
  /// clause that was held back, because it was unclear or risky, would be missing between them.
  public static func covers(_ heard: String, _ clauses: [String]) -> Bool {
    let links: Set<String> = ["and", "then", "also", "after", "that", "next", "please", "um", "uh"]
    var rest = AgentPolicy.words(heard)[...]
    guard !clauses.isEmpty else { return false }
    for clause in clauses {
      let words = AgentPolicy.words(clause)
      guard !words.isEmpty else { return false }
      while !rest.starts(with: words) {
        guard let first = rest.first, links.contains(first) else { return false }
        rest = rest.dropFirst()
      }
      rest = rest.dropFirst(words.count)
    }
    return true
  }

  static func joined(_ clauses: [String]) -> String {
    clauses.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .,;")) }
      .joined(separator: ", ")
  }
}
