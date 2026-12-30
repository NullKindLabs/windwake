import Foundation

/// Clock abstraction so stop-grace, show, and unanswered-question timeouts stay deterministic in tests.
@MainActor public protocol ConductorClock: AnyObject {
  func sleep(for duration: Duration) async throws
}

@MainActor public final class SystemConductorClock: ConductorClock {
  public init() {}
  public func sleep(for duration: Duration) async throws {
    try await Task.sleep(for: duration)
  }
}

/// Concurrency, timeout, and result-size limits for a single `Conductor` run.
public struct ConductorLimits: Equatable, Sendable {
  public var maxTools: Int
  public var maxLookups: Int
  public var maxPages: Int
  public var maxScreen: Int
  public var maxResultLength: Int
  public var stopGraceDuration: Duration
  public var questionTimeout: Duration
  public var showTimeout: Duration

  public init(
    maxTools: Int = 4, maxLookups: Int = 3, maxPages: Int = 1, maxScreen: Int = 1,
    maxResultLength: Int = 2000, stopGraceDuration: Duration = .seconds(5),
    questionTimeout: Duration = .seconds(20), showTimeout: Duration = .seconds(3)
  ) {
    self.maxTools = max(1, maxTools)
    self.maxLookups = max(1, maxLookups)
    self.maxPages = max(1, maxPages)
    self.maxScreen = max(1, maxScreen)
    self.maxResultLength = max(64, maxResultLength)
    self.stopGraceDuration = stopGraceDuration
    self.questionTimeout = questionTimeout
    self.showTimeout = showTimeout
  }
}

/// A queued question raised by a job while unrelated jobs keep running.
public struct ConductorQuestion: Equatable, Sendable, Identifiable {
  public let jobID: Int
  public let words: String
  public let question: String
  public var id: Int { jobID }
  public init(jobID: Int, words: String, question: String) {
    (self.jobID, self.words, self.question) = (jobID, words, question)
  }
}

/// Summary of what `correct(jobIDs:)` changed while untouched jobs kept going.
public struct CorrectionOutcome: Equatable, Sendable {
  public let droppedWaitingIDs: [Int]
  public let stoppedRunningIDs: [Int]
  public let keptDone: [Int: String]
  public let continuingIDs: [Int]
}

/// Final outcome of a streaming conductor run. `.whole` carries any early lookup results and opened apps.
public enum ConductorRunResult: Equatable, Sendable {
  case completed(JobLedgerSnapshot)
  case whole(reason: String, earlyResults: [Int: String], earlyOpenedApps: [String], snapshot: JobLedgerSnapshot)
}

/// Pure helpers used by `Conductor` for dependency readiness, skip propagation, and tool preparation.
enum ConductorRules {
  /// Risk comes from validated work: write tools and lookups are never treated as risky schedulers.
  static func isRiskyJob(_ job: Job) -> Bool {
    guard case .screen = job.work else { return false }
    return JobPlanValidator.isRiskyAction(job.words)
  }

  static func isFocusJob(_ job: Job) -> Bool {
    switch job.work {
    case .tool(.openApp), .tool(.openAddress), .screen: return true
    default: return false
    }
  }

  static func prepareToolJob(_ job: Job, results: [Int: String]) -> Job {
    // Only fixed tool fields substitute {{n}}; job.goal and job.words always stay pure user text.
    guard case .tool(let call) = job.work else { return job }
    let sub: ToolCall
    switch call {
    case .note(let t, let b):
      sub = .note(title: JobWords.substitute(t, with: results), body: JobWords.substitute(b, with: results))
    case .reminder(let t, let d, let h):
      sub = .reminder(title: JobWords.substitute(t, with: results), due: d, hasTime: h)
    case .event(let t, let s, let e, let a):
      sub = .event(title: JobWords.substitute(t, with: results), start: s, end: e, isAllDay: a)
    case .openApp, .openAddress:
      sub = call
    }
    return Job(id: job.id, words: job.words, goal: job.goal, needs: job.needs, after: job.after, work: .tool(sub))
  }

  static func rebuildValidatedLedger(_ validated: [PlannedJob], from existing: JobLedger) -> JobLedger {
    var rebuilt = JobLedger()
    for item in validated {
      // Only when it is still the same work; otherwise what was done early was something else.
      if let state = existing.state(for: item.id), state != .waiting, let old = existing.job(for: item.id), isSame(old, item.job) {
        rebuilt.append(PlannedJob(item.job, ask: item.ask, condition: item.condition, wordIndices: item.wordIndices, preFailed: item.preFailed, note: item.note))
        switch state {
        case .done(let text, let proof): _ = rebuilt.markRunning(item.id); _ = rebuilt.markDone(item.id, text: text, proof: proof)
        case .running: _ = rebuilt.markRunning(item.id)
        case .failed(let r): _ = rebuilt.markFailed(item.id, reason: r)
        case .unsure(let r): _ = rebuilt.markRunning(item.id); _ = rebuilt.markUnsure(item.id, reason: r)
        case .declined: _ = rebuilt.markDeclined(item.id)
        case .stopped: _ = rebuilt.markStopped(item.id)
        case .waiting, .asking, .skipped: break
        }
      } else {
        rebuilt.append(item)
      }
    }
    return rebuilt
  }

  /// A search is only the same with the same limits: "without prices" may have come to it later.
  private static func isSame(_ early: Job, _ checked: Job) -> Bool {
    guard early.work == checked.work else { return false }
    guard case .lookup = checked.work else { return true }
    return !JobPlanValidator.asksMore(checked.goal, than: early.goal)
  }

  static func skipReason(for id: Int, job: Job, index: Int, ordered: [Int], in ledger: JobLedger) -> String? {
    for dep in job.needs {
      if let s = ledger.state(for: dep), s.isFinished {
        if case .done = s { continue }
        return "Needed job \(dep) did not finish."
      }
    }
    guard isRiskyJob(job) else { return nil }
    for dep in job.after {
      if let s = ledger.state(for: dep), s.isFinished {
        if case .done = s { continue }
        return "Earlier job \(dep) did not finish."
      }
    }
    if job.needs.isEmpty, job.after.isEmpty, index > 0 {
      let prevID = ordered[index - 1]
      if let prev = ledger.job(for: prevID), !(prev.needs.contains(id) || prev.after.contains(id)),
        let s = ledger.state(for: prevID), s.isFinished
      {
        switch s {
        case .failed, .unsure, .declined: return "Previous job \(prevID) did not succeed."
        default: break
        }
      }
    }
    return nil
  }

  static func dependenciesSatisfied(for id: Int, job: Job, orderedIDs: [Int], in ledger: JobLedger) -> Bool {
    let risky = isRiskyJob(job)
    for dep in job.needs { guard case .done = ledger.state(for: dep) else { return false } }
    for dep in job.after {
      guard let s = ledger.state(for: dep), s.isFinished else { return false }
      if risky { guard case .done = s else { return false } }
    }
    if risky, job.needs.isEmpty, job.after.isEmpty, let myIdx = orderedIDs.firstIndex(of: id) {
      for earlierID in orderedIDs[..<myIdx] {
        // Do not wait on a job that itself waits for this one.
        if let earlier = ledger.job(for: earlierID), earlier.needs.contains(id) || earlier.after.contains(id) {
          continue
        }
        guard ledger.state(for: earlierID)?.isFinished == true else { return false }
      }
    }
    return true
  }
}
