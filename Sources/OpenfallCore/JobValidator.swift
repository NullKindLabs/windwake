import Foundation
import NaturalLanguage

/// Injectable date detector so validator tests never depend on the system wall clock.
public typealias JobDateDetector = @Sendable (String, Date, TimeZone) -> (date: Date, hasTime: Bool, matchedText: String)?

/// Validates meaning, provenance, leftover words, conditions, dates, and safety.
/// Repairs individual unacceptable tools/lookups to `.screen` instead of discarding the whole plan.
public enum JobPlanValidator {
  private static let actionVerbs: Set<String> = [
    "buy", "pay", "purchase", "order", "checkout", "subscribe", "donate", "book", "reserve", "transfer",
    "delete", "remove", "erase", "trash", "discard", "uninstall", "empty", "overwrite", "wipe", "replace",
    "reset", "restore", "authorize", "approve", "grant", "install", "deploy", "merge", "rollback",
  ]
  private static let settingsPhrases = ["change settings", "system settings", "turn off", "turn on", "enable ", "disable "]
  private static let conditionWords: Set<String> = [
    "if", "unless", "except", "wenn", "außer", "si", "sauf", "excepto", "अगर", "यदि", "सिवाय", "もし", "なら", "以外", "ただし",
  ]
  private static let conditionPhrases = ["only if", "nur wenn", "es sei denn", "à moins", "seulement si", "a menos", "solo si", "जब तक"]
  private static let repeatingHints = ["every ", "daily", "weekly", "monthly", "yearly", "recurring", "cada ", "chaque ", "jeden ", "jede ", "हर "]

  /// Default `NSDataDetector`-backed detector adjusted to `timeZone`.
  public static let systemDateDetector: JobDateDetector = { text, now, timeZone in
    guard abs(now.timeIntervalSinceNow) < 86400,
      let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    else { return nil }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = detector.matches(in: text, options: [], range: range).first,
      let raw = match.date, let swiftRange = Range(match.range, in: text)
    else { return nil }
    let matched = String(text[swiftRange])
    let hasTime = matched.contains(":") || match.duration > 0
      || matched.range(of: #"\b\d{1,2}\s*(?:am|pm)\b|\b(?:at|um|à|las)\s+\w+"#, options: [.regularExpression, .caseInsensitive]) != nil
    let tzDelta = match.timeZone == nil ? TimeInterval(TimeZone.current.secondsFromGMT(for: raw) - timeZone.secondsFromGMT(for: raw)) : 0
    return (raw.addingTimeInterval(tzDelta), hasTime, matched)
  }

  public static func isRiskyAction(_ text: String) -> Bool {
    if AgentPolicy.wantsToSend(in: text) || AgentPolicy.wants(actionVerbs, in: text) { return true }
    let lower = text.lowercased()
    return settingsPhrases.contains { lower.contains($0) }
  }

  /// Early check before split completes: every lookup token must come from the job's OWN words
  /// (or be a 4-digit year/ISO date), and the job must not ask for a risky action or have a condition.
  public static func isEarlyLookupSafe(_ planned: PlannedJob, request: String? = nil, dateDetector: JobDateDetector = systemDateDetector, now: Date = Date(), timeZone: TimeZone = .current) -> Bool {
    guard planned.ask == nil, planned.preFailed == nil, planned.condition == nil,
      case .lookup(let query) = planned.job.work,
      planned.job.needs.isEmpty, planned.job.after.isEmpty,
      !query.contains("{{"), !query.contains("}}"),
      !isRiskyAction(planned.job.words)
    else { return false }
    let ownSet = Set(JobWords.normalize(planned.job.words))
    let qTokens = JobWords.normalize(query)
    guard !qTokens.isEmpty else { return false }
    // Numbers and addresses wait until the whole plan is known.
    guard ![query, planned.job.goal].contains(where: { isSecret($0, in: request ?? planned.job.words) }) else { return false }
    return qTokens.allSatisfy { ownSet.contains($0) && !isSensitive($0) || isYearOrDateToken($0) }
  }

  /// What a search may be told beside its query: the user's limits ("open now", "without prices"), and
  /// not the rest of a sentence that came along with it.
  public static func searchableGoal(_ goal: String, words: String, query: String) -> String? {
    let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
    let tokens = JobWords.normalize(goal), asked = Set(JobWords.normalize(query)), said = Set(JobWords.normalize(words))
    guard !tokens.isEmpty, tokens.allSatisfy({ said.contains($0) || asked.contains($0) }) else { return nil }
    guard tokens.count(where: { !asked.contains($0) }) <= 6, secretWords.isDisjoint(with: said),
      !tokens.contains(where: { isSensitive($0) && !asked.contains($0) }), !isRiskyAction(goal)
    else { return nil }
    return goal
  }
  /// "My PIN is 2027", "my password is banana": what stands there never leaves the Mac, whichever job
  /// it turns up in. A number may be it wherever it stands.
  static func isSecret(_ query: String, in request: String) -> Bool {
    let tokens = JobWords(request).tokens, said = tokens.map(\.normalized)
    guard said.contains(where: secretWords.contains) else { return false }
    if query.contains(where: \.isNumber) || givesAway(query, in: request) { return true }
    var near: Set<Int> = []
    for (index, word) in said.enumerated() where secretWords.contains(word) && !["code", "tan"].contains(word) {
      if word == "passe", index == 0 || said[index - 1] != "de" { continue }
      near.insert(index)
      var after = index + 1
      while after < min(said.count, index + 6), !joining.contains(said[after]) { near.insert(after); after += 1 }
      // "banana is my password"
      let first = max(0, index - 5)
      guard let verb = (first..<index).last(where: { isWords.contains(said[$0]) }) else { continue }
      var before = verb - 1
      while before >= first, !joining.contains(said[before]) { near.insert(before); before -= 1 }
    }
    let elsewhere = Set(said.indices.filter { !near.contains($0) }.map { said[$0] })
    let hidden = Set(near.filter { isContentWord(tokens[$0].range, in: request) }.map { said[$0] })
      .subtracting(elsewhere).subtracting(isWords).subtracting(secretWords)
    return !hidden.isDisjoint(with: JobWords.normalize(query))
  }
  /// Whether `text` holds what the user said right beside such a word: "my password banana". A question
  /// about passwords is none: this decides whether the user is asked, `isSecret` only where a job goes.
  static func givesAway(_ text: String, in request: String) -> Bool {
    let tokens = JobWords(request).tokens, said = tokens.map(\.normalized)
    guard said.contains(where: secretWords.contains) else { return false }
    var near: Set<Int> = []
    for (index, word) in said.enumerated() where secretWords.contains(word) {
      if word == "passe", index == 0 || said[index - 1] != "de" { continue }
      // A number a few words before or after it, in the same part of the sentence.
      func goesOn(_ at: Int) -> Bool { !joining.contains(said[at]) }
      let following = (index..<min(said.count, index + 7)).prefix(while: goesOn)
      let preceding = (max(0, index - 5)..<index).reversed().prefix(while: goesOn)
      for at in Array(following) + Array(preceding) where said[at].contains(where: \.isNumber) { near.insert(at) }
      // "The code for the door" is no code.
      if ["code", "tan"].contains(word) { continue }
      // "My password banana", "my password for Gmail is banana": right after the word, and after the first "is".
      let clause = (index + 1..<max(index + 1, min(said.count, index + 7))).prefix(while: goesOn)
      // Also when somebody hesitates: "is, is banana".
      var value = (clause.first { isWords.contains(said[$0]) } ?? index) + 1
      while value < said.count, isWords.contains(said[value]) { value += 1 }
      for start in [index + 1, value] where start < said.count {
        guard goesOn(start), !isWords.contains(said[start]), !aboutSecrets.contains(said[start]), isContentWord(tokens[start].range, in: request)
        else { continue }
        near.formUnion((start..<min(said.count, start + 5)).prefix(while: goesOn))
      }
      // "banana is my password"
      guard let verb = (max(0, index - 3)..<index).last(where: { isWords.contains(said[$0]) }), verb > 0,
        isContentWord(tokens[verb - 1].range, in: request)
      else { continue }
      near.insert(verb - 1)
    }
    let hidden = Set(near.filter { said[$0].contains(where: \.isNumber) || isContentWord(tokens[$0].range, in: request) }.map { said[$0] })
      .subtracting(isWords).subtracting(secretWords).subtracting(aboutSecrets)
    // An address writes "river-cloud-47" in its own way.
    let whole = " " + plain(text) + " "
    return hidden.contains { !plain($0).isEmpty && whole.contains(" " + plain($0) + " ") }
  }
  private static func plain(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
      .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
  }
  private static let aboutSecrets: Set<String> = [
    "reset", "manager", "managers", "recovery", "hint", "policy", "rules", "length", "generator", "strength", "change", "checker", "protection",
    "not", "wrong", "expired", "incorrect", "weak", "safe", "strong", "good", "secure", "enough", "still", "too", "leaked", "compromised", "stolen",
    "forgotten", "requirements", "control", "office", "number", "photo", "renewal", "what", "was", "qué",
  ]

  private static let joining: Set<String> = ["and", "then", "und", "dann", "y", "luego", "et", "puis", "e", "और", "फिर"]
  private static let isWords: Set<String> = ["is", "ist", "es", "est", "are", "lautet", "è", "है"]
  /// Words that change nothing about a job.
  private static let filler: Set<String> = joining.union(["please", "also", "bitte", "auch", "por", "favor", "s'il", "plaît"])

  /// True when `new` asks for something that `old` did not. "Without" and "now" are something.
  static func asksMore(_ new: String, than old: String) -> Bool {
    var had = JobWords.normalize(old).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
    return JobWords(new).tokens.contains { token in
      if let left = had[token.normalized], left > 0 {
        had[token.normalized] = left - 1
        return false
      }
      return !filler.contains(token.normalized) && !["the", "a", "an", "me"].contains(token.normalized)
    }
  }
  /// Words that alone are nothing to do.
  private static func isIdle(_ text: String) -> Bool {
    JobWords(text).tokens.allSatisfy { filler.contains($0.normalized) || $0.normalized == "now" || !isContentWord($0.range, in: text) }
  }

  /// "If it rains open Notes": nothing starts early, whatever the first job says about itself.
  static func mayStartEarly(_ request: String) -> Bool { !hasConditionWord(request) }

  private static func isSensitive(_ word: String) -> Bool {
    word.contains("@") || word.filter(\.isNumber).count >= 4 && !isYearOrDateToken(word)
  }
  private static let secretWords: Set<String> = [
    "pin", "password", "passcode", "code", "cvv", "cvc", "otp", "tan", "passport", "iban", "ssn", "kennwort", "passwort", "contraseña",
    "clave", "passe", "पिन", "पासवर्ड",
  ]

  /// Early openApp check before split completes: must resolve to an installed, non-blocked app.
  public static func isEarlyOpenAppSafe(
    _ planned: PlannedJob, installedApps: [String], appAliases: [String: String] = [:]
  ) -> String? {
    guard planned.ask == nil, planned.preFailed == nil, planned.condition == nil,
      case .tool(.openApp(let app)) = planned.job.work,
      planned.job.needs.isEmpty, planned.job.after.isEmpty
    else { return nil }
    guard let resolved = resolveApp(app, installedApps: installedApps, appAliases: appAliases),
      !AgentPolicy.isBlocked(app: resolved), !hasConditionWord(planned.job.words),
      // The user has to have said that very name.
      Set(JobWords.normalize(app)).isSubset(of: JobWords.normalize(planned.job.words))
    else { return nil }
    return resolved
  }

  /// Validates a single answer line against `"<job words> <user answer>"`, keeping original `needs`.
  public static func validateAnswer(
    _ line: String, for original: PlannedJob, answer: String, said: String = "", now: Date,
    timeZone: TimeZone = .current, installedApps: [String] = [], appAliases: [String: String] = [:],
    knownSites: [KnownSite] = [], region: String? = nil, dateDetector: JobDateDetector = systemDateDetector
  ) -> Result<PlannedJob, JobParseError> {
    let combined = "\(original.job.words) \(answer)"
    switch JobLineParser.parseSingleLine(line, against: combined, timeZone: timeZone) {
    case .failure(let error): return .failure(error)
    case .success(let parsed):
      var cal = Calendar(identifier: .gregorian)
      cal.timeZone = timeZone
      let merged = PlannedJob(
        Job(id: original.id, words: combined, goal: parsed.job.goal,
            needs: original.job.needs, after: original.job.after, work: parsed.job.work),
        ask: parsed.ask, condition: parsed.condition, wordIndices: original.wordIndices)
      let finished = repairSingle(
        merged, request: said.isEmpty ? combined : said + ". " + combined, context: Context([merged]),
        now: now, calendar: cal, installedApps: installedApps, appAliases: appAliases,
        knownSites: knownSites, region: region, dateDetector: dateDetector)
      return .success(PlannedJob(
        Job(id: original.id, words: original.job.words, goal: finished.job.goal,
            needs: original.job.needs, after: original.job.after, work: finished.job.work),
        ask: finished.ask, condition: finished.condition, wordIndices: original.wordIndices,
        preFailed: finished.preFailed, note: finished.note))
    }
  }

  /// Validates the full plan, absorbing short unplaced gaps (<= 4 words), merging duplicate tool
  /// calls, and repairing individual bad tools/lookups to `.screen` or `preFailed`.
  public static func validate(
    _ plannedJobs: [PlannedJob], request: String, now: Date,
    timeZone: TimeZone = .current, installedApps: [String] = [], appAliases: [String: String] = [:],
    knownSites: [KnownSite] = [], region: String? = nil, done: Set<Int> = [],
    earlyResults: [Int: String] = [:], earlyOpenedApps: [String] = [], existing: [PlannedJob] = [],
    dateDetector: JobDateDetector = systemDateDetector
  ) -> JobPlanOutcome {
    guard !plannedJobs.isEmpty else {
      return .whole(reason: "Plan is empty.", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
    }
    var byID: [Int: PlannedJob] = [:]
    for item in plannedJobs {
      guard byID.updateValue(item, forKey: item.id) == nil else {
        return .whole(reason: "Duplicate job id \(item.id).", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
      }
    }
    // Jobs that are already there when the user says more.
    for item in existing {
      guard byID.updateValue(item, forKey: item.id) == nil else {
        return .whole(reason: "Job id \(item.id) is taken.", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
      }
    }
    for item in plannedJobs {
      for dep in item.job.needs + item.job.after where dep == item.id || byID[dep] == nil {
        return .whole(reason: "Job \(item.id) references unknown or self dependency \(dep).", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
      }
    }
    if hasCycle(plannedJobs) {
      return .whole(reason: "Plan contains a dependency cycle.", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
    }

    let reqWords = JobWords(request)
    let absorbed: [PlannedJob]
    switch absorbGaps(plannedJobs, in: reqWords, done: done, nextID: (byID.keys.max() ?? 0) + 1) {
    case .failure(let err):
      return .whole(reason: err.message, earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
    case .success(let list):
      absorbed = list
    }

    // What was done while the user spoke is not done again.
    let left = done.isEmpty ? absorbed : absorbed.compactMap { item -> PlannedJob? in
      let rest = item.wordIndices.filter { !done.contains($0) }
      guard !rest.isEmpty else { return nil }
      // More words may well repeat old ones.
      guard existing.isEmpty, rest.count < item.wordIndices.count else { return item }
      let text = reqWords.text(for: rest)
      guard !isIdle(text) else { return nil }
      switch item.job.work {
      case .tool(.openApp), .tool(.openAddress):
        return PlannedJob(
          Job(id: item.id, words: text, goal: text, needs: item.job.needs, after: item.job.after, work: .screen),
          condition: item.condition, wordIndices: rest)
      case .screen:
        // What it says itself may explain what "it" is, so that stays, with what is over.
        let isPlain = item.job.goal == item.job.words
        let over = reqWords.text(for: item.wordIndices.filter(done.contains))
        return PlannedJob(
          Job(id: item.id, words: text, goal: isPlain ? text : "\(item.job.goal)\n(Done already, not again: \(over))", needs: item.job.needs,
              after: item.job.after, work: .screen),
          ask: item.ask, condition: item.condition, wordIndices: rest, preFailed: item.preFailed, note: item.note)
      default: return item
      }
    }
    guard !left.isEmpty else {
      return .whole(reason: "Everything was done already.", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
    }
    let gone = Set(absorbed.map(\.id)).subtracting(left.map(\.id))
    let deduped = mergeDuplicateTools(gone.isEmpty ? left : left.map { item in
      PlannedJob(
        Job(id: item.id, words: item.job.words, goal: item.job.goal, needs: item.job.needs.filter { !gone.contains($0) },
            after: item.job.after.filter { !gone.contains($0) }, work: item.job.work),
        ask: item.ask, condition: item.condition, wordIndices: item.wordIndices, preFailed: item.preFailed, note: item.note)
    })
    let context = Context(existing + deduped)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone

    let repaired = movingLimits(deduped).map {
      repairSingle(
        $0, request: request, context: context, now: now, calendar: cal, installedApps: installedApps, appAliases: appAliases,
        knownSites: knownSites, region: region, dateDetector: dateDetector)
    }
    if existing.isEmpty, repaired.count == 1, repaired[0].job.work == .screen,
      repaired[0].ask == nil, repaired[0].preFailed == nil
    {
      return .whole(reason: "Single screen job uses the main loop.", earlyResults: earlyResults, earlyOpenedApps: earlyOpenedApps)
    }
    return .jobs(repaired)
  }

  /// Assigns unplaced gaps (up to 4 words) to the following job (or previous if at the end).
  /// Any gap longer than 4 words falls back to `.whole`.
  private static func absorbGaps(_ jobs: [PlannedJob], in reqWords: JobWords, done: Set<Int>, nextID: Int) -> Result<[PlannedJob], JobParseError> {
    let total = reqWords.tokens.count
    guard total > 0 else { return .failure(JobParseError("Request has no words.")) }
    var covered = done
    for job in jobs { covered.formUnion(job.wordIndices) }
    let unplaced = (1...total).filter { !covered.contains($0) }
    guard !unplaced.isEmpty else { return .success(jobs) }

    var runs: [[Int]] = []
    for idx in unplaced {
      if let last = runs.last, let end = last.last, idx == end + 1 { runs[runs.count - 1].append(idx) }
      else { runs.append([idx]) }
    }
    var extraByJob: [Int: [Int]] = [:]
    var forgotten: [(before: Int, job: PlannedJob)] = []
    var next = nextID
    for run in runs {
      guard run.count <= 4 else {
        let sample = run.prefix(5).map { reqWords.tokens[$0 - 1].text }.joined(separator: " ")
        return .failure(JobParseError("Unplaced words left out of the plan: \(sample)."))
      }
      let start = run[0]
      let target = jobs.first { ($0.wordIndices.min() ?? Int.max) > start } ?? jobs.last!
      // "and please" changes nothing; "and play music" is work that the plan forgot.
      let text = reqWords.text(for: run)
      if run.count > 1, hasWork(text) {
        forgotten.append((target.id, PlannedJob(Job(id: next, words: text, goal: text, work: .screen), wordIndices: run)))
        next += 1
      } else {
        extraByJob[target.id, default: []].append(contentsOf: run)
      }
    }
    return .success(jobs.flatMap { item -> [PlannedJob] in
      let before = forgotten.filter { $0.before == item.id }.map(\.job)
      let (early, late) = item.wordIndices.max() ?? 0 < before.first?.wordIndices.first ?? 0 ? ([], before) : (before, [])
      return early + [grown(item)] + late
    })
    func grown(_ item: PlannedJob) -> PlannedJob {
      guard let extra = extraByJob[item.id] else { return item }
      let merged = Array(Set(item.wordIndices + extra)).sorted()
      let words = reqWords.text(for: merged)
      let goal = item.job.goal == item.job.words ? words : item.job.goal
      return PlannedJob(
        Job(id: item.id, words: words, goal: goal, needs: item.job.needs, after: item.job.after,
            work: item.job.work),
        ask: item.ask, condition: item.condition, wordIndices: merged, preFailed: item.preFailed, note: item.note)
    }
  }

  /// Merges identical tool calls, combining their words and remapping downstream ids.
  private static func mergeDuplicateTools(_ jobs: [PlannedJob]) -> [PlannedJob] {
    var result: [PlannedJob] = []
    var remap: [Int: Int] = [:]
    var seenToolIndex: [String: Int] = [:]
    for item in jobs {
      guard case .tool(let call) = item.job.work, item.ask == nil, item.preFailed == nil else {
        result.append(item); continue
      }
      let key = "\(call)"
      if let keptIdx = seenToolIndex[key] {
        let kept = result[keptIdx]
        remap[item.id] = kept.id
        let mergedIdx = Array(Set(kept.wordIndices + item.wordIndices)).sorted()
        let mergedWords = kept.job.words + " " + item.job.words
        let mergedNeeds = Array(Set(kept.job.needs + item.job.needs)).filter { $0 != kept.id }.sorted()
        let mergedAfter = Array(Set(kept.job.after + item.job.after)).filter { $0 != kept.id }.sorted()
        result[keptIdx] = PlannedJob(
          Job(id: kept.id, words: mergedWords, goal: kept.job.goal, needs: mergedNeeds, after: mergedAfter, work: kept.job.work),
          ask: kept.ask, condition: kept.condition ?? item.condition, wordIndices: mergedIdx, preFailed: kept.preFailed, note: kept.note)
      } else {
        seenToolIndex[key] = result.count
        result.append(item)
      }
    }
    guard !remap.isEmpty else { return result }
    return result.map { item in
      let needs = Array(Set(item.job.needs.map { remap[$0] ?? $0 })).filter { $0 != item.id }.sorted()
      let after = Array(Set(item.job.after.map { remap[$0] ?? $0 })).filter { $0 != item.id }.sorted()
      return PlannedJob(
        Job(id: item.id, words: item.job.words, goal: item.job.goal, needs: needs, after: after, work: item.job.work),
        ask: item.ask, condition: item.condition, wordIndices: item.wordIndices, preFailed: item.preFailed, note: item.note)
    }
  }

  /// "Compare both phones in a note, but leave out prices": the limit belongs to the looking, and the
  /// note stays a quick one. A real condition ("only if it rains") still goes to the main loop.
  private static func movingLimits(_ jobs: [PlannedJob]) -> [PlannedJob] {
    var result = jobs
    for (index, item) in jobs.enumerated() {
      guard let limit = item.condition, case .tool = item.job.work, !hasConditionWord(limit), !isRiskyAction(limit)
      else { continue }
      let sources = result.indices.filter { other in
        guard item.job.needs.contains(result[other].id), result[other].condition == nil else { return false }
        switch result[other].job.work { case .lookup, .page: return true; default: return false }
      }
      guard !sources.isEmpty, sources.count == item.job.needs.count else { continue }
      for source in sources {
        let old = result[source]
        result[source] = PlannedJob(
          Job(id: old.id, words: "\(old.job.words) (\(limit))", goal: "\(old.job.goal) (\(limit))", needs: old.job.needs,
              after: old.job.after, work: old.job.work),
          ask: old.ask, wordIndices: old.wordIndices, preFailed: old.preFailed, note: old.note)
      }
      result[index] = PlannedJob(
        item.job, ask: item.ask, wordIndices: item.wordIndices, preFailed: item.preFailed, note: item.note)
    }
    return result
  }

  /// Who said what: the words of each job and which jobs build on which.
  private struct Context {
    let words: [Int: Set<String>]
    private(set) var upstream: [Int: Set<Int>] = [:]
    private(set) var downstream: [Int: Set<Int>] = [:]
    /// Words that stand only in jobs that write, send or act.
    let writtenWords: Set<String>

    init(_ jobs: [PlannedJob]) {
      words = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, Set(JobWords.normalize($0.job.words))) })
      let needs = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0.job.needs) })
      for job in jobs {
        var open = job.job.needs, seen: Set<Int> = []
        while let next = open.popLast() {
          if seen.insert(next).inserted { open += needs[next] ?? [] }
        }
        upstream[job.id] = seen
        for id in seen { downstream[id, default: []].insert(job.id) }
      }
      var written: Set<String> = [], looked: Set<String> = []
      for job in jobs {
        switch job.job.work {
        case .lookup, .page: looked.formUnion(words[job.id] ?? [])
        case .tool, .screen: written.formUnion(words[job.id] ?? [])
        }
      }
      writtenWords = written.subtracting(looked)
    }

    func words(of id: Int, and side: KeyPath<Context, [Int: Set<Int>]>) -> Set<String> {
      (self[keyPath: side][id] ?? []).reduce(into: words[id] ?? []) { $0.formUnion(words[$1] ?? []) }
    }
  }

  private static func hasWork(_ text: String) -> Bool {
    let tagger = NLTagger(tagSchemes: [.lexicalClass])
    tagger.string = text
    var found = false
    tagger.enumerateTags(
      in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: [.omitPunctuation, .omitWhitespace]
    ) { tag, range in
      found = tag == .noun || tag == .number || tag == .otherWord
      return !found
    }
    return found
  }

  /// "in", "the" and "my" say nothing about anybody; an unknown language counts as content.
  private static func isContentWord(_ range: Range<String.Index>, in text: String) -> Bool {
    let tagger = NLTagger(tagSchemes: [.lexicalClass])
    tagger.string = text
    switch tagger.tag(at: range.lowerBound, unit: .word, scheme: .lexicalClass).0 {
    case .determiner, .preposition, .conjunction, .pronoun, .particle: return false
    default: return true
    }
  }

  private static func repairSingle(
    _ item: PlannedJob, request: String, context: Context,
    now: Date, calendar: Calendar, installedApps: [String], appAliases: [String: String],
    knownSites: [KnownSite], region: String?, dateDetector: JobDateDetector
  ) -> PlannedJob {
    if item.ask != nil || item.preFailed != nil { return item }
    let job = item.job
    func toScreen(_ note: String? = nil) -> PlannedJob {
      PlannedJob(Job(id: job.id, words: job.words, goal: job.goal, needs: job.needs, after: job.after, work: .screen),
                 condition: item.condition, wordIndices: item.wordIndices, note: note)
    }
    func failOnly(_ reason: String) -> PlannedJob {
      PlannedJob(job, condition: item.condition, wordIndices: item.wordIndices, preFailed: reason)
    }
    if item.condition != nil, job.work != .screen { return toScreen() }
    if !placeholdersValid(job) { return toScreen() }

    lazy var detected = dateDetector(job.words, now, calendar.timeZone)
    // What a job may speak of: its own words, what it refers to, and the jobs it builds on.
    let known = context.words(of: job.id, and: \.upstream)
    // A goal may repeat what the user said elsewhere ("there" is Lisbon), and bring in nothing new.
    // "Friday" may have become "1 January" there.
    let goalWords = Set(JobWords.normalize(job.goal))
    let days = months.isDisjoint(with: goalWords) ? [] : goalWords.filter { $0.allSatisfy(\.isNumber) && ($0.count <= 2 || isYear($0)) }
    let allowed = known.union(goalWords.intersection(Set(JobWords.normalize(request)).union(months))).union(days)
    let otherOnlyWords = context.words.values.reduce(into: Set<String>()) { $0.formUnion($1) }.subtracting(allowed)

    switch job.work {
    case .screen: return item
    case .page: return isRiskyAction(job.words) || isSecret(job.goal, in: request) || isSecret(job.words, in: request) ? toScreen() : item
    case .lookup(let query):
      if isRiskyAction(job.words) { return toScreen() }
      // A search leaves the Mac. Words the model adds are harmless, it knows nothing but the request;
      // what the user said only for an unrelated message or note stays here.
      let mayUse = known.union(context.words(of: job.id, and: \.downstream))
      if isSecret(query, in: request) { return toScreen() }
      let isPrivate = JobWords(query).tokens.contains { token in
        let word = token.normalized
        if isSensitive(word) { return !known.contains(word) }
        if known.contains(word) { return false }
        return !mayUse.contains(word) && context.writtenWords.contains(word) && isContentWord(token.range, in: query)
      }
      if isPrivate { return toScreen() }
      // Its other words may have come along with the number that is not to leave.
      guard isSecret(job.goal, in: request) else { return item }
      return PlannedJob(
        Job(id: job.id, words: job.words, goal: query, needs: job.needs, after: job.after, work: job.work),
        wordIndices: item.wordIndices, note: item.note)
    case .tool(.openApp(let app)):
      let leftover = leftoverWords(job.words, removing: [app, detected?.matchedText ?? ""])
      if isRiskyAction(leftover) || hasConditionWord(leftover) { return toScreen() }
      if AgentPolicy.isBlocked(app: app) { return failOnly("\(app) is off limits and cannot be opened.") }
      guard let resolved = resolveApp(app, installedApps: installedApps, appAliases: appAliases) else {
        return toScreen()
      }
      if AgentPolicy.isBlocked(app: resolved) { return failOnly("\(resolved) is off limits and cannot be opened.") }
      return PlannedJob(
        Job(id: job.id, words: job.words, goal: job.goal, needs: job.needs, after: job.after, work: .tool(.openApp(resolved))),
        wordIndices: item.wordIndices)
    case .tool(.openAddress(let url)):
      let leftover = leftoverWords(job.words, removing: [url.absoluteString, url.host() ?? "", detected?.matchedText ?? ""])
      if isRiskyAction(leftover) || hasConditionWord(leftover) { return toScreen() }
      guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
        url.host()?.isEmpty == false, url.user() == nil
      else { return failOnly("Only http or https web addresses can be opened.") }
      // The screen asks first.
      if let text = AgentPolicy.searched(.url(url), on: ScreenState(app: "", window: "", lines: [])), givesAway(text, in: request) { return toScreen() }
      switch urlVerdict(url, words: job.words, request: request, knownSites: knownSites, region: region) {
      case .refuse: return failOnly("That web address is not allowed.")
      case .confirm: return toScreen()
      case .allow: return item
      }
    case .tool(.reminder(let title, let due, let hasTime)):
      let leftover = leftoverWords(job.words, removing: [title, detected?.matchedText ?? ""])
      if isRepeating(job.words) || isRiskyAction(leftover) || hasConditionWord(leftover) { return toScreen() }
      let digits = due.map { dateDigitStrings($0, calendar: calendar) } ?? []
      if !hasLocalProvenance(title, allowed: allowed, otherOnly: otherOnlyWords, dateDigits: digits) { return toScreen() }
      if let due {
        return validateDate(due, hasTime: hasTime, end: nil, words: job.words, detected: detected, now: now, calendar: calendar, base: item)
      }
      if let detected, detected.date > now {
        let filled = ToolCall.reminder(title: title, due: detected.date, hasTime: detected.hasTime)
        return PlannedJob(
          Job(id: job.id, words: job.words, goal: job.goal, needs: job.needs, after: job.after, work: .tool(filled)),
          wordIndices: item.wordIndices, note: formatDate(detected.date, hasTime: detected.hasTime, calendar: calendar))
      }
      return item
    case .tool(.event(let title, let start, let end, let isAllDay)):
      let leftover = leftoverWords(job.words, removing: [title, detected?.matchedText ?? ""])
      if isRepeating(job.words) || end < start || isRiskyAction(leftover) || hasConditionWord(leftover) { return toScreen() }
      let digits = dateDigitStrings(start, calendar: calendar).union(dateDigitStrings(end, calendar: calendar))
      if !hasLocalProvenance(title, allowed: allowed, otherOnly: otherOnlyWords, dateDigits: digits) { return toScreen() }
      return validateDate(start, hasTime: !isAllDay, end: end, words: job.words, detected: detected, now: now, calendar: calendar, base: item)
    case .tool(.note(let title, let body)):
      let fixedBody = body.replacing(/\{\{\d+\}\}/, with: "")
      let leftover = leftoverWords(job.words, removing: [title, fixedBody, detected?.matchedText ?? ""])
      if isRiskyAction(leftover) || hasConditionWord(leftover) { return toScreen() }
      if !hasLocalProvenance(title, allowed: allowed, otherOnly: otherOnlyWords, dateDigits: []) { return toScreen() }
      if !fixedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !hasLocalProvenance(fixedBody, allowed: allowed, otherOnly: otherOnlyWords, dateDigits: [])
      { return toScreen() }
      return item
    }
  }

  private static func validateDate(
    _ date: Date, hasTime: Bool, end: Date?, words: String,
    detected: (date: Date, hasTime: Bool, matchedText: String)?,
    now: Date, calendar: Calendar, base: PlannedJob
  ) -> PlannedJob {
    func toScreen() -> PlannedJob {
      PlannedJob(Job(id: base.id, words: base.job.words, goal: base.job.goal, needs: base.job.needs, after: base.job.after, work: .screen),
                 condition: base.condition, wordIndices: base.wordIndices)
    }
    let todayStart = calendar.startOfDay(for: now)
    if let maxDate = calendar.date(byAdding: .year, value: 5, to: now), date > maxDate { return toScreen() }
    if let end, end < date { return toScreen() }
    if date < todayStart { return toScreen() }
    if hasTime, date < now.addingTimeInterval(-60) {
      let label = formatDate(date, hasTime: true, calendar: calendar)
      return PlannedJob(base.job, ask: "\(label) has already passed today. What time should I use?", wordIndices: base.wordIndices)
    }
    if let detected, detected.date > now {
      let dDay = calendar.dateComponents([.year, .month, .day], from: detected.date)
      let mDay = calendar.dateComponents([.year, .month, .day], from: date)
      let hasAMPM = words.range(of: #"\b(?:am|pm)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
      let diff = abs(detected.date.timeIntervalSince(date))
      let twelveHourNoAMPM = !hasAMPM && abs(diff - 43200) <= 60
      // "Next Friday" is this week's or next week's depending on whom you ask; the model heard the rest.
      let isWeekApart = calendar.component(.weekday, from: detected.date) == calendar.component(.weekday, from: date)
        && namesWeekday(detected.matchedText)
        && abs(calendar.dateComponents([.day], from: calendar.startOfDay(for: detected.date), to: calendar.startOfDay(for: date)).day ?? 0) == 7
      let dayMismatch = dDay != mDay && !isWeekApart && !(diff < 43200 && twelveHourNoAMPM)
      func minutes(_ date: Date) -> Int { calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date) }
      let clockDiff = abs(minutes(detected.date) - minutes(date))
      let timeMismatch = hasTime && detected.hasTime && clockDiff > 1 && !(!hasAMPM && clockDiff == 720)
      if dayMismatch || timeMismatch {
        let a = formatDate(date, hasTime: hasTime, calendar: calendar)
        let b = formatDate(detected.date, hasTime: detected.hasTime, calendar: calendar)
        return PlannedJob(base.job, ask: "I heard \(b) but got \(a). Which date and time should I use?", wordIndices: base.wordIndices)
      }
    }
    // The right day without the hour that was said.
    if !hasTime, let detected, detected.hasTime, detected.date > now, calendar.isDate(detected.date, inSameDayAs: date),
      case .tool(.reminder(let title, _, _)) = base.job.work
    {
      return PlannedJob(
        Job(id: base.id, words: base.job.words, goal: base.job.goal, needs: base.job.needs, after: base.job.after,
            work: .tool(.reminder(title: title, due: detected.date, hasTime: true))),
        wordIndices: base.wordIndices, note: formatDate(detected.date, hasTime: true, calendar: calendar))
    }
    return PlannedJob(base.job, wordIndices: base.wordIndices, note: formatDate(date, hasTime: hasTime, calendar: calendar))
  }

  private static let weekdays: Set<String> = {
    var calendar = Calendar(identifier: .gregorian)
    return Set(["en", "de", "fr", "es", "it", "pt", "nl", "hi", "ja", "zh", "ko", Locale.current.identifier].flatMap {
      calendar.locale = Locale(identifier: $0)
      return calendar.weekdaySymbols + ($0 == "en" ? calendar.shortWeekdaySymbols : [])
    }.map { $0.lowercased() })
  }()
  private static let months: Set<String> = {
    var calendar = Calendar(identifier: .gregorian)
    return Set(["en", "de", "fr", "es", "it", "pt", "nl", "hi", "ja", "zh", "ko", Locale.current.identifier].flatMap {
      calendar.locale = Locale(identifier: $0)
      return calendar.monthSymbols + calendar.standaloneMonthSymbols
    }.map { $0.lowercased() })
  }()
  private static func namesWeekday(_ text: String) -> Bool {
    let text = text.lowercased()
    return weekdays.contains { text.contains($0) }
  }

  private static func leftoverWords(_ words: String, removing argTexts: [String]) -> String {
    var counts: [String: Int] = [:]
    for arg in argTexts where !arg.isEmpty {
      for tok in JobWords.normalize(arg) { counts[tok, default: 0] += 1 }
    }
    var left: [String] = []
    for tok in JobWords.normalize(words) {
      if let c = counts[tok], c > 0 { counts[tok] = c - 1 } else { left.append(tok) }
    }
    return left.joined(separator: " ")
  }

  private static func hasConditionWord(_ text: String) -> Bool {
    let toks = JobWords.normalize(text)
    if toks.contains(where: conditionWords.contains) { return true }
    let lower = " " + toks.joined(separator: " ") + " "
    return conditionPhrases.contains { lower.contains(" \($0) ") }
  }

  private static func hasLocalProvenance(_ text: String, allowed: Set<String>, otherOnly: Set<String>, dateDigits: Set<String>) -> Bool {
    let toks = JobWords.normalize(text)
    guard !toks.isEmpty else { return false }
    for tok in toks {
      if otherOnly.contains(tok) && !dateDigits.contains(tok) { return false }
      if tok.allSatisfy(\.isNumber) && !allowed.contains(tok) && !dateDigits.contains(tok) { return false }
    }
    let matched = toks.count { allowed.contains($0) || dateDigits.contains($0) }
    return Double(matched) / Double(toks.count) >= 0.6
  }

  private static func resolveApp(_ app: String, installedApps: [String], appAliases: [String: String]) -> String? {
    if let alias = appAliases.first(where: { $0.key.lowercased() == app.lowercased() })?.value {
      return alias
    }
    if let target = AppNames.openTarget(app, installedApps: installedApps) { return target }
    return installedApps.first { $0.lowercased() == app.lowercased() }
  }

  private static func dateDigitStrings(_ date: Date, calendar: Calendar) -> Set<String> {
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    var out: Set<String> = []
    for v in [c.year, c.month, c.day, c.hour, c.minute].compactMap({ $0 }) {
      out.insert(String(v)); out.insert(String(format: "%02d", v))
    }
    if let h = c.hour, h > 12 { out.insert(String(h - 12)); out.insert(String(format: "%02d", h - 12)) }
    return out
  }

  static func formatDate(_ date: Date, hasTime: Bool, calendar: Calendar) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = calendar; f.timeZone = calendar.timeZone
    f.dateFormat = hasTime ? "yyyy-MM-dd HH:mm" : "yyyy-MM-dd"
    return f.string(from: date)
  }

  private enum URLCheck { case allow, confirm, refuse }
  private static func urlVerdict(_ url: URL, words: String, request: String, knownSites: [KnownSite], region: String?) -> URLCheck {
    let origin = KnownSite.origin(of: url), lower = words.lowercased()
    if url.query() == nil && url.fragment() == nil, KnownPlace.all(region: region).contains(where: {
      KnownSite.origin(of: $0.home) == origin && $0.spoken.contains { lower.contains($0) }
    }) { return .allow }
    if KnownPlace.isSearch(url, for: words) || KnownPlace.isSearch(url, for: request) { return .allow }
    switch AgentPolicy.judge(.url(url), on: ScreenState(app: "", window: "", lines: []), goal: words, granted: [], known: knownSites) {
    case .allow: return .allow; case .confirm: return .confirm; case .refuse: return .refuse
    }
  }

  private static func placeholdersValid(_ job: Job) -> Bool {
    let needs = Set(job.needs)
    func refs(_ text: String) -> (ids: Set<Int>, bad: Bool) {
      var found: Set<Int> = [], bad = false
      for m in text.matches(of: /\{\{([^{}]*)\}\}/) { if let n = Int(m.1), n > 0 { found.insert(n) } else { bad = true } }
      let rest = text.replacing(/\{\{[^{}]*\}\}/, with: "")
      return (found, bad || rest.contains("{{") || rest.contains("}}"))
    }
    switch job.work {
    case .tool(.openApp(let a)): return !a.contains("{{") && !a.contains("}}")
    case .tool(.openAddress(let u)): return !u.absoluteString.contains("{{") && !u.absoluteString.contains("%7B%7B")
    case .tool(.note(let t, let b)):
      let tr = refs(t), br = refs(b), used = tr.ids.union(br.ids)
      return !tr.bad && !br.bad && used.isSubset(of: needs) && needs.isSubset(of: used)
    case .tool(.reminder(let t, _, _)), .tool(.event(let t, _, _, _)), .lookup(let t):
      let r = refs(t); return !r.bad && r.ids.isSubset(of: needs)
    default: return true
    }
  }

  private static func hasCycle(_ jobs: [PlannedJob]) -> Bool {
    let graph = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0.job.needs + $0.job.after) })
    var state: [Int: Int] = [:]
    func dfs(_ id: Int) -> Bool {
      if state[id] == 1 { return true }; if state[id] == 2 { return false }
      state[id] = 1
      if (graph[id] ?? []).contains(where: dfs) { return true }
      state[id] = 2; return false
    }
    return jobs.contains { dfs($0.id) }
  }

  private static func isRepeating(_ text: String) -> Bool {
    let lower = " " + text.lowercased() + " "
    return repeatingHints.contains { lower.contains($0) }
  }
  private static func isYear(_ token: String) -> Bool {
    token.count == 4 && token.allSatisfy(\.isNumber) && (1900...2100).contains(Int(token) ?? 0)
  }
  private static func isYearOrDateToken(_ token: String) -> Bool {
    isYear(token) || token.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil
  }
}
