import Foundation

/// In-memory stopwatch for one request. Records only monotonic timings and coarse enum kinds —
/// never user words, prompts, app titles, URLs, replies, or screen contents.
@MainActor final class StepClock {
  enum ReadKind: String, Sendable {
    case initial
    case settle
    case poll
    case finishCheck
    case browserCheck
    case scrollCheck
    case other
  }

  enum WaitReason: String, Sendable {
    case bringToFront
    case settle
    case pageLoad
    case postClick
    case changeNotify
    case retryFocus
    case poll
    case finishCheck
    case plannedTarget
    case actionDelay
    case userControl
    case other
  }

  enum EndKind: String, Sendable {
    case done
    case stopped
    case failed
    case cancelled
    case declined
  }

  struct ReadEntry: Equatable, Sendable {
    let offsetMs: Int
    let durationMs: Int
    let kind: ReadKind
    let isSameAsPrevious: Bool
    let isSettled: Bool
    let wasSkipped: Bool
  }

  struct WaitEntry: Equatable, Sendable {
    let offsetMs: Int
    let durationMs: Int
    let reason: WaitReason
    let endedByEvent: Bool
  }

  struct Summary: Equatable, Sendable {
    let wordsToRequestMs: Int?
    let wordsToFirstWordMs: Int?
    let wordsToFirstActionMs: Int?
    let wordsToEndMs: Int?
    let requestToFirstWordMs: Int?
    let requestCount: Int
    let readCount: Int
    let skippedReadCount: Int
    let unchangedReadCount: Int
    let totalReadMs: Int
    let waitCount: Int
    let totalWaitMs: Int
    let waitsByReason: [(WaitReason, Int)]
    let endKind: EndKind?

    static func == (lhs: Summary, rhs: Summary) -> Bool {
      lhs.wordsToRequestMs == rhs.wordsToRequestMs
        && lhs.wordsToFirstWordMs == rhs.wordsToFirstWordMs
        && lhs.wordsToFirstActionMs == rhs.wordsToFirstActionMs
        && lhs.wordsToEndMs == rhs.wordsToEndMs
        && lhs.requestToFirstWordMs == rhs.requestToFirstWordMs
        && lhs.requestCount == rhs.requestCount
        && lhs.readCount == rhs.readCount
        && lhs.skippedReadCount == rhs.skippedReadCount
        && lhs.unchangedReadCount == rhs.unchangedReadCount
        && lhs.totalReadMs == rhs.totalReadMs
        && lhs.waitCount == rhs.waitCount
        && lhs.totalWaitMs == rhs.totalWaitMs
        && lhs.waitsByReason.count == rhs.waitsByReason.count
        && zip(lhs.waitsByReason, rhs.waitsByReason).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        && lhs.endKind == rhs.endKind
    }

    /// Compact privacy-safe fragment suitable for appending to the existing performance line.
    var performanceLine: String {
      var parts: [String] = []
      if let ms = requestToFirstWordMs {
        parts.append("1st word \(Self.format(ms))")
      }
      if let ms = wordsToFirstActionMs {
        parts.append("1st action \(Self.format(ms))")
      }
      if readCount > 0 {
        var readPart = "\(readCount) \(readCount == 1 ? "read" : "reads") \(Self.format(totalReadMs))"
        if unchangedReadCount > 0 {
          readPart += " (\(unchangedReadCount) same)"
        }
        parts.append(readPart)
      }
      if waitCount > 0 {
        parts.append("\(waitCount) \(waitCount == 1 ? "wait" : "waits") \(Self.format(totalWaitMs))")
      }
      if skippedReadCount > 0 {
        parts.append("\(skippedReadCount) skipped")
      }
      return parts.joined(separator: ", ")
    }

    private static func format(_ ms: Int) -> String {
      let clamped = max(0, ms)
      if clamped < 1000 { return "\(clamped) ms" }
      return String(format: "%.1f s", Double(clamped) / 1000.0)
    }
  }

  /// Hard cap on kept detail rows so memory stays flat even on long sessions.
  private static let maxDetailEntries = 400

  private var startedAt: ContinuousClock.Instant
  private var lastWordHeardAt: ContinuousClock.Instant?
  private var firstRequestSentAt: ContinuousClock.Instant?
  private var firstWordOfReplyAt: ContinuousClock.Instant?
  private var firstVisibleActionAt: ContinuousClock.Instant?
  private var endedAt: ContinuousClock.Instant?
  private var endKind: EndKind?
  private(set) var requestCount = 0
  private(set) var isEnded = false

  private var reads: [ReadEntry] = []
  private var totalReadCount = 0
  private var totalSkippedReadCount = 0
  private var totalUnchangedReadCount = 0
  private var totalReadMs = 0

  private var waits: [WaitEntry] = []
  private var totalWaitCount = 0
  private var totalWaitMs = 0
  private var waitMsByReason: [WaitReason: Int] = [:]

  init(now: ContinuousClock.Instant = .now) {
    startedAt = now
  }

  /// Starts a fresh stopwatch for one request.
  func reset(at now: ContinuousClock.Instant = .now) {
    startedAt = now
    lastWordHeardAt = nil
    firstRequestSentAt = nil
    firstWordOfReplyAt = nil
    firstVisibleActionAt = nil
    endedAt = nil
    endKind = nil
    requestCount = 0
    isEnded = false
    reads.removeAll(keepingCapacity: false)
    totalReadCount = 0
    totalSkippedReadCount = 0
    totalUnchangedReadCount = 0
    totalReadMs = 0
    waits.removeAll(keepingCapacity: false)
    totalWaitCount = 0
    totalWaitMs = 0
    waitMsByReason.removeAll(keepingCapacity: false)
  }

  /// Resets only when the previous request has already ended, so pre-start marks such as
  /// `markLastWordHeard` survive when `DesktopWorld.begin` runs right afterwards.
  func resetIfEnded(at now: ContinuousClock.Instant = .now) {
    if isEnded { reset(at: now) }
  }

  /// Records when the user's last word was heard (or when a typed request was submitted).
  func markLastWordHeard(at now: ContinuousClock.Instant = .now) {
    lastWordHeardAt = now
  }

  /// Records when a model request was sent. Only the first send sets the request-to-first-word anchor.
  func markRequestSent(at now: ContinuousClock.Instant = .now) {
    requestCount += 1
    if firstRequestSentAt == nil {
      firstRequestSentAt = now
    }
  }

  /// Records when the first text chunk of a reply arrived. Only the first call is kept.
  func markFirstWordOfReply(at now: ContinuousClock.Instant = .now) {
    if firstWordOfReplyAt == nil {
      firstWordOfReplyAt = now
    }
  }

  /// Records when the first visible effect (click, type, open, draw, arrange, show) began.
  /// Only the first call is kept.
  func markFirstVisibleAction(at now: ContinuousClock.Instant = .now) {
    if firstVisibleActionAt == nil {
      firstVisibleActionAt = now
    }
  }

  /// Records one screen read with its kind and duration.
  func recordRead(
    kind: ReadKind,
    durationMs: Int,
    isSameAsPrevious: Bool = false,
    isSettled: Bool = false,
    at now: ContinuousClock.Instant = .now
  ) {
    let clamped = max(0, durationMs)
    totalReadCount += 1
    totalReadMs += clamped
    if isSameAsPrevious { totalUnchangedReadCount += 1 }
    if reads.count < Self.maxDetailEntries {
      reads.append(
        ReadEntry(
          offsetMs: offsetMs(to: now),
          durationMs: clamped,
          kind: kind,
          isSameAsPrevious: isSameAsPrevious,
          isSettled: isSettled,
          wasSkipped: false))
    }
  }

  /// Records a redundant read that was safely skipped because no AX change notification arrived.
  func recordSkippedRead(kind: ReadKind = .poll, at now: ContinuousClock.Instant = .now) {
    totalSkippedReadCount += 1
    if reads.count < Self.maxDetailEntries {
      reads.append(
        ReadEntry(
          offsetMs: offsetMs(to: now),
          durationMs: 0,
          kind: kind,
          isSameAsPrevious: true,
          isSettled: false,
          wasSkipped: true))
    }
  }

  /// Records one wait interval with its reason and whether an event woke it early.
  func recordWait(
    reason: WaitReason,
    durationMs: Int,
    endedByEvent: Bool = false,
    at now: ContinuousClock.Instant = .now
  ) {
    let clamped = max(0, durationMs)
    guard clamped > 0 || endedByEvent else { return }
    totalWaitCount += 1
    totalWaitMs += clamped
    waitMsByReason[reason, default: 0] += clamped
    if waits.count < Self.maxDetailEntries {
      waits.append(
        WaitEntry(
          offsetMs: offsetMs(to: now),
          durationMs: clamped,
          reason: reason,
          endedByEvent: endedByEvent))
    }
  }

  /// Marks the end of the request. Safe to call more than once; the first end stands.
  func markEnd(kind: EndKind = .done, at now: ContinuousClock.Instant = .now) {
    guard !isEnded else { return }
    endedAt = now
    endKind = kind
    isEnded = true
  }

  /// Current summary snapshot.
  func summary() -> Summary {
    func delta(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant?) -> Int? {
      guard let to else { return nil }
      return max(0, Self.milliseconds(to - from))
    }
    let orderedReasons = waitMsByReason.sorted { ($0.value, $0.key.rawValue) > ($1.value, $1.key.rawValue) }
    return Summary(
      wordsToRequestMs: lastWordHeardAt.flatMap { delta($0, firstRequestSentAt) },
      wordsToFirstWordMs: lastWordHeardAt.flatMap { delta($0, firstWordOfReplyAt) },
      wordsToFirstActionMs: lastWordHeardAt.flatMap { delta($0, firstVisibleActionAt) },
      wordsToEndMs: lastWordHeardAt.flatMap { delta($0, endedAt) },
      requestToFirstWordMs: firstRequestSentAt.flatMap { delta($0, firstWordOfReplyAt) },
      requestCount: requestCount,
      readCount: totalReadCount,
      skippedReadCount: totalSkippedReadCount,
      unchangedReadCount: totalUnchangedReadCount,
      totalReadMs: totalReadMs,
      waitCount: totalWaitCount,
      totalWaitMs: totalWaitMs,
      waitsByReason: orderedReasons.map { ($0.key, $0.value) },
      endKind: endKind)
  }

  /// One-line summary for performance readouts.
  var performanceLine: String { summary().performanceLine }

  /// Convenience for converting a `Duration` to whole milliseconds.
  static func milliseconds(_ duration: Duration) -> Int {
    let c = duration.components
    let ms = c.seconds * 1_000 + c.attoseconds / 1_000_000_000_000_000
    return Int(clamping: ms)
  }

  private func offsetMs(to instant: ContinuousClock.Instant) -> Int {
    let anchor = lastWordHeardAt ?? startedAt
    return max(0, Self.milliseconds(instant - anchor))
  }

  #if DEBUG
    /// Privacy-safe trace block containing only offsets, durations, and enum kinds.
    func traceText() -> String {
      let s = summary()
      var lines: [String] = []
      var milestones: [String] = []
      if lastWordHeardAt != nil { milestones.append("words=0ms") }
      if let v = s.wordsToRequestMs { milestones.append("req=\(v)ms") }
      if let v = s.wordsToFirstWordMs { milestones.append("firstWord=\(v)ms") }
      if let v = s.wordsToFirstActionMs { milestones.append("firstAction=\(v)ms") }
      if let v = s.wordsToEndMs { milestones.append("end=\(v)ms") }
      if let endKind = s.endKind { milestones.append("outcome=\(endKind.rawValue)") }
      lines.append(
        "[StepClock] \(milestones.joined(separator: " ")) "
          + "requests=\(s.requestCount) reads=\(s.readCount) skipped=\(s.skippedReadCount) "
          + "same=\(s.unchangedReadCount) readMs=\(s.totalReadMs) "
          + "waits=\(s.waitCount) waitMs=\(s.totalWaitMs)")
      for entry in reads {
        let tag = entry.wasSkipped ? "skip" : (entry.isSettled ? "settled" : (entry.isSameAsPrevious ? "same" : "changed"))
        lines.append("  read @\(entry.offsetMs)ms \(entry.durationMs)ms kind=\(entry.kind.rawValue) \(tag)")
      }
      for entry in waits {
        let wake = entry.endedByEvent ? "event" : "timer"
        lines.append("  wait @\(entry.offsetMs)ms \(entry.durationMs)ms reason=\(entry.reason.rawValue) wake=\(wake)")
      }
      return lines.joined(separator: "\n") + "\n"
    }
  #endif
}
