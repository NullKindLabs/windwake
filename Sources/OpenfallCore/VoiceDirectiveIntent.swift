import Foundation

// QuickBar integration hooks required in the next UI wave (QuickBar is intentionally unchanged
// in this wave):
//
// 1. Final transcripts: in `QuickBar.heard(_:)` while a task is active, run the utterance through
//    `VoiceDirectiveIntent.resolve(text, id: <stable utterance/pending ID>, source: .voice,
//    pathway: .finalTranscript, host: <isTaskActive/isPaused/isConfirming/isAsking/
//    isVisualConsentPending>)` before `BusyInstructionRouter` / `steerAgentWithSource`.
//    - `.local(.stop/.pause/.resume/.dismiss)` must call the local control directly
//      (`stopActiveTask`, `agent.pause`/`resume` via handler, `dismiss`) without creating a
//      `PendingBusyInstruction`, `activeRedirect`, or `Redirecting…` notice.
//    - `.hold` belongs in the editable draft/status message (never queued as a failed redirect);
//      `.blocked` shows its message without dispatching.
//    - `.appendClause`/`.correction` call the wired voice directive hook with the same stable ID.
//    - The `isAnswering` / `answerAgent` path stays ahead of this router so question answers are
//      never reinterpreted as directives; spoken approvals are rejected, never answered.
// 2. Stable clauses: in `QuickBar.applyStableClauses(_:)` classify safe clauses before
//    `safeClauseHandler` / `earlyDispatchSafeLocalAction`. Local commands execute once; incomplete,
//    ambiguous, approval, and pending-prompt clauses are not executed nor marked handled; early
//    local dispatch applies only to complete `.appendClause` local actions. Pass `clause.id`
//    unchanged so AppModel/AgentLoop dedup stays stable.
// 3. Final ID stability: reuse the originating stable clause ID (or a deduped utterance/pending ID)
//    for duplicate final deliveries instead of minting a new UUID; AppModel preserves whatever ID
//    it receives for `appendClause`, `correct`, and local-command dedup.
// 4. Pending prompts: call the resolver with live confirmation/question/visual-consent state so
//    `.hold(.confirmationPending/.questionPending/.visualConsentPending)` is surfaced without
//    superseding or resolving the prompt. Stop/pause/resume/dismiss stay local host actions.
// 5. Typed input remains untouched: keep routing typed busy input through the existing
//    `correct`/`steerAgentWithSource` path rather than classifying it as voice.

/// Local host controls that are always handled on this Mac and never sent to the model as a
/// steering directive.
public enum VoiceLocalCommand: String, Equatable, Sendable, CaseIterable {
  case stop
  case pause
  case resume
  case dismiss
}

/// Why a spoken instruction was held instead of executed.
public enum VoiceDirectiveHoldReason: Equatable, Sendable {
  /// Empty, filler-only, or a non-speech placeholder such as `[BLANK_AUDIO]`.
  case empty
  /// An unfinished phrase such as "and then search for".
  case incomplete
  /// A complete-looking but under-specified phrase such as "wait" or a dangling phrase.
  case ambiguous
  /// A spoken instruction arrived while an action confirmation is waiting.
  case confirmationPending
  /// A spoken instruction arrived while a non-visual question is waiting.
  case questionPending
  /// A spoken instruction arrived while a visual-consent prompt is waiting.
  case visualConsentPending

  /// User-facing explanation shown when the instruction is held.
  public var message: String {
    switch self {
    case .empty:
      return "Didn’t catch a request. Still listening."
    case .incomplete:
      return "Still listening — finish the instruction."
    case .ambiguous:
      return "Still listening — finish the instruction."
    case .confirmationPending:
      return "Use Allow once or Don’t allow above. Voice cannot replace a pending approval."
    case .questionPending:
      return "Answer the question above; voice will not replace a pending question."
    case .visualConsentPending:
      return "Visual sharing needs an explicit choice above. Voice cannot approve or bypass it."
    }
  }
}

/// Why a spoken directive was refused outright.
public enum VoiceDirectiveBlockReason: Equatable, Sendable {
  /// Spoken approval words never confirm actions or become steering text.
  case approval
  /// Line breaks, control characters, bidirectional formatting, or excessive length.
  case unsafeInput

  /// User-facing explanation shown when the directive is blocked.
  public var message: String {
    switch self {
    case .approval:
      return "Approve actions directly in Windwake; voice approval is not accepted."
    case .unsafeInput:
      return "Text input cannot contain line breaks, control characters, or bidirectional formatting."
    }
  }
}

/// What a spoken utterance means for an active session.
///
/// Only explicit replacement language (`"actually … instead"`, `"wait, no …"`, `"I meant …"`)
/// produces `.correction`. Complete additive/continuation phrasing (including plain follow-ups
/// and `"and then …"`) produces `.appendClause`, so appending never interrupts in-flight planning
/// or discards pending prompts. Local host controls are `.local`; incomplete/ambiguous speech is
/// held, and approvals are blocked.
public enum VoiceDirectiveIntent: Equatable, Sendable {
  /// A complete continuation to append without interrupting or discarding pending prompts.
  case appendClause
  /// An explicit replacement/correction that should interrupt and re-plan.
  case correction
  /// A local app/session control handled without calling the model.
  case local(VoiceLocalCommand)
  /// Incomplete, ambiguous, or waiting on a pending prompt; do not execute.
  case hold(VoiceDirectiveHoldReason)
  /// Approval or unsafe input; never execute.
  case blocked(VoiceDirectiveBlockReason)
}

/// Where a spoken directive entered the app. Stable clauses and final transcripts must classify
/// identically while preserving their own stable identifiers.
public enum VoiceDirectivePathway: String, Equatable, Sendable {
  /// A stabilized clause emitted while speech continues.
  case stableClause
  /// A finalized transcript emitted after the phrase ends.
  case finalTranscript
  /// Direct keyboard input; existing correction semantics are preserved without reclassification.
  case typed
}

/// Live session/UI state that gates spoken directives at the host boundary.
public struct VoiceDirectiveHostState: Equatable, Sendable {
  public var isTaskActive: Bool
  public var isPaused: Bool
  public var isConfirming: Bool
  public var isAsking: Bool
  public var isVisualConsentPending: Bool

  public init(
    isTaskActive: Bool = true,
    isPaused: Bool = false,
    isConfirming: Bool = false,
    isAsking: Bool = false,
    isVisualConsentPending: Bool = false
  ) {
    self.isTaskActive = isTaskActive
    self.isPaused = isPaused
    self.isConfirming = isConfirming
    self.isAsking = isAsking
    self.isVisualConsentPending = isVisualConsentPending
  }

  /// A running, unpaused task with no pending prompts.
  public static let active = VoiceDirectiveHostState()
  /// An idle host (no active task).
  public static let idle = VoiceDirectiveHostState(isTaskActive: false)
  /// Waiting for an explicit action confirmation.
  public static let confirming = VoiceDirectiveHostState(isConfirming: true)
  /// Waiting for an explicit non-visual question answer.
  public static let asking = VoiceDirectiveHostState(isAsking: true)
  /// Waiting for an explicit visual-consent choice.
  public static let visualConsent = VoiceDirectiveHostState(isVisualConsentPending: true)
}

/// A classified spoken directive with its preserved stable identifier and pathway.
public struct VoiceDirectiveDecision: Equatable, Sendable {
  /// Stable caller-owned identifier (stable clause ID or pending final instruction ID).
  public let id: UUID
  /// Trimmed original text, retained for display/review even when held or blocked.
  public let text: String
  public let source: AgentInputSource
  public let pathway: VoiceDirectivePathway
  public let intent: VoiceDirectiveIntent

  public init(
    id: UUID,
    text: String,
    source: AgentInputSource,
    pathway: VoiceDirectivePathway,
    intent: VoiceDirectiveIntent
  ) {
    self.id = id
    self.text = text
    self.source = source
    self.pathway = pathway
    self.intent = intent
  }

  /// Trimmed text to send to `appendClause`/`correct`, when the intent is executable.
  public var directiveText: String? {
    switch intent {
    case .appendClause, .correction:
      return text
    case .local, .hold, .blocked:
      return nil
    }
  }

  /// True for executable model directives (append or explicit correction).
  public var isModelDirective: Bool {
    switch intent {
    case .appendClause, .correction:
      return true
    case .local, .hold, .blocked:
      return false
    }
  }

  /// True when the host should execute a local command.
  public var localCommand: VoiceLocalCommand? {
    guard case .local(let command) = intent else { return nil }
    return command
  }

  /// Whether this decision must be held/blocked without changing session or prompt state.
  public var isHeld: Bool {
    switch intent {
    case .hold, .blocked:
      return true
    case .appendClause, .correction, .local:
      return false
    }
  }
}

extension VoiceDirectiveIntent {
  /// Maximum accepted directive length, matching the agent's default directive budget.
  public static let maxCharacters = 1_000

  /// Pure language-only classification of a spoken utterance. Safe for both the stable-clause and
  /// final-transcript pathways; callers apply host/prompt safety through `resolve(...)`.
  ///
  /// Quoted speech is treated as payload: markers such as "stop", "wait", "actually" or
  /// "instead" inside quotes never become commands or correction intent.
  public static func classify(_ text: String, isFinal: Bool = false) -> VoiceDirectiveIntent {
    if let unsafe = unsafeInputReason(text) {
      return .blocked(unsafe)
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .hold(.empty) }
    if SpeechClauseSafetyClassifier.isNonSpeechPlaceholder(trimmed) {
      return .hold(.empty)
    }

    // Spoken approvals are never steering text, whatever their punctuation/politeness.
    if isApprovalPhrase(trimmed) {
      return .blocked(.approval)
    }

    let unquoted = unquotedText(trimmed)
    let unquotedTrimmed = unquoted.trimmingCharacters(in: .whitespacesAndNewlines)
    let unquotedTokens = analysisTokens(unquotedTrimmed)
    guard !unquotedTokens.isEmpty else {
      // Entirely quoted or punctuation-only speech has no command outside the payload.
      return .hold(.ambiguous)
    }

    // Local controls win only on exact phrases (outside quoted payload).
    if let local = localCommand(in: unquotedTokens) {
      return .local(local)
    }

    let canonical = canonicalTokens(trimmed)
    if canonical.isEmpty || SpokenRequest.judge(trimmed) == .nothing {
      return .hold(.empty)
    }

    // Bare discourse markers ("wait", "no", "sorry", ...) are held rather than appended.
    if isAmbiguousStandalone(unquotedTokens) {
      return .hold(.ambiguous)
    }

    // Replacement markers are evaluated outside quoted speech so `"actually … instead"` as a
    // payload remains a plain continuation.
    switch replacementIntent(in: clauseWords(unquotedTrimmed)) {
    case .replacement:
      return .correction
    case .unresolved:
      return .hold(.incomplete)
    case .none:
      break
    }

    switch SpokenRequest.judge(trimmed) {
    case .nothing:
      return .hold(.empty)
    case .unfinished, .maybeUnfinished:
      return .hold(.incomplete)
    case .complete:
      return .appendClause
    }
  }

  /// Resolves a transcript into a host action while preserving typed behavior, stable IDs, local
  /// controls, and pending approval/question/visual-consent safety.
  ///
  /// Typed directives keep the pre-existing correction behavior and are never reclassified.
  public static func resolve(
    _ text: String,
    id: UUID = UUID(),
    source: AgentInputSource = .voice,
    pathway: VoiceDirectivePathway = .finalTranscript,
    host: VoiceDirectiveHostState = .active
  ) -> VoiceDirectiveDecision {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if source != .voice {
      return VoiceDirectiveDecision(
        id: id,
        text: trimmed,
        source: source,
        pathway: pathway,
        intent: .correction
      )
    }

    let intent = classify(text, isFinal: pathway == .finalTranscript)

    // Local host controls (stop/pause/resume/dismiss) stay local and never become model
    // directives, even while a prompt is pending. They cannot approve or answer anything.
    if case .local = intent {
      return VoiceDirectiveDecision(
        id: id, text: trimmed, source: source, pathway: pathway, intent: intent)
    }

    // Spoken approval is always refused, including during confirmations and visual consent.
    if case .blocked(.approval) = intent {
      return VoiceDirectiveDecision(
        id: id, text: trimmed, source: source, pathway: pathway, intent: intent)
    }

    // Preserve pending prompts: never auto-supersede an approval, question, or visual consent.
    if host.isConfirming || host.isVisualConsentPending || host.isAsking {
      let reason: VoiceDirectiveHoldReason
      if host.isConfirming {
        reason = .confirmationPending
      } else if host.isVisualConsentPending {
        reason = .visualConsentPending
      } else {
        reason = .questionPending
      }
      return VoiceDirectiveDecision(
        id: id, text: trimmed, source: source, pathway: pathway,
        intent: .hold(reason))
    }

    // "Wait", "hold on": the speaker wants the running task to hold still while they think. Only a
    // finished utterance counts; a partial "wait" may still become "wait for the page to load".
    if intent == .hold(.ambiguous), pathway == .finalTranscript, host.isTaskActive,
      !host.isPaused, asksToHold(trimmed)
    {
      return VoiceDirectiveDecision(
        id: id, text: trimmed, source: source, pathway: pathway, intent: .local(.pause))
    }

    return VoiceDirectiveDecision(
      id: id, text: trimmed, source: source, pathway: pathway, intent: intent)
  }

  // MARK: - Validation and phrase helpers

  private static let bidiControls: Set<UInt32> = [
    0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067,
    0x2068, 0x2069,
  ]

  private static func unsafeInputReason(_ text: String) -> VoiceDirectiveBlockReason? {
    guard text.count <= maxCharacters else { return .unsafeInput }
    for scalar in text.unicodeScalars {
      if CharacterSet.newlines.contains(scalar)
        || CharacterSet.controlCharacters.contains(scalar)
        || bidiControls.contains(scalar.value)
      {
        return .unsafeInput
      }
    }
    return nil
  }

  private static let approvalPhrases: Set<String> = [
    "yes", "yep", "yeah", "ok", "okay", "allow", "allow once", "approve",
    "approve and run once", "run remaining steps", "confirm", "send", "go ahead",
    "do it", "proceed",
  ]

  /// Approval words plus harmless particles that can surround them ("yes go ahead now").
  private static let approvalVocabulary: Set<String> = [
    "yes", "yep", "yeah", "ok", "okay", "allow", "once", "approve", "and", "run",
    "remaining", "steps", "confirm", "send", "go", "ahead", "do", "it", "proceed",
    "please", "now",
  ]

  private static let localStopPhrases: Set<String> = [
    "stop", "stop windwake", "stop wind wake", "stop openfall", "stop open fall",
    "windwake stop", "wind wake stop", "openfall stop", "open fall stop",
    "cancel", "cancel that", "never mind", "nevermind", "halt",
    "stop task", "stop the task", "stop the agent", "stop agent",
  ]

  private static let localPausePhrases: Set<String> = [
    "pause", "pause task", "pause the task", "pause agent", "pause the agent",
    "pause windwake", "windwake pause", "pause wind wake", "wind wake pause",
    "pause openfall", "openfall pause", "pause open fall", "open fall pause",
  ]

  private static let localResumePhrases: Set<String> = [
    "resume", "resume task", "resume the task", "resume agent", "resume the agent",
    "resume windwake", "windwake resume", "resume wind wake", "wind wake resume",
    "resume openfall", "openfall resume", "resume open fall", "open fall resume",
    "continue", "continue task", "continue the task", "keep going", "carry on", "go on",
  ]

  private static let localDismissPhrases: Set<String> = [
    "dismiss", "dismiss windwake", "windwake dismiss", "dismiss wind wake",
    "wind wake dismiss", "dismiss openfall", "openfall dismiss", "dismiss open fall",
    "open fall dismiss", "hide windwake", "hide wind wake", "hide openfall",
    "hide open fall", "hide bar", "close", "close it", "close yourself",
    "close windwake", "windwake close", "close wind wake", "wind wake close",
    "close openfall", "openfall close", "close open fall", "open fall close",
    "close bar", "close request bar", "go away", "goodbye", "bye", "bye bye",
    "that's all", "that is all", "i'm done", "we're done", "stop listening",
  ]

  private static let holdPhrases: Set<String> = [
    "wait", "wait wait", "wait up", "wait a moment", "wait a second", "wait a sec",
    "wait a minute", "hold on", "hold on a second", "hold on a sec", "hold on a minute", "hold",
    "one moment", "one second", "one sec", "just a moment", "just a second", "just a sec",
    "hang on", "hang on a second", "hang on a sec",
  ]

  private static let ambiguousStandalonePhrases: Set<String> = holdPhrases.union([
    "no", "nope", "nah", "sorry", "excuse me", "pardon",
  ])

  private static func asksToHold(_ text: String) -> Bool {
    phraseVariants(canonicalTokens(unquotedText(text)), stripLeadingFillers: true)
      .contains(where: holdPhrases.contains)
  }

  private static let leadingFillers: Set<String> = [
    "please", "okay", "ok", "hey", "um", "uh", "so", "well",
  ]

  private static let trailingParticles: Set<String> = ["please", "now", "it"]

  private static let correctionMarkerVocabulary: Set<String> = [
    "actually", "instead", "rather", "wait", "no", "nope", "nah", "sorry", "i",
    "mean", "meant", "scratch", "that", "forget", "correction", "make", "change",
    "it", "to", "let", "me", "of",
  ]

  private static func analysisTokens(_ text: String) -> [String] {
    let folded = text.lowercased()
      .replacingOccurrences(of: "’", with: "'")
      .replacingOccurrences(of: "‘", with: "'")
    return folded.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map { token -> String in
        var value = String(token)
        while value.first == "'" { value.removeFirst() }
        while value.last == "'" { value.removeLast() }
        return value
      }
      .filter { !$0.isEmpty }
  }

  private static func canonicalTokens(_ text: String) -> [String] {
    var tokens = analysisTokens(text)
    while tokens.first == "please" { tokens.removeFirst() }
    while tokens.last == "please" { tokens.removeLast() }
    return tokens
  }

  private static func phraseVariants(_ baseTokens: [String], stripLeadingFillers: Bool) -> [String] {
    var tokens = baseTokens
    if stripLeadingFillers {
      while let first = tokens.first, leadingFillers.contains(first), tokens.count > 1 {
        tokens.removeFirst()
      }
    }
    var variants = [tokens.joined(separator: " ")]
    var trimmed = tokens
    while let last = trimmed.last, trailingParticles.contains(last), trimmed.count > 1 {
      trimmed.removeLast()
      variants.append(trimmed.joined(separator: " "))
    }
    return variants
  }

  private static func isApprovalPhrase(_ text: String) -> Bool {
    let base = canonicalTokens(text)
    guard !base.isEmpty else { return false }
    let variants = phraseVariants(base, stripLeadingFillers: false)
    if variants.contains(where: approvalPhrases.contains) { return true }
    // Collapse approval-word compounds such as "yes go ahead now" or "okay do it".
    let hasApprovalAnchor = variants.contains { variant in
      let tokens = variant.split(separator: " ").map(String.init)
      return tokens.contains(where: approvalPhrases.contains)
    }
    guard hasApprovalAnchor else { return false }
    let withoutParticles = base.filter { !trailingParticles.contains($0) }
    return !withoutParticles.isEmpty
      && withoutParticles.allSatisfy(approvalVocabulary.contains)
  }

  private static func localCommand(in unquotedTokens: [String]) -> VoiceLocalCommand? {
    guard !unquotedTokens.isEmpty else { return nil }
    let base = canonicalTokens(unquotedTokens.joined(separator: " "))
    let variants = phraseVariants(base, stripLeadingFillers: true)
    if variants.contains(where: localStopPhrases.contains)
      || SpokenRequest.isStopCommand(unquotedTokens.joined(separator: " "))
    {
      return .stop
    }
    if variants.contains(where: localPausePhrases.contains) { return .pause }
    if variants.contains(where: localResumePhrases.contains) { return .resume }
    if variants.contains(where: localDismissPhrases.contains) { return .dismiss }
    return nil
  }

  private static func isAmbiguousStandalone(_ unquotedTokens: [String]) -> Bool {
    let variants = phraseVariants(
      canonicalTokens(unquotedTokens.joined(separator: " ")), stripLeadingFillers: true)
    return variants.contains(where: ambiguousStandalonePhrases.contains)
  }

  private enum ReplacementIntent {
    case none
    case replacement
    case unresolved
  }

  /// One spoken word, and whether punctuation or the start of the utterance comes before it.
  private struct ClauseWord {
    let text: String
    let isAfterBreak: Bool
  }

  /// `analysisTokens` with clause breaks kept. A hyphen inside a word is not a break.
  private static func clauseWords(_ text: String) -> [ClauseWord] {
    var words: [ClauseWord] = []
    var isAfterBreak = true
    for piece in text.split(whereSeparator: \.isWhitespace) {
      let tokens = analysisTokens(String(piece))
      guard !tokens.isEmpty else {
        // A lone dash.
        isAfterBreak = true
        continue
      }
      for (offset, token) in tokens.enumerated() {
        words.append(ClauseWord(text: token, isAfterBreak: offset == 0 && isAfterBreak))
      }
      isAfterBreak = piece.last.map { ".,;:!?…—–".contains($0) } ?? false
    }
    return words
  }

  /// Phrases that replace what was said before, when a clause starts with them. Longest first.
  private static let correctionOpeners: [[String]] = [
    ["let", "me", "change", "that", "to"],
    ["i", "mean", "to", "say"],
    ["sorry", "i", "meant"], ["sorry", "i", "mean"], ["change", "that", "to"],
    ["change", "it", "to"], ["i", "would", "rather"],
    ["wait", "no"], ["no", "wait"], ["wait", "actually"], ["i", "meant"], ["i", "mean"],
    ["scratch", "that"], ["forget", "that"], ["forget", "it"], ["make", "that"],
    ["never", "mind"], ["i'd", "rather"], ["instead", "of"], ["rather", "than"],
    ["wait"], ["correction"], ["actually"], ["instead"], ["rather"], ["sorry"],
    ["no"], ["nope"], ["nah"],
  ]

  /// Markers clear enough to count in the middle of a clause without punctuation:
  /// "search for Devansh no wait search for Rahul".
  private static let strongMarkers: [[String]] = [
    ["wait", "no"], ["no", "wait"], ["scratch", "that"], ["sorry", "i", "meant"], ["i", "meant"],
  ]

  /// Verbs whose object is a message or text. What follows is content, not control: "tell Sam to
  /// wait", "write that I actually finished".
  private static let dictationVerbs: Set<String> = [
    "tell", "say", "write", "type", "message", "text", "reply", "respond", "email", "mail",
    "send", "ask", "note", "post", "comment", "remind", "dictate",
  ]

  private static let additiveOpeners: Set<String> = ["also", "and", "then", "plus", "next"]

  private static let clauseFillers: Set<String> = leadingFillers.union(["oh", "hmm", "just"])

  /// "Make that text bold" edits what is on screen; "make that Notes" replaces the request.
  private static let editFollowers: Set<String> = [
    "text", "bold", "italic", "underlined", "bigger", "smaller", "larger", "shorter", "longer",
    "darker", "lighter", "font", "line", "paragraph", "sentence", "title", "heading", "column",
    "row", "cell", "image", "picture", "photo", "window", "list", "one", "public", "private",
    "full",
  ]

  private static let waitFollowers: Set<String> = [
    "for", "until", "till", "while", "a", "an", "the", "up", "second", "sec", "minute", "moment",
    "please", "one", "two", "three", "four", "five", "ten", "few", "another", "about",
  ]

  private static func isNegated(_ tokens: [String]) -> Bool {
    let count = tokens.first == "don't" ? 1 : tokens.starts(with: ["do", "not"]) ? 2 : 0
    guard count > 0, tokens.count > count else { return false }
    return !["forget", "worry", "stop", "mind", "know"].contains(tokens[count])
  }

  /// "Don't send that", "no, don't click it": something the running task must not do. Speech that
  /// forbids is reviewed like any risky speech, so the task has to hold still until then.
  public static func forbids(_ text: String) -> Bool {
    let lead = clauseFillers.union(["no", "wait", "please"])
    return isNegated(Array(analysisTokens(unquotedText(text)).drop(while: lead.contains)))
  }

  private static func matches(
    _ phrase: [String], in tokens: [String], at index: Int
  ) -> Bool {
    guard index >= 0, index + phrase.count <= tokens.count else { return false }
    return Array(tokens[index..<(index + phrase.count)]) == phrase
  }

  /// Whether the utterance replaces earlier instructions. A marker counts only where it can steer
  /// the task: at the start of a clause, or as a trailing "instead". Inside a clause the same words
  /// are usually content ("tell Sam to wait", "open the wait list"), and treating them as a
  /// correction would throw away instructions the user still wants.
  private static func replacementIntent(in words: [ClauseWord]) -> ReplacementIntent {
    let tokens = words.map(\.text)
    guard let last = tokens.last else { return .none }

    // Where the first clause really starts: "okay, and then actually …".
    var start = 0
    while start < tokens.count - 1, clauseFillers.contains(tokens[start]) { start += 1 }
    var isAdditive = false
    while start < tokens.count - 1, additiveOpeners.contains(tokens[start]) {
      isAdditive = true
      start += 1
    }

    /// The opener at `index`, unless its next word shows that it means something else.
    func opener(at index: Int) -> [String]? {
      guard let phrase = correctionOpeners.first(where: { matches($0, in: tokens, at: index) })
      else { return nil }
      let next = index + phrase.count < tokens.count ? tokens[index + phrase.count] : nil
      switch phrase {
      case ["wait"]:
        if let next, waitFollowers.contains(next) || next.allSatisfy(\.isNumber) { return nil }
      case ["make", "that"]:
        if let next, editFollowers.contains(next) { return nil }
      case ["no"]:
        if let next, ["problem", "worries", "rush", "need"].contains(next) { return nil }
        if index != start { return nil }
      case ["nope"], ["nah"], ["sorry"]:
        if index != start { return nil }
      default: break
      }
      return phrase
    }

    let dictation = tokens.firstIndex(where: dictationVerbs.contains)
    func isInDictation(_ index: Int) -> Bool { dictation.map { $0 < index } ?? false }

    var markerIndices = Set<Int>()
    var needsContentAfter: [Int] = []
    var isReplacement = false
    var index = 0
    while index < tokens.count {
      var isClauseStart = index == start || (words[index].isAfterBreak && index > start)
      if !isClauseStart, index > start {
        // "okay, um, actually": fillers and markers do not end the start of a clause.
        var before = index - 1
        while before > start, clauseFillers.contains(tokens[before]), !words[before].isAfterBreak {
          before -= 1
        }
        isClauseStart =
          markerIndices.contains(index - 1)
          || (clauseFillers.contains(tokens[before]) && words[before].isAfterBreak)
      }
      var found: [String]?
      if isClauseStart, let phrase = opener(at: index) {
        let end = index + phrase.count
        let isSetApart = end >= tokens.count || words[end].isAfterBreak
        // "Tell Sam I'm late, actually very late" is still the message.
        if !isInDictation(index) || isSetApart || strongMarkers.contains(phrase) { found = phrase }
      } else if !isInDictation(index) {
        found = strongMarkers.first { matches($0, in: tokens, at: index) }
          ?? [["instead", "of"], ["rather", "than"]].first { matches($0, in: tokens, at: index) }
      }
      guard let phrase = found else {
        index += 1
        continue
      }
      isReplacement = true
      for offset in 0..<phrase.count { markerIndices.insert(index + offset) }
      if phrase != ["instead"], phrase != ["rather"] {
        needsContentAfter.append(index + phrase.count)
      }
      index += phrase.count
    }

    if last == "instead" || last == "rather", !(isAdditive && dictation != nil) {
      isReplacement = true
      markerIndices.insert(tokens.count - 1)
    }

    // "Search for Rahul, actually" announces a change that has not been said yet.
    if tokens.count > 1, dictation == nil {
      let isWaiting =
        last == "wait" && !["and", "then", "to", "please", "just"].contains(tokens[tokens.count - 2])
      if last == "actually" || isWaiting || matches(["i", "mean"], in: tokens, at: tokens.count - 2) {
        return .unresolved
      }
    }

    // "Don't send that" contradicts what is running, so it must interrupt it.
    if !isAdditive, !isReplacement, isNegated(Array(tokens[start...])) { return .replacement }

    guard isReplacement else { return .none }
    func isContent(_ index: Int) -> Bool {
      !markerIndices.contains(index) && !correctionMarkerVocabulary.contains(tokens[index])
    }
    guard tokens.indices.contains(where: isContent) else { return .unresolved }
    for end in needsContentAfter where !(end..<tokens.count).contains(where: isContent) {
      return .unresolved
    }
    return .replacement
  }

  /// Replaces quoted spans (single, double, curly, backtick) with spaces so payload words can
  /// never trigger stop/correction/approval/ambiguous intent.
  static func unquotedText(_ text: String) -> String {
    let characters = Array(text)
    var result = ""
    result.reserveCapacity(characters.count)
    var inDouble = false
    var inSingle = false
    var inBacktick = false

    func isWord(_ character: Character?) -> Bool {
      guard let character else { return false }
      return character.isLetter || character.isNumber
    }

    var index = 0
    while index < characters.count {
      let character = characters[index]
      let previous = index > 0 ? characters[index - 1] : nil
      let next = index + 1 < characters.count ? characters[index + 1] : nil

      switch character {
      case "\"":
        inDouble.toggle()
        result.append(" ")
      case "“":
        if !inDouble { inDouble = true }
        result.append(" ")
      case "”":
        if inDouble { inDouble = false }
        result.append(" ")
      case "`":
        inBacktick.toggle()
        result.append(" ")
      case "'", "‘", "’":
        // Apostrophes inside words (don't, that's) are literal, not quote delimiters.
        if isWord(previous) && isWord(next) {
          if inDouble || inSingle || inBacktick {
            result.append(" ")
          } else {
            result.append(character)
          }
        } else if character == "‘" {
          if !inSingle { inSingle = true }
          result.append(" ")
        } else if character == "’" {
          if inSingle { inSingle = false }
          result.append(" ")
        } else {
          inSingle.toggle()
          result.append(" ")
        }
      default:
        if inDouble || inSingle || inBacktick {
          result.append(" ")
        } else {
          result.append(character)
        }
      }
      index += 1
    }
    return result
  }
}
