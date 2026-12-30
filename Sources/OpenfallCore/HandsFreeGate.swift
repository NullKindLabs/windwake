import Foundation
import NaturalLanguage

/// Decides whether a hands-free phrase after the first request belongs to the user and sounds like
/// a request addressed to a computer. Learns the user's loudness slowly from accepted phrases so a
/// quieter person nearby does not trigger actions, while the user leaning back still works.
public struct HandsFreeGate: Sendable {
  public enum Context: Equatable, Sendable {
    /// First phrase after opening the bar: never filtered by loudness or grammar.
    case firstAfterOpening
    /// Subsequent phrase while hands-free stays on.
    case followUp
    /// Answer to a question the app asked.
    case answeringQuestion
    /// Redirect or correction of a running task.
    case runningTask
  }

  public enum Decision: Equatable, Sendable {
    case accept
    /// Clearly quieter than the learned speaker (about 10 dB or more).
    case dropQuiet
    /// Loud enough, but does not sound like a command or question for a computer.
    case holdAsChatter
  }

  /// Phrases this many decibels quieter than the learned speaker are dropped.
  public static let quietMarginDB: Float = 10

  public private(set) var speakerDB: Float?
  public private(set) var acceptedCount = 0

  public init(speakerDB: Float? = nil) {
    self.speakerDB = speakerDB
  }

  /// Updates the learned speaker loudness from an accepted phrase.
  /// Adapts slowly so a single unusually loud or soft phrase does not swing the baseline.
  public mutating func accept(loudnessDB: Float) {
    guard loudnessDB.isFinite, loudnessDB > -70 else { return }
    acceptedCount += 1
    guard let current = speakerDB else {
      speakerDB = loudnessDB
      return
    }
    let clamped = max(current - Self.quietMarginDB, min(current + 12, loudnessDB))
    // Slightly faster downward adaptation lets gradual leaning back follow comfortably.
    let rate: Float = clamped < current ? 0.25 : 0.2
    speakerDB = current + (clamped - current) * rate
  }

  public func isQuietComparedToSpeaker(_ loudnessDB: Float) -> Bool {
    guard let speakerDB, loudnessDB.isFinite, loudnessDB > -89 else { return false }
    return loudnessDB < speakerDB - Self.quietMarginDB
  }

  /// Pure decision for a finalized hands-free phrase.
  /// Stop commands always pass from anyone at any loudness. First phrase, question answers, and
  /// running-task corrections are never filtered. Non-English text skips the English grammar check.
  public func decide(
    _ text: String,
    loudnessDB: Float,
    context: Context,
    language: String = "auto",
    isKnownCommand: Bool = false
  ) -> Decision {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .dropQuiet }
    // Stop and take-back commands always work at once, from anyone, at any loudness.
    if SpokenRequest.isStopCommand(trimmed) || SpokenRequest.isTakenBack(trimmed)
      || SpokenRequest.closesBar(trimmed)
    {
      return .accept
    }
    switch context {
    case .firstAfterOpening, .answeringQuestion, .runningTask:
      return .accept
    case .followUp:
      break
    }
    // Addressed explicitly by wake phrase.
    if WakePhrase.command(in: trimmed) != nil {
      return isQuietComparedToSpeaker(loudnessDB) ? .dropQuiet : .accept
    }
    if isQuietComparedToSpeaker(loudnessDB) {
      return .dropQuiet
    }
    if isKnownCommand {
      return .accept
    }
    guard Self.shouldFilterGrammar(language: language, text: trimmed) else {
      return .accept
    }
    return Self.looksLikeRequest(trimmed) ? .accept : .holdAsChatter
  }

  /// Filters by English grammar only when English is confidently detected (explicit `en*` code or
  /// `NLLanguageRecognizer` top hypothesis `.english` with confidence >= 0.70). Spanish, French,
  /// German, romanised Hindi, and other languages bypass the English grammar filter.
  public static func shouldFilterGrammar(language: String, text: String) -> Bool {
    let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !code.isEmpty, code != "auto" {
      return code.hasPrefix("en")
    }
    // Non-Latin scripts are never English.
    if text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) && $0.value > 0x024F }) {
      return false
    }
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
    let english = hypotheses[.english] ?? 0
    guard let top = hypotheses.max(by: { $0.value < $1.value }) else { return false }
    return top.key == .english && english >= 0.70
  }

  /// General English grammar check for commands and questions addressed to a computer.
  public static func looksLikeRequest(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let hasQuestionMark = trimmed.hasSuffix("?")
    var tokens = trimmed.lowercased()
      .replacingOccurrences(of: "’", with: "'")
      .replacingOccurrences(of: "‘", with: "'")
      .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map(String.init)
    guard !tokens.isEmpty else { return false }

    // Strip leading discourse fillers, preserving "please" as an explicit request cue.
    var sawPlease = tokens.last == "please"
    let discourse: Set<String> = [
      "hey", "hi", "hello", "ok", "okay", "well", "so", "now", "just", "also", "then",
      "and", "um", "uh", "ah", "oh", "actually", "first", "next", "alright", "right",
    ]
    while let first = tokens.first {
      if first == "please" || first == "kindly" {
        sawPlease = true
        tokens.removeFirst()
      } else if discourse.contains(first) {
        tokens.removeFirst()
      } else {
        break
      }
    }
    while let last = tokens.last, last == "please" || last == "kindly" {
      sawPlease = true
      tokens.removeLast()
    }
    guard let first = tokens.first else { return false }

    // Single-word greetings/acknowledgements are not requests.
    if tokens.count == 1 {
      return sawPlease || imperativeVerbs.contains(first) || controlWords.contains(first)
    }

    // 1. Explicit polite request frames ("Please …", "Could you …", "I want to …").
    if sawPlease {
      return !declarativeSubjects.contains(first)
    }
    if isPoliteRequestFrame(tokens) {
      return true
    }

    // 2. Social/conversational expressions that start like verbs or questions.
    if isSocialChatter(tokens) {
      return false
    }

    // 3. Interrogative grammar: wh-questions and auxiliary-subject inversion.
    if isQuestion(tokens, hasQuestionMark: hasQuestionMark) {
      return true
    }

    // 4. Declarative clauses starting with a subject pronoun or determiner+noun ("We should…",
    //    "I think…", "The team…", "My laptop…") are statements, not commands.
    if isDeclarativeSubjectStart(tokens) {
      return false
    }

    // 5. Imperative grammar: base-form verb at the start of the clause.
    if imperativeVerbs.contains(first) {
      return true
    }
    if isBaseFormVerbStart(tokens) {
      return true
    }

    return false
  }

  private static let controlWords: Set<String> = [
    "undo", "redo", "mute", "unmute", "pause", "resume", "play", "skip", "next", "previous",
    "back", "forward", "reload", "refresh", "scroll", "zoom", "copy", "paste", "cut", "save",
    "print", "close", "quit", "stop", "cancel", "dismiss", "sleep", "lock", "done", "retry",
  ]

  private static let declarativeSubjects: Set<String> = [
    "i", "i'm", "im", "i've", "ive", "i'll", "ill", "i'd", "id",
    "we", "we're", "we've", "we'll", "we'd",
    "you", "you're", "you've", "you'll", "you'd",
    "he", "he's", "he'll", "he'd",
    "she", "she's", "she'll", "she'd",
    "they", "they're", "they've", "they'll", "they'd",
    "it", "it's", "its", "it'll", "it'd",
    "that", "that's", "thats", "those", "these", "there", "there's",
    "everyone", "everybody", "someone", "somebody", "anyone", "anybody", "nobody", "people",
    "my", "our", "his", "her", "their", "your",
    "probably", "maybe", "perhaps", "honestly", "basically", "actually", "literally", "really",
    "yeah", "yep", "nope", "yes", "no", "sure", "fine", "good", "great", "nice", "cool",
    "sounds", "looks", "seems", "thanks", "thank", "sorry", "congrats", "hello", "goodbye", "bye",
    "morning", "afternoon", "evening", "tonight", "today", "tomorrow", "yesterday",
  ]

  private static let determiners: Set<String> = ["the", "a", "an", "this", "that", "these", "those", "each", "every", "some", "most", "all"]

  private static let finiteAuxiliaries: Set<String> = [
    "is", "are", "was", "were", "am", "be", "been",
    "has", "have", "had",
    "do", "does", "did",
    "will", "would", "shall", "should", "can", "could", "may", "might", "must",
    "isn't", "aren't", "wasn't", "weren't", "hasn't", "haven't", "hadn't",
    "don't", "doesn't", "didn't", "won't", "wouldn't", "shouldn't", "couldn't", "can't", "cant",
  ]

  private static let whStarters: Set<String> = [
    "what", "what's", "whats", "who", "who's", "whos", "where", "where's", "when", "when's",
    "why", "why's", "how", "how's", "which", "whose", "whom",
  ]

  private static let auxQuestionStarters: Set<String> = [
    "is", "are", "was", "were", "do", "does", "did", "can", "could", "will", "would",
    "should", "shall", "have", "has", "may", "might",
  ]

  private static let questionSubjects: Set<String> = [
    "i", "you", "it", "this", "that", "there", "he", "she", "we", "they", "the", "a", "an", "my",
    "our", "any", "swift", "mac", "macos",
  ]

  /// Verbs that commonly begin imperative computer commands in English.
  /// Kept general across desktop/web/assistant actions (no app names or specific phrases).
  private static let imperativeVerbs: Set<String> = [
    "open", "close", "quit", "launch", "start", "stop", "run", "execute",
    "go", "navigate", "visit", "head", "jump", "switch", "focus", "bring", "pull",
    "search", "google", "look", "find", "locate", "browse", "fetch", "lookup",
    "show", "display", "hide", "tell", "say", "ask", "explain", "describe", "define", "answer",
    "translate", "summarize", "summarise", "compare", "list", "count", "calculate", "compute",
    "convert", "estimate", "read", "write", "draft", "compose", "rewrite", "edit", "fix", "format",
    "type", "enter", "click", "press", "tap", "hit", "scroll", "swipe", "drag", "drop", "select",
    "copy", "paste", "cut", "undo", "redo", "save", "export", "import", "download", "upload",
    "print", "share", "send", "reply", "forward", "call", "email", "message", "text", "mail",
    "book", "buy", "order", "pay", "cancel", "delete", "remove", "erase", "archive", "trash",
    "move", "rename", "duplicate", "create", "make", "build", "add", "append", "insert", "put",
    "turn", "set", "toggle", "change", "adjust", "increase", "decrease", "raise", "lower",
    "mute", "unmute", "pause", "resume", "play", "skip", "rewind", "reload", "refresh",
    "zoom", "minimize", "minimise", "maximize", "maximise", "resize", "snap", "tile", "center",
    "keep", "remember", "remind", "note", "record", "watch", "monitor", "track",
    "check", "verify", "confirm", "test", "debug", "install", "update", "upgrade", "uninstall",
    "clear", "reset", "empty", "clean", "sort", "filter", "group", "organize", "organise",
    "schedule", "plan", "pick", "choose", "dismiss", "allow", "approve", "deny", "reject",
    "continue", "repeat", "retry", "lock", "unlock", "sleep", "wake", "exit", "finish",
    "help", "give", "take", "get", "solve",
  ]

  private static func isPoliteRequestFrame(_ tokens: [String]) -> Bool {
    let prefix2 = tokens.prefix(2).joined(separator: " ")
    let prefix3 = tokens.prefix(3).joined(separator: " ")
    let prefix4 = tokens.prefix(4).joined(separator: " ")
    if ["i want", "i need", "i'd like", "id like"].contains(prefix2) {
      if ["i want to", "i need to", "i'd like to", "id like to"].contains(prefix3) {
        return tokens.count > 3 && isActionContinuation(tokens[3])
      }
      if ["i want you to", "i need you to", "i'd like you to", "id like you to"].contains(prefix4) {
        return tokens.count > 4
      }
    }
    if prefix3 == "i would like" && tokens.count > 4 && tokens[3] == "to" {
      return isActionContinuation(tokens[4])
    }
    if prefix4 == "i would like you" && tokens.count > 5 && tokens[4] == "to" {
      return true
    }
    if prefix2 == "help me" && tokens.count > 2 {
      return true
    }
    if ["let's", "lets"].contains(tokens[0]) && tokens.count > 1 {
      return imperativeVerbs.contains(tokens[1])
    }
    if prefix2 == "remind me" && tokens.count > 2 {
      return true
    }
    return false
  }

  private static func isActionContinuation(_ word: String) -> Bool {
    imperativeVerbs.contains(word) || !["talk", "go", "leave", "eat", "grab", "sleep", "think"].contains(word)
  }

  private static func isSocialChatter(_ tokens: [String]) -> Bool {
    let prefix2 = tokens.prefix(2).joined(separator: " ")
    let socialStarts: Set<String> = [
      "good morning", "good afternoon", "good evening", "good night",
      "have a", "take care", "see you", "sounds good", "sounds great", "looks good", "looks great",
      "nice work", "great job", "no worries", "no problem", "sure thing", "of course",
      "never mind", "my bad", "excuse me", "come in", "come on", "go home", "hold on",
      "wait a", "i agree", "me too", "same here", "thank you", "thanks for",
    ]
    if socialStarts.contains(prefix2) { return true }
    // Casual personal questions directed at another human rather than a computer.
    let joined = tokens.joined(separator: " ")
    if tokens[0] == "how", ["was", "is", "are"].contains(tokens.dropFirst().first ?? ""),
      joined.contains(" your ") || joined.contains(" you ")
    {
      return true
    }
    if ["do", "did", "are", "were", "will", "would"].contains(tokens[0]),
      tokens.dropFirst().first == "you",
      tokens.count >= 3,
      ["want", "like", "know", "see", "hear", "watch", "eat", "get", "think", "feel", "coming", "going", "ready"].contains(tokens[2])
    {
      return true
    }
    return false
  }

  private static func isQuestion(_ tokens: [String], hasQuestionMark: Bool) -> Bool {
    let first = tokens[0]
    let second = tokens.count > 1 ? tokens[1] : ""
    // Modal request addressed to the assistant ("can/could/would/will you <verb>").
    if ["can", "could", "would", "will"].contains(first), second == "you", tokens.count >= 3 {
      return true
    }
    // "Can we / should we / shall we" is typically discussion between people in the room.
    if ["can", "could", "should", "shall", "will", "would"].contains(first), second == "we" {
      return false
    }
    // Wh-questions ("what time is it", "who won", "how tall is ...").
    if whStarters.contains(first) {
      // Exclamatory chatter ("what a great day", "how nice").
      if first == "what", ["a", "an"].contains(second), !hasQuestionMark { return false }
      if first == "how", tokens.count <= 3, !hasQuestionMark,
        !["old", "tall", "big", "far", "long", "many", "much", "do", "does", "did", "is", "are", "can"].contains(second)
      {
        return false
      }
      return true
    }
    // Auxiliary-subject inversion ("is tomorrow a holiday", "does Swift support actors").
    if auxQuestionStarters.contains(first), questionSubjects.contains(second) || hasQuestionMark {
      // "Do not ..." is a negative imperative, still a command.
      if first == "do" && (second == "not" || second == "n't") { return true }
      // "Have a ..." was already rejected as social chatter; "have to" is colloquial statement.
      if first == "have" && second == "to" { return false }
      // Require either a question mark or a clear auxiliary+subject question structure.
      if hasQuestionMark || ["is", "are", "was", "were", "does", "did", "should"].contains(first) {
        return true
      }
      if first == "do", ["i", "we", "they", "you"].contains(second) { return true }
      if ["can", "could", "will", "would"].contains(first), ["i", "this", "it", "that"].contains(second) {
        return true
      }
    }
    return hasQuestionMark && tokens.count >= 3 && !declarativeSubjects.contains(first)
  }

  private static func isDeclarativeSubjectStart(_ tokens: [String]) -> Bool {
    let first = tokens[0]
    if declarativeSubjects.contains(first) { return true }
    // "<determiner> <noun> ..." e.g. "The server went down", "A meeting is scheduled".
    if determiners.contains(first) { return true }
    // Negative imperative ("Don't open …") is a command; bare finite auxiliary isn't.
    if first == "don't" || first == "dont" { return false }
    if finiteAuxiliaries.contains(first) { return true }
    // Subject noun/proper noun followed immediately by an auxiliary ("Alice is ...", "Mark said ...").
    if tokens.count >= 2 && finiteAuxiliaries.contains(tokens[1]) {
      return !imperativeVerbs.contains(first)
    }
    return false
  }

  /// Uses macOS `NLTagger` to recognize base-form imperative verbs not listed in `imperativeVerbs`,
  /// while rejecting past-tense, progressive, and 3rd-person-singular verb forms.
  private static func isBaseFormVerbStart(_ tokens: [String]) -> Bool {
    let first = tokens[0]
    // Reject obvious non-imperative inflections (-ed, -ing, -s excluding short/base words).
    if first.count > 3, first.hasSuffix("ed") || first.hasSuffix("ing") { return false }
    let sample = tokens.prefix(4).joined(separator: " ")
    let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
    tagger.string = sample
    tagger.setLanguage(.english, range: sample.startIndex..<sample.endIndex)
    guard let firstRange = sample.range(of: first) else { return false }
    let (tag, _) = tagger.tag(at: firstRange.lowerBound, unit: .word, scheme: .lexicalClass)
    guard tag == .verb else { return false }
    let (lemma, _) = tagger.tag(at: firstRange.lowerBound, unit: .word, scheme: .lemma)
    if let lemma, lemma.rawValue.lowercased() != first { return false }
    // Reject a bare pronoun immediately before a verb only handled above; here `first` is the verb.
    return true
  }
}
