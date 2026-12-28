import Foundation

/// Production voice-routing helpers kept Foundation-only so offline UI checks compile and exercise
/// the same logic QuickBar uses at runtime (no mirrored test copies).
enum VoiceStableClausePolicy {
  enum Stage {
    case finalRequest
    case earlyPartial
  }

  static func shouldDefer(
    _ raw: String,
    stage: Stage,
    isTaskActive: Bool = false,
    hasPendingVoiceTurnOrSpelling: Bool,
    isSafeLocalContinuation: Bool = false
  ) -> Bool {
    switch stage {
    case .finalRequest:
      return false
    case .earlyPartial:
      // Speculative mid-speech clauses never steer an active task; the finalized buffered turn
      // routes once, after spoken-name/spelling reconciliation.
      if isTaskActive { return true }
      if hasPendingVoiceTurnOrSpelling { return true }
      // A bare continuation like "Notes"/"Safari" may follow an already-executed local app open
      // in the same utterance. It is still never allowed while a task or spelling turn is pending.
      if isSafeLocalContinuation { return false }
      return isLoneWordOrSpellingFragment(raw)
    }
  }

  static func isLoneWordOrSpellingFragment(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let words = trimmed.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map(String.init)
    guard !words.isEmpty else { return false }
    if words.count == 1 { return true }
    return words.allSatisfy { $0.count == 1 }
  }
}

/// Merges a finalized continuation fragment onto a turn whose spoken name is still waiting for
/// its spelled confirmation. Handles a continuation chunk that starts with a separator ("-A-N-S-H").
enum VoiceSpellingFragmentMerge {
  static func merge(previous: String, next: String) -> String {
    let prior = previous.trimmingCharacters(in: .whitespacesAndNewlines)
    var incoming = next.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prior.isEmpty else { return incoming }
    guard !incoming.isEmpty else { return prior }
    incoming = strippingLeadingContinuationSeparators(incoming)
    guard !incoming.isEmpty else { return prior }
    let priorWords = normalizedWords(prior)
    let incomingWords = normalizedWords(incoming)
    guard !priorWords.isEmpty, !incomingWords.isEmpty else { return prior + " " + incoming }
    if incomingWords.starts(with: priorWords) { return incoming }
    let limit = min(priorWords.count, incomingWords.count)
    var overlap = 0
    for count in stride(from: limit, through: 1, by: -1) {
      if Array(priorWords.suffix(count)) == Array(incomingWords.prefix(count)) {
        if count >= 2 || (incomingWords.first?.count ?? 0) >= 4 {
          overlap = count
          break
        }
      }
    }
    guard overlap > 0 else { return prior + " " + incoming }
    var tail = dropLeadingWords(overlap, from: incoming)
    tail = strippingLeadingContinuationSeparators(tail)
    return tail.isEmpty ? prior : prior + " " + tail
  }

  static func strippingLeadingContinuationSeparators(_ text: String) -> String {
    var value = text
    while let first = value.first,
      first.isWhitespace || first == "-" || first == "–" || first == "—" || first == ","
    {
      value.removeFirst()
    }
    return value
  }

  private static func normalizedWords(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map(String.init)
  }

  private static func dropLeadingWords(_ count: Int, from text: String) -> String {
    guard count > 0 else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var remaining = count
    var index = text.startIndex
    var inWord = false
    while index < text.endIndex && remaining > 0 {
      let ch = text[index]
      let isWordChar = ch.isLetter || ch.isNumber || ch == "'" || ch == "’"
      if isWordChar {
        if !inWord { inWord = true }
      } else if inWord {
        inWord = false
        remaining -= 1
      }
      index = text.index(after: index)
    }
    if inWord && remaining == 1 { return "" }
    while index < text.endIndex && (text[index].isWhitespace || ",;".contains(text[index])) {
      index = text.index(after: index)
    }
    return String(text[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// True when submitting a draft should preserve its spoken origin (voice directive append/review
/// path) instead of being reclassified as typed correction input.
enum VoiceSubmissionOrigin {
  static func isSpoken(wasSpoken: Bool, voiceDraftText: String?) -> Bool {
    wasSpoken || voiceDraftText != nil
  }
}

/// One safe local action extracted from a spoken clause.
struct VoiceLocalActionStep: Equatable, Sendable {
  /// Phrase to route and execute locally (for example "Open Calculator" or "open Notes").
  let actionText: String
  /// Original clause slice represented by this step, used for final-transcript dedup.
  let sourceText: String
}

/// Local actions that can run immediately without an AI task or screen capture, plus any remaining
/// intent that must stay for the final transcript/agent path.
struct VoiceLocalActionPlan: Equatable, Sendable {
  let steps: [VoiceLocalActionStep]
  let remainingText: String?
  let executedPrefixText: String

  var isComplete: Bool { remainingText == nil || remainingText?.isEmpty == true }
  var isEmpty: Bool { steps.isEmpty }
}

/// Splits spoken clauses into ordered local action steps while preserving the unresolved tail.
/// Foundation-only so offline UI checks exercise the same production planner QuickBar calls.
enum VoiceLocalActionPlanner {
  private struct Segment {
    let text: String
    let range: Range<String.Index>
  }

  private static let sequencePattern =
    #"(?i)(?:(?:\s*[,;]\s*|\s+)(?:and\s+)?then\b(?:\s*,?\s*)?)|(?:\s*[,;]\s*)|(?:\s*[.!?]+(?:\s+|$))|(?:\s+and\s+(?=(?:open|launch|start|search|google|go\s+to)\b))"#
  private static let andPattern = #"(?i)\s+and\s+"#

  /// Plans local action steps from a complete, explicitly safe clause. `localKey` must return a
  /// stable non-empty key only for safe local routes (never `.agent`); `isSafeComplete` gates each
  /// candidate action phrase.
  static func plan(
    _ raw: String,
    allowsBareContinuation: Bool = false,
    isSafeComplete: (String) -> Bool,
    localKey: (String) -> String?
  ) -> VoiceLocalActionPlan? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 1_000,
      !containsCorrectionOrRetractionMarker(trimmed),
      isSafeComplete(trimmed)
    else { return nil }

    if let key = localKey(trimmed), !key.isEmpty {
      return VoiceLocalActionPlan(
        steps: [VoiceLocalActionStep(actionText: trimmed, sourceText: trimmed)],
        remainingText: nil,
        executedPrefixText: trimmed
      )
    }

    let afterLeadingConnector = strippingLeadingConnectors(trimmed)
    if afterLeadingConnector != trimmed, !afterLeadingConnector.isEmpty {
      if let plan = plan(
        afterLeadingConnector,
        allowsBareContinuation: true,
        isSafeComplete: isSafeComplete,
        localKey: localKey
      ) {
        return plan
      }
    }

    if allowsBareContinuation, trimmed.count <= 80,
      isSafeComplete("open \(trimmed)"),
      let key = localKey("open \(trimmed)"), !key.isEmpty
    {
      return VoiceLocalActionPlan(
        steps: [VoiceLocalActionStep(actionText: "open \(trimmed)", sourceText: trimmed)],
        remainingText: nil,
        executedPrefixText: trimmed
      )
    }

    var segments = splitSegments(trimmed)
    if segments.count == 1 {
      let andSegments = splitSegments(trimmed, pattern: andPattern)
      if andSegments.count > 1,
        andSegments.enumerated().allSatisfy({ index, segment in
          actionText(
            for: segment.text,
            index: index,
            allowsBareContinuation: allowsBareContinuation,
            isSafeComplete: isSafeComplete,
            localKey: localKey
          ) != nil
        })
      {
        segments = andSegments
      }
    }
    guard segments.count > 1 else { return nil }
    return buildPlan(
      trimmed: trimmed,
      segments: segments,
      allowsBareContinuation: allowsBareContinuation,
      isSafeComplete: isSafeComplete,
      localKey: localKey
    )
  }

  /// Correction/retraction markers must never execute a local prefix, even when the replacement
  /// itself names an app (for example "Open Safari, actually open Notes").
  static func containsCorrectionOrRetractionMarker(_ text: String) -> Bool {
    let folded = text.lowercased().replacingOccurrences(of: "’", with: "'")
    let words = folded.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    guard !words.isEmpty else { return false }
    let joined = " " + words.joined(separator: " ") + " "
    let phrases = [
      " actually ", " instead ", " rather ", " wait no ", " no wait ", " i mean ",
      " i meant ", " scratch that ", " forget that ", " forget it ", " never mind ",
      " nevermind ", " correction ", " make that ", " change that to ", " change it to ",
      " let me change that to ",
    ]
    return phrases.contains { joined.contains($0) }
  }

  static func strippingLeadingConnectors(_ text: String) -> String {
    let pattern = #"(?i)^(?:[\s,;:.!?]*(?:and|then|also|so|plus)\b[\s,;:.!?]*)+"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
      return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let ns = trimmed as NSString
    let full = NSRange(location: 0, length: ns.length)
    guard let match = regex.firstMatch(in: trimmed, range: full),
      let range = Range(match.range, in: trimmed)
    else { return trimmed }
    let stripped = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    return stripped.isEmpty ? trimmed : String(stripped)
  }

  private static func actionText(
    for raw: String,
    index: Int,
    allowsBareContinuation: Bool,
    isSafeComplete: (String) -> Bool,
    localKey: (String) -> String?
  ) -> String? {
    let candidate = strippingLeadingConnectors(raw)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty, candidate.count <= 500 else { return nil }
    if isSafeComplete(candidate), let key = localKey(candidate), !key.isEmpty {
      return candidate
    }
    if (allowsBareContinuation || index > 0), candidate.count <= 80 {
      let opened = "open \(candidate)"
      if isSafeComplete(opened), let key = localKey(opened), !key.isEmpty {
        return opened
      }
    }
    return nil
  }

  private static func buildPlan(
    trimmed: String,
    segments: [Segment],
    allowsBareContinuation: Bool,
    isSafeComplete: (String) -> Bool,
    localKey: (String) -> String?
  ) -> VoiceLocalActionPlan? {
    var steps: [VoiceLocalActionStep] = []
    var lastExecutedEnd: String.Index?
    for (index, segment) in segments.enumerated() {
      let piece = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !piece.isEmpty else { continue }
      if let action = actionText(
        for: piece, index: index, allowsBareContinuation: allowsBareContinuation,
        isSafeComplete: isSafeComplete, localKey: localKey)
      {
        let source = strippingLeadingConnectors(piece)
        steps.append(VoiceLocalActionStep(actionText: action, sourceText: source))
        lastExecutedEnd = segment.range.upperBound
        continue
      }
      guard !steps.isEmpty else { return nil }
      let remaining = String(trimmed[segment.range.lowerBound...])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let prefixEnd = lastExecutedEnd ?? trimmed.startIndex
      let executed = String(trimmed[..<prefixEnd])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return VoiceLocalActionPlan(
        steps: steps,
        remainingText: remaining.isEmpty ? nil : remaining,
        executedPrefixText: executed.isEmpty
          ? steps.map(\.sourceText).joined(separator: " ") : executed
      )
    }
    guard !steps.isEmpty else { return nil }
    let prefixEnd = lastExecutedEnd ?? trimmed.endIndex
    let executed = String(trimmed[..<prefixEnd])
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return VoiceLocalActionPlan(
      steps: steps,
      remainingText: nil,
      executedPrefixText: executed.isEmpty
        ? steps.map(\.sourceText).joined(separator: " ") : executed
    )
  }

  private static func splitSegments(_ text: String, pattern: String? = nil) -> [Segment] {
    let usedPattern = pattern ?? sequencePattern
    guard let regex = try? NSRegularExpression(pattern: usedPattern) else {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty
        ? []
        : [Segment(text: trimmed, range: text.startIndex..<text.endIndex)]
    }
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var segments: [Segment] = []
    var cursor = text.startIndex
    for match in matches {
      guard let matchRange = Range(match.range, in: text), matchRange.lowerBound >= cursor else {
        continue
      }
      if cursor < matchRange.lowerBound {
        let piece = String(text[cursor..<matchRange.lowerBound])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty {
          segments.append(Segment(text: piece, range: cursor..<matchRange.lowerBound))
        }
      }
      cursor = matchRange.upperBound
    }
    if cursor < text.endIndex {
      let piece = String(text[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
      if !piece.isEmpty {
        segments.append(Segment(text: piece, range: cursor..<text.endIndex))
      }
    }
    return segments
  }
}

/// Bounded countdown policy: complete safe local turns start immediately, and lingering active
/// speech/transcription can never hold a request open indefinitely.
enum VoiceCountdownPolicy {
  static let maxActiveSpeechWaitMs = 1_200
  static let activeSpeechPollMs = 15

  static func shouldBypassCountdown(
    isComplete: Bool,
    isSafeLocalTurn: Bool,
    isPatient: Bool
  ) -> Bool {
    _ = isPatient
    return isComplete && isSafeLocalTurn
  }

  static func shouldKeepWaitingForSpeech(
    elapsedMs: Int,
    maxWaitMs: Int = maxActiveSpeechWaitMs
  ) -> Bool {
    guard maxWaitMs > 0 else { return false }
    return elapsedMs >= 0 && elapsedMs < maxWaitMs
  }

  static func boundedWaitMs(
    _ elapsedMs: Int,
    maxWaitMs: Int = maxActiveSpeechWaitMs
  ) -> Int {
    let limit = max(0, maxWaitMs)
    return max(0, min(max(0, elapsedMs), limit))
  }
}

/// Shared transcript alignment for already-handled stable clauses across final dedup.
enum VoiceTranscriptDedup {
  static func normalizedWords(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map(String.init)
  }

  static func droppingLeadingWords(_ count: Int, from text: String) -> String {
    guard count > 0 else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var remaining = count
    var index = text.startIndex
    var inWord = false
    while index < text.endIndex && remaining > 0 {
      let ch = text[index]
      let isWord = ch.isLetter || ch.isNumber || ch == "'" || ch == "’"
      if isWord {
        if !inWord { inWord = true }
      } else if inWord {
        inWord = false
        remaining -= 1
      }
      index = text.index(after: index)
    }
    if inWord && remaining == 1 { return "" }
    while index < text.endIndex && (text[index].isWhitespace || ",;:.!?".contains(text[index])) {
      index = text.index(after: index)
    }
    return String(text[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func strippingLeadingContinuationConnectors(_ text: String) -> String {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"(?i)^(?:[\s,;:.!?]*(?:and|then|also|so|plus)\b[\s,;:.!?]*)+"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
    let ns = value as NSString
    let fullRange = NSRange(location: 0, length: ns.length)
    if let match = regex.firstMatch(in: value, range: fullRange),
      let swiftRange = Range(match.range, in: value)
    {
      let stripped = value[swiftRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
      if !stripped.isEmpty { value = String(stripped) }
    }
    return value
  }

  /// Removes each already-executed clause from the front of the final transcript, allowing
  /// continuation connectors ("then", "and", commas) between handled clauses. Returns nil when
  /// the final text no longer starts with the handled prefix, which is safer to review.
  static func stripHandledClausePrefix(_ text: String, handled: [String]) -> String? {
    var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for clause in handled {
      let normalizedClause = strippingLeadingContinuationConnectors(clause)
      let clauseWords = normalizedWords(normalizedClause)
      guard !clauseWords.isEmpty else { continue }
      remaining = strippingLeadingContinuationConnectors(remaining)
      let words = normalizedWords(remaining)
      guard words.count >= clauseWords.count,
        Array(words.prefix(clauseWords.count)) == clauseWords
      else { return nil }
      remaining = droppingLeadingWords(clauseWords.count, from: remaining)
      remaining = strippingLeadingContinuationConnectors(remaining)
    }
    return remaining.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func remainingTextAfterHandledClauses(
    _ text: String,
    fallbackTail: String,
    handled: [String]
  ) -> String? {
    if let stripped = stripHandledClausePrefix(text, handled: handled) {
      return stripped
    }
    let tail = fallbackTail.trimmingCharacters(in: .whitespacesAndNewlines)
    return tail.isEmpty ? nil : tail
  }
}
