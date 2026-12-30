import Foundation

/// Error returned when a single job line cannot be parsed or validated.
public struct JobParseError: Error, Equatable, Sendable {
  public let message: String
  public init(_ message: String) { self.message = message }
}

/// A parsed job together with optional question, condition, word indices, or single-job failure.
public struct PlannedJob: Equatable, Sendable, Identifiable {
  public let job: Job
  public let ask: String?
  /// Optional condition or limit copied from the `"c"` key of the split line.
  public let condition: String?
  /// 1-based word indices covered by this job in the request.
  public let wordIndices: [Int]
  /// Non-nil when only this job must fail immediately (e.g. blocked app or forbidden URL).
  public let preFailed: String?
  /// Informational note appended after execution (e.g. resolved full date and time).
  public let note: String?
  public var id: Int { job.id }

  public init(
    _ job: Job, ask: String? = nil, condition: String? = nil,
    wordIndices: [Int] = [], preFailed: String? = nil, note: String? = nil
  ) {
    self.job = job
    self.ask = ask
    self.condition = condition
    self.wordIndices = wordIndices
    self.preFailed = preFailed
    self.note = note
  }
}

/// Outcome of validating a split plan. `.whole` carries any early lookup results and opened apps.
public enum JobPlanOutcome: Equatable, Sendable {
  case jobs([PlannedJob])
  case whole(reason: String, earlyResults: [Int: String] = [:], earlyOpenedApps: [String] = [])
}

/// Strict incremental NDJSON parser for numbered-word split responses. Buffers incomplete UTF-8
/// byte sequences so chunk borders inside multi-byte characters never fail.
public struct JobLineParser: Sendable {
  public struct Batch: Equatable, Sendable {
    public let jobs: [PlannedJob]
    public let ended: Bool
    public let requestedWhole: Bool
    public let invalidReason: String?
  }
  public enum FinishResult: Equatable, Sendable {
    case valid([PlannedJob])
    case whole
    case invalid(String)
  }

  private let requestWords: JobWords
  private let calendar: Calendar
  private var byteBuffer = Data()
  private var seenIDs: Set<Int> = []
  private var jobs: [PlannedJob] = []
  private var sawEnd = false
  private var sawWhole = false
  private var invalidReason: String?

  public init(request: String, timeZone: TimeZone = .current) {
    self.requestWords = JobWords(request)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    self.calendar = cal
  }

  public mutating func feed(_ text: String) -> Batch { feed(Data(text.utf8)) }

  public mutating func feed(_ data: Data) -> Batch {
    if let invalidReason { return Batch(jobs: [], ended: false, requestedWhole: false, invalidReason: invalidReason) }
    byteBuffer.append(data)
    var emitted: [PlannedJob] = []
    while let nl = byteBuffer.firstIndex(of: 0x0A) {
      var line = byteBuffer[byteBuffer.startIndex..<nl]
      byteBuffer.removeSubrange(byteBuffer.startIndex...nl)
      if line.last == 0x0D { line = line.dropLast() }
      if let reason = processLine(Data(line), into: &emitted) {
        invalidReason = reason
        return Batch(jobs: [], ended: false, requestedWhole: sawWhole, invalidReason: reason)
      }
    }
    return Batch(jobs: emitted, ended: sawEnd, requestedWhole: sawWhole, invalidReason: nil)
  }

  public mutating func finish() -> FinishResult {
    if let invalidReason { return .invalid(invalidReason) }
    if !byteBuffer.isEmpty {
      var emitted: [PlannedJob] = []
      if let reason = processLine(byteBuffer, into: &emitted) {
        invalidReason = reason
        return .invalid(reason)
      }
      byteBuffer.removeAll()
    }
    if sawWhole { return .whole }
    guard sawEnd else { return .invalid("Split ended without {\"end\":true}.") }
    guard !jobs.isEmpty else { return .invalid("Split contained no jobs.") }
    return .valid(jobs)
  }

  /// Parses one standalone JSON line (used for validating an answer to an `ask` job).
  public static func parseSingleLine(
    _ line: String, against sourceText: String, timeZone: TimeZone = .current
  ) -> Result<PlannedJob, JobParseError> {
    var parser = JobLineParser(request: sourceText, timeZone: timeZone)
    let batch = parser.feed(line + "\n")
    if let reason = batch.invalidReason { return .failure(JobParseError(reason)) }
    guard batch.jobs.count == 1 else { return .failure(JobParseError("Expected one job line.")) }
    return .success(batch.jobs[0])
  }

  private mutating func processLine(_ bytes: Data, into emitted: inout [PlannedJob]) -> String? {
    guard let raw = String(data: bytes, encoding: .utf8) else { return "Line is not valid UTF-8." }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    if sawEnd || sawWhole { return "Unexpected content after terminator." }
    guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
      let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
      let dict = obj as? [String: Any]
    else { return "Expected a JSON object line, got: \(trimmed.prefix(40))" }

    if dict.count == 1, let endVal = dict["end"] {
      guard isBool(endVal), (endVal as? Bool) == true else { return "Terminator must be {\"end\":true}." }
      sawEnd = true
      return nil
    }
    if dict.count == 1, let wholeVal = dict["whole"] {
      guard isBool(wholeVal), (wholeVal as? Bool) == true else { return "Whole marker must be {\"whole\":true}." }
      sawWhole = true
      return nil
    }
    switch parseJob(dict) {
    case .success(let planned):
      guard seenIDs.insert(planned.id).inserted else { return "Duplicate job id \(planned.id)." }
      jobs.append(planned)
      emitted.append(planned)
      return nil
    case .failure(let err):
      return err.message
    }
  }

  private static let allowedKeys: Set<String> = [
    "id", "w", "g", "c", "n", "a", "t", "app", "url", "title", "due", "start", "end", "body", "q", "k", "ask",
  ]

  private func parseJob(_ dict: [String: Any]) -> Result<PlannedJob, JobParseError> {
    guard let id = strictInt(dict["id"]), (1...10_000).contains(id) else {
      return .failure(JobParseError("Job id must be a positive integer."))
    }
    guard let spec = nonEmptyString(dict["w"]), let extracted = requestWords.extract(spec: spec) else {
      return .failure(JobParseError("Job \(id) has invalid word range."))
    }
    let words = extracted.text
    let goal: String
    if let raw = dict["g"] {
      guard let parsed = nonEmptyString(raw) else { return .failure(JobParseError("Job \(id) has invalid g.")) }
      goal = parsed
    } else {
      goal = words
    }
    let condition: String?
    if let raw = dict["c"] {
      guard let parsed = nonEmptyString(raw) else { return .failure(JobParseError("Job \(id) has invalid c.")) }
      condition = parsed
    } else {
      condition = nil
    }
    guard let needs = parseIntArray(dict["n"]), let after = parseIntArray(dict["a"]) else {
      return .failure(JobParseError("Job \(id) has invalid n or a."))
    }
    // The words are known, so work that makes no sense costs only its own shortcut: the main loop reads
    // the words again. The other jobs stay as they are.
    let onScreen = PlannedJob(
      Job(id: id, words: words, goal: goal, needs: needs, after: after, work: .screen),
      condition: condition, wordIndices: extracted.indices)
    guard Set(dict.keys).isSubset(of: Self.allowedKeys),
      case .success(let planned) = parseWork(dict, onScreen: onScreen)
    else { return .success(onScreen) }
    return .success(planned)
  }

  private func parseWork(_ dict: [String: Any], onScreen: PlannedJob) -> Result<PlannedJob, JobParseError> {
    let id = onScreen.id
    func planned(_ work: JobWork, ask: String? = nil) -> PlannedJob {
      PlannedJob(
        Job(id: id, words: onScreen.job.words, goal: onScreen.job.goal, needs: onScreen.job.needs,
            after: onScreen.job.after, work: work),
        ask: ask, condition: onScreen.condition, wordIndices: onScreen.wordIndices)
    }
    let workKeys = Set(dict.keys).subtracting(["id", "w", "g", "c", "n", "a"])
    if let rawAsk = dict["ask"] {
      guard let ask = nonEmptyString(rawAsk), workKeys == ["ask"] else {
        return .failure(JobParseError("Job \(id) has invalid ask line."))
      }
      return .success(planned(.screen, ask: ask))
    }
    let modes = [dict["t"] != nil, dict["q"] != nil, dict["k"] != nil].filter { $0 }.count
    guard modes == 1 else {
      return .failure(JobParseError("Job \(id) must specify exactly one of t, q, k, or ask."))
    }
    if let rawQ = dict["q"] {
      guard let q = nonEmptyString(rawQ), workKeys == ["q"] else {
        return .failure(JobParseError("Job \(id) has invalid lookup query."))
      }
      return .success(planned(.lookup(query: q)))
    }
    if let rawK = dict["k"] {
      guard let k = rawK as? String, workKeys == ["k"], k == "page" || k == "screen" else {
        return .failure(JobParseError("Job \(id) has invalid kind."))
      }
      return .success(planned(k == "page" ? .page : .screen))
    }
    guard let toolName = nonEmptyString(dict["t"]) else {
      return .failure(JobParseError("Job \(id) has invalid tool name."))
    }
    return parseTool(toolName, dict: dict, workKeys: workKeys, id: id).map { planned(.tool($0)) }
  }

  private func parseTool(
    _ name: String, dict: [String: Any], workKeys: Set<String>, id: Int
  ) -> Result<ToolCall, JobParseError> {
    switch name {
    case "openApp":
      guard workKeys == ["t", "app"], let app = nonEmptyString(dict["app"]) else {
        return .failure(JobParseError("Job \(id) openApp requires only app."))
      }
      return .success(.openApp(app))
    case "openAddress":
      guard workKeys == ["t", "url"], let raw = nonEmptyString(dict["url"]), let url = URL(string: raw) else {
        return .failure(JobParseError("Job \(id) openAddress requires only a valid url."))
      }
      return .success(.openAddress(url))
    case "reminder":
      guard workKeys.isSubset(of: ["t", "title", "due"]), let title = nonEmptyString(dict["title"]) else {
        return .failure(JobParseError("Job \(id) reminder requires title and optional due."))
      }
      guard let due = dict["due"] else { return .success(.reminder(title: title, due: nil, hasTime: false)) }
      guard let parsed = parseLocalDate(due) else {
        return .failure(JobParseError("Job \(id) reminder has invalid due date."))
      }
      return .success(.reminder(title: title, due: parsed.date, hasTime: parsed.hasTime))
    case "event":
      guard workKeys.isSubset(of: ["t", "title", "start", "end"]),
        let title = nonEmptyString(dict["title"]), let start = dict["start"].flatMap(parseLocalDate)
      else { return .failure(JobParseError("Job \(id) event requires title and valid start.")) }
      let endDate: Date
      if let rawEnd = dict["end"] {
        guard let parsed = parseLocalDate(rawEnd) else {
          return .failure(JobParseError("Job \(id) event has invalid end date."))
        }
        endDate = parsed.date
      } else {
        endDate = calendar.date(byAdding: start.hasTime ? .hour : .day, value: 1, to: start.date) ?? start.date
      }
      return .success(.event(title: title, start: start.date, end: endDate, isAllDay: !start.hasTime))
    case "note":
      guard workKeys == ["t", "title", "body"], let title = nonEmptyString(dict["title"]), let body = dict["body"] as? String else {
        return .failure(JobParseError("Job \(id) note requires title and body."))
      }
      return .success(.note(title: title, body: body))
    default:
      return .failure(JobParseError("Job \(id) has unknown tool '\(name)'."))
    }
  }

  private func isBool(_ v: Any) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
  private func strictInt(_ v: Any?) -> Int? {
    guard let n = v as? NSNumber, !isBool(n) else { return nil }
    return Double(n.intValue) == n.doubleValue ? n.intValue : nil
  }
  private func parseIntArray(_ v: Any?) -> [Int]? {
    guard let v else { return [] }
    guard let arr = v as? [Any] else { return nil }
    var out: [Int] = []
    for item in arr {
      guard let n = strictInt(item), n > 0 else { return nil }
      out.append(n)
    }
    return out
  }
  private func nonEmptyString(_ v: Any?) -> String? {
    guard let s = v as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }
  private func parseLocalDate(_ v: Any) -> (date: Date, hasTime: Bool)? {
    guard let raw = v as? String else { return nil }
    let y, m, d, hh, mm: Int; let hasTime: Bool
    if let r = raw.wholeMatch(of: /^(\d{4})-(\d{2})-(\d{2})$/),
      let py = Int(r.1), let pm = Int(r.2), let pd = Int(r.3)
    { (y, m, d, hh, mm, hasTime) = (py, pm, pd, 0, 0, false) }
    else if let r = raw.wholeMatch(of: /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})$/),
      let py = Int(r.1), let pm = Int(r.2), let pd = Int(r.3),
      let ph = Int(r.4), let pmi = Int(r.5), (0...23).contains(ph), (0...59).contains(pmi)
    { (y, m, d, hh, mm, hasTime) = (py, pm, pd, ph, pmi, true) }
    else { return nil }
    let comps = DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: y, month: m, day: d, hour: hh, minute: mm)
    guard let date = calendar.date(from: comps) else { return nil }
    let rt = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    guard rt.year == y, rt.month == m, rt.day == d, rt.hour == hh, rt.minute == mm else { return nil }
    return (date, hasTime)
  }
}
