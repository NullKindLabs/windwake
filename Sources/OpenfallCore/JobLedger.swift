import Foundation

/// Lifecycle state of a single job inside the ledger.
public enum JobState: Equatable, Sendable {
  case waiting
  case running
  case asking(String)
  case done(text: String, proof: String)
  case failed(String)
  case unsure(String)
  case declined
  case stopped
  case skipped(reason: String)

  public var isFinished: Bool {
    switch self {
    case .waiting, .running, .asking: return false
    case .done, .failed, .unsure, .declined, .stopped, .skipped: return true
    }
  }
}

/// Immutable UI snapshot of one job in spoken order.
public struct JobLedgerEntry: Equatable, Sendable, Identifiable {
  public let id: Int
  public let order: Int
  public let words: String
  public let goal: String
  public let needs: [Int]
  public let after: [Int]
  public let work: JobWork
  public let state: JobState
  public let promotedToPage: Bool
  public let promotedToScreen: Bool
  public let screenReason: String?
  public let note: String?
}

/// Immutable UI snapshot of all jobs and their plain spoken summary.
public struct JobLedgerSnapshot: Equatable, Sendable {
  public let entries: [JobLedgerEntry]
  public let isFinished: Bool

  public init(entries: [JobLedgerEntry]) {
    let ordered = entries.sorted { $0.order < $1.order }
    self.entries = ordered
    self.isFinished = ordered.allSatisfy(\.state.isFinished)
  }

  /// Plain spoken summary in spoken order, reporting failures and resolved dates without inventing facts.
  public var spokenSummary: String {
    guard !entries.isEmpty else { return "" }
    return entries.map(Self.phrase(for:)).joined(separator: ". ") + "."
  }

  /// What the bar shows at the end: what did not work first, one thing in a line.
  public var report: String { report(without: []) }
  /// Whoever took something back need not hear that it was stopped, unless there is nothing else to say.
  public func report(without takenBack: Set<Int>) -> String {
    let told = entries.filter { !($0.state == .stopped && takenBack.contains($0.id)) }
    let entries = told.isEmpty ? entries : told
    let used = Set(entries.flatMap { entry -> [Int] in if case .done = entry.state { entry.needs } else { [] } })
    let lines = entries.map { entry -> (isDone: Bool, text: String) in
      guard case .done(let text, _) = entry.state else { return (false, Self.phrase(for: entry)) }
      let cleaned = Self.clean(text, limit: used.contains(entry.id) ? 160 : 400)
      guard !cleaned.isEmpty else { return (true, Self.phrase(for: entry)) }
      if let note = entry.note, !note.isEmpty, !cleaned.contains(note) { return (true, "\(cleaned) (\(note))") }
      return (true, cleaned)
    }
    return (lines.filter { !$0.isDone } + lines.filter(\.isDone)).map(\.text).joined(separator: "\n")
  }
  public var hasDone: Bool { entries.contains { if case .done = $0.state { true } else { false } } }

  private static func phrase(for entry: JobLedgerEntry) -> String {
    let label = clean(entry.goal, limit: 80)
    switch entry.state {
    case .done(let text, _):
      let cleaned = clean(text, limit: 120)
      let base = cleaned.isEmpty ? "Done: \(label)" : cleaned
      if let note = entry.note, !note.isEmpty, !base.contains(note) { return "\(base) (\(note))" }
      return base
    case .failed(let reason):
      let d = clean(reason, limit: 100); return d.isEmpty ? "Could not \(label)" : "Could not \(label): \(d)"
    case .unsure(let reason):
      let d = clean(reason, limit: 200)
      return d.isEmpty ? "Not sure if \(label) finished" : "Not sure if \(label) finished: \(d)"
    case .declined: return "Skipped \(label): it needed your yes"
    case .stopped: return "Stopped \(label)"
    case .skipped(let reason):
      let d = clean(reason, limit: 100); return d.isEmpty ? "Skipped \(label)" : "Skipped \(label): \(d)"
    case .asking(let q): return "Waiting for your answer on \(label): \(clean(q, limit: 80))"
    case .waiting, .running: return "Did not finish \(label)"
    }
  }

  private static func clean(_ text: String, limit: Int) -> String {
    JobWords.sanitizeResult(text, limit: limit).split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}

/// The single authoritative record of every job's state and legal transitions.
///
/// Enforces single start, at most one `needsPage` (lookup -> page) and one `needsScreen` (-> screen)
/// handoff, never after `declined` or `unsure`, and preserves late `.done` (with proof) or `.unsure`.
public struct JobLedger: Sendable {
  private struct Record: Sendable {
    var job: Job
    let order: Int
    var state: JobState
    var hasStarted = false
    var promotedToPage = false
    var awaitingPageStart = false
    var promotedToScreen = false
    var awaitingScreenStart = false
    var screenReason: String?
    var note: String?
    var wasDone = false
    var wasUnsure = false
    var wasDeclined = false
    var stoppedWhileRunning = false
  }

  private var records: [Int: Record] = [:]
  private var nextOrder = 0

  public init(_ jobs: [PlannedJob] = []) { for planned in jobs { append(planned) } }

  @discardableResult
  public mutating func append(_ planned: PlannedJob) -> Bool {
    guard records[planned.id] == nil else { return false }
    let initial: JobState = planned.preFailed.map { .failed($0) }
      ?? planned.ask.map { .asking($0) } ?? .waiting
    records[planned.id] = Record(job: planned.job, order: nextOrder, state: initial, note: planned.note)
    nextOrder += 1
    return true
  }

  public var ids: [Int] { records.values.sorted { $0.order < $1.order }.map(\.job.id) }
  public var nextID: Int { (records.keys.max() ?? 0) + 1 }
  public func entry(for id: Int) -> JobLedgerEntry? { records[id].map(Self.makeEntry) }
  public func job(for id: Int) -> Job? { records[id]?.job }
  public func state(for id: Int) -> JobState? { records[id]?.state }
  public func order(for id: Int) -> Int? { records[id]?.order }
  public func wasUnsure(_ id: Int) -> Bool { records[id]?.wasUnsure ?? false }
  public func wasDeclined(_ id: Int) -> Bool { records[id]?.wasDeclined ?? false }
  public func wasDone(_ id: Int) -> Bool { records[id]?.wasDone ?? false }
  public func hasPromotedToPage(_ id: Int) -> Bool { records[id]?.promotedToPage ?? false }
  public func hasPromotedToScreen(_ id: Int) -> Bool { records[id]?.promotedToScreen ?? false }

  public func snapshot() -> JobLedgerSnapshot {
    JobLedgerSnapshot(entries: records.values.map(Self.makeEntry))
  }

  public func doneResults() -> [Int: String] {
    var out: [Int: String] = [:]
    for (id, r) in records { if case .done(let text, _) = r.state { out[id] = text } }
    return out
  }

  @discardableResult
  public mutating func markRunning(_ id: Int) -> Bool {
    guard var r = records[id], r.state == .waiting, !r.wasUnsure, !r.wasDeclined,
      !r.hasStarted || r.awaitingPageStart || r.awaitingScreenStart
    else { return false }
    r.state = .running; r.hasStarted = true; r.awaitingPageStart = false; r.awaitingScreenStart = false
    records[id] = r; return true
  }

  @discardableResult
  public mutating func resolveQuestion(_ id: Int, with replacement: PlannedJob) -> Bool {
    guard var r = records[id], case .asking = r.state, !r.wasUnsure, !r.wasDeclined else { return false }
    r.job = replacement.job; r.note = replacement.note
    r.state = replacement.preFailed.map { .failed($0) } ?? replacement.ask.map { .asking($0) } ?? .waiting
    records[id] = r; return true
  }

  /// Replaces a job while waiting/asking or after a cancelled lane returned without doing anything.
  @discardableResult
  public mutating func replace(_ id: Int, with replacement: PlannedJob, isInFlight: Bool) -> Bool {
    guard var r = records[id], !isInFlight, !r.wasDone, !r.wasUnsure, !r.wasDeclined else { return false }
    switch r.state {
    case .waiting, .asking, .stopped, .failed:
      r.job = replacement.job; r.note = replacement.note
      r.hasStarted = false; r.promotedToPage = false; r.awaitingPageStart = false
      r.promotedToScreen = false; r.awaitingScreenStart = false; r.stoppedWhileRunning = false
      r.state = replacement.preFailed.map { .failed($0) } ?? replacement.ask.map { .asking($0) } ?? .waiting
      records[id] = r; return true
    default: return false
    }
  }

  @discardableResult
  public mutating func markDone(_ id: Int, text: String, proof: String) -> Bool {
    guard var r = records[id], r.state == .running,
      !proof.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    r.state = .done(text: text, proof: proof); r.wasDone = true
    records[id] = r; return true
  }

  /// Records a late `.done` with proof arriving after a running job was stopped or corrected.
  @discardableResult
  public mutating func recordLateDone(_ id: Int, text: String, proof: String) -> Bool {
    guard var r = records[id], r.state == .stopped, r.stoppedWhileRunning,
      !proof.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    r.state = .done(text: text, proof: proof); r.wasDone = true
    records[id] = r; return true
  }

  @discardableResult
  public mutating func markFailed(_ id: Int, reason: String) -> Bool {
    guard var r = records[id], !r.state.isFinished else { return false }
    r.state = .failed(reason); r.awaitingPageStart = false; r.awaitingScreenStart = false
    records[id] = r; return true
  }

  @discardableResult
  public mutating func markUnsure(_ id: Int, reason: String) -> Bool {
    guard var r = records[id], r.state == .running else { return false }
    r.state = .unsure(reason); r.wasUnsure = true
    r.awaitingPageStart = false; r.awaitingScreenStart = false
    records[id] = r; return true
  }

  @discardableResult
  public mutating func recordLateUnsure(_ id: Int, reason: String) -> Bool {
    guard var r = records[id], r.state == .stopped, r.stoppedWhileRunning else { return false }
    r.state = .unsure(reason); r.wasUnsure = true
    records[id] = r; return true
  }

  @discardableResult
  public mutating func markDeclined(_ id: Int) -> Bool {
    guard var r = records[id], !r.state.isFinished else { return false }
    r.state = .declined; r.wasDeclined = true
    r.awaitingPageStart = false; r.awaitingScreenStart = false
    records[id] = r; return true
  }

  @discardableResult
  public mutating func markStopped(_ id: Int) -> Bool {
    guard var r = records[id], !r.state.isFinished else { return false }
    if r.state == .running { r.stoppedWhileRunning = true }
    r.state = .stopped; r.awaitingPageStart = false; r.awaitingScreenStart = false
    records[id] = r; return true
  }

  @discardableResult
  public mutating func markSkipped(_ id: Int, reason: String) -> Bool {
    guard var r = records[id] else { return false }
    switch r.state {
    case .waiting, .asking: r.state = .skipped(reason: reason); records[id] = r; return true
    default: return false
    }
  }

  /// Promotes a running lookup to the page lane once. Never after `declined`, `unsure`, or screen.
  @discardableResult
  public mutating func promoteToPage(_ id: Int, reason: String) -> Bool {
    guard var r = records[id], r.state == .running, case .lookup = r.job.work,
      !r.promotedToPage, !r.promotedToScreen, !r.wasDeclined, !r.wasUnsure
    else { return false }
    let old = r.job
    r.job = Job(id: old.id, words: old.words, goal: old.goal, needs: old.needs, after: old.after, work: .page)
    r.promotedToPage = true; r.awaitingPageStart = true; r.screenReason = reason; r.state = .waiting
    records[id] = r; return true
  }

  /// Promotes a running non-screen job to the screen lane once. Never after `declined` or `unsure`.
  @discardableResult
  public mutating func promoteToScreen(_ id: Int, reason: String) -> Bool {
    guard var r = records[id], r.state == .running,
      !r.promotedToScreen, !r.wasDeclined, !r.wasUnsure, r.job.work != .screen
    else { return false }
    let old = r.job
    r.job = Job(id: old.id, words: old.words, goal: old.goal, needs: old.needs, after: old.after, work: .screen)
    r.promotedToScreen = true; r.awaitingScreenStart = true; r.screenReason = reason; r.state = .waiting
    records[id] = r; return true
  }

  private static func makeEntry(_ r: Record) -> JobLedgerEntry {
    JobLedgerEntry(
      id: r.job.id, order: r.order, words: r.job.words, goal: r.job.goal,
      needs: r.job.needs, after: r.job.after, work: r.job.work, state: r.state,
      promotedToPage: r.promotedToPage, promotedToScreen: r.promotedToScreen,
      screenReason: r.screenReason, note: r.note)
  }
}
