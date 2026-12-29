import Foundation

/// What a few more words, said while jobs run, change about them.
public struct JobFollowUp: Equatable, Sendable {
  /// Jobs that are no longer wanted.
  public let dropped: Set<Int>
  public let added: [PlannedJob]
  /// The reply says which jobs are no longer wanted, even if none is. Without it a changed job may be
  /// there twice.
  public let saysDropped: Bool
  /// Dropped jobs that the user no longer wants in any form.
  public let gone: Set<Int>

  /// Dropped jobs that nothing new takes the place of, although nobody said that they are not wanted.
  public func forgotten(of existing: [PlannedJob]) -> [PlannedJob] {
    let fresh = Set(added.map(\.id))
    let lost = existing.filter { dropped.contains($0.id) && !gone.contains($0.id) }
    var free = added, missing: [PlannedJob] = []
    func take(_ fits: (PlannedJob) -> Bool) -> Bool {
      guard let index = free.firstIndex(where: fits) else { return false }
      free.remove(at: index)
      return true
    }
    // What used a dropped job comes back as something that uses a new one.
    for old in lost where !dropped.isDisjoint(with: old.job.needs) {
      func isNext(_ item: PlannedJob) -> Bool { !fresh.isDisjoint(with: item.job.needs) }
      if !take({ isNext($0) && $0.job.work.isKind(of: old.job.work) }), !take({ isNext($0) && $0.job.work == .screen }) { missing.append(old) }
    }
    let changed = lost.filter { dropped.isDisjoint(with: $0.job.needs) }
    // Its own kind first; "no, a note instead" is good for what is left.
    let left = changed.filter { old in !take { $0.job.work.isKind(of: old.job.work) } }
    missing += left.filter { _ in !take { _ in true } }
    return missing.sorted { $0.id < $1.id }
  }

  /// What takes the place of jobs that were finished before they could be dropped: they are changed,
  /// not done once more. Everything else that was added stays as it is. nil when it is not certain
  /// which new job is which old one.
  public func changing(_ made: [(job: Job, state: String)], of existing: [PlannedJob], text: String, words: String, nextID: Int) -> [PlannedJob]? {
    var result = added, next = max(nextID, (added.map(\.id).max() ?? 0) + 1)
    let kept = made.filter { !gone.contains($0.job.id) }
    // Something new beside the changes: "make that daily and also remind me to buy milk".
    let changes = existing.count { dropped.contains($0.id) && !gone.contains($0.id) && $0.job.work.changesSomething }
    let isOnlyChanges = added.count(where: \.job.work.changesSomething) == changes
    for (old, state) in made {
      let there = "It is about this, which is there already: \(old.goal) (\(state)). Change that, and do nothing twice."
      if gone.contains(old.id) || added.isEmpty {
        result.append(PlannedJob(Job(
          id: next, words: words, goal: "\(text)\n\(there)\(added.isEmpty && made.count == 1 ? "" : " Only this; the rest is being done.")", work: .screen)))
        next += 1
        continue
      }
      let same = added.indices.filter { added[$0].job.work.isKind(of: old.work) }
      let index: Int
      if same.count == 1, isOnlyChanges, !added.contains(where: { $0.job.work == .screen && old.work != .screen }),
        kept.count(where: { $0.job.work.isKind(of: old.work) }) == 1
      { index = same[0] } else if same.isEmpty, added.count == 1, kept.count == 1 { index = 0 }
      else { return nil }
      let item = added[index]
      // Two old ones in one new one.
      guard result[index] == item else { return nil }
      result[index] = PlannedJob(
        Job(id: item.id, words: item.job.words, goal: "\(item.job.goal)\n\(there)", needs: item.job.needs, after: item.job.after, work: .screen),
        wordIndices: item.wordIndices)
    }
    return result
  }

  /// Whether the reply takes a job away, also when the rest of it makes no sense.
  public static func takesAway(_ reply: String) -> Bool {
    reply.split(whereSeparator: \.isNewline).contains { line in
      guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return false }
      return ["drop", "gone"].contains { (object[$0] as? [Any])?.isEmpty == false }
    }
  }

  /// Reads the reply to `JobPrompt.more`. nil when it makes no sense; nothing has changed then.
  public init?(
    _ reply: String, request: String, known: Set<Int>, existing: [PlannedJob], now: Date, timeZone: TimeZone = .current,
    installedApps: [String] = [], region: String? = nil,
    dateDetector: JobDateDetector = JobPlanValidator.systemDateDetector
  ) {
    var dropped: Set<Int> = [], gone: Set<Int> = []
    var parser = JobLineParser(request: request, timeZone: timeZone)
    var hasEnded = false, saysDropped = false
    for line in reply.split(whereSeparator: \.isNewline) {
      let line = line.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("```") { continue }
      if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], object.count == 1 {
        if let ids = object["drop"] as? [Int] {
          dropped.formUnion(ids)
          saysDropped = true
          continue
        }
        if let ids = object["gone"] as? [Int] {
          gone.formUnion(ids)
          dropped.formUnion(ids)
          saysDropped = true
          continue
        }
        if object["end"] as? Bool == true { hasEnded = true }
      }
      guard parser.feed(line + "\n").invalidReason == nil else { return nil }
    }
    let ids = Set(existing.map(\.id))
    guard hasEnded, dropped.isSubset(of: ids) else { return nil }
    (self.dropped, self.saysDropped, self.gone) = (dropped, saysDropped, gone)
    guard case .valid(let jobs) = parser.finish() else {
      // Only something taken back.
      guard !dropped.isEmpty else { return nil }
      added = []
      return
    }
    // "No, not Lisbon" belongs to no job.
    let covered = jobs.reduce(into: Set<Int>()) { $0.formUnion($1.wordIndices) }
    // The old words of a dropped job are free again: "note it" may come back just as it was. Without
    // that, a job of old words only is one that is there already.
    let freed = existing.filter { dropped.contains($0.id) }.reduce(into: Set<Int>()) { $0.formUnion($1.wordIndices) }
    let done = dropped.isEmpty
      ? known : known.subtracting(freed.intersection(covered)).union(Set(1...max(1, JobWords(request).tokens.count)).subtracting(covered))
    guard
      case .jobs(let checked) = JobPlanValidator.validate(
        jobs, request: request, now: now, timeZone: timeZone, installedApps: installedApps, region: region,
        done: done, existing: existing, dateDetector: dateDetector),
      // Nothing can wait for what is no longer wanted.
      checked.allSatisfy({ dropped.isDisjoint(with: $0.job.needs) })
    else { return nil }
    added = checked.map { item in
      PlannedJob(
        Job(id: item.id, words: item.job.words, goal: item.job.goal, needs: item.job.needs,
            after: item.job.after.filter { !dropped.contains($0) }, work: item.job.work),
        ask: item.ask, condition: item.condition, wordIndices: item.wordIndices, preFailed: item.preFailed, note: item.note)
    }
  }
}

extension JobWork {
  /// Whether something is there afterwards that was not there before.
  public var changesSomething: Bool {
    switch self {
    case .tool(.openApp), .tool(.openAddress), .lookup, .page: false
    case .tool, .screen: true
    }
  }
  /// A note is of the kind of another note, whatever stands in it.
  func isKind(of other: JobWork) -> Bool {
    switch (self, other) {
    case (.tool(.reminder), .tool(.reminder)), (.tool(.event), .tool(.event)), (.tool(.note), .tool(.note)), (.screen, .screen),
      (.tool(.openApp), .tool(.openApp)), (.tool(.openAddress), .tool(.openAddress)), (.lookup, .lookup), (.page, .page),
      (.lookup, .page), (.page, .lookup):
      true
    default: false
    }
  }
}
