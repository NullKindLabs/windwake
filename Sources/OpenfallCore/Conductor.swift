import Foundation
import Observation

/// Single-use coordinator running validated jobs across tool, lookup, page, and screen lanes.
///
/// Results from earlier jobs reach screen/page lanes ONLY through `results` (never mixed into
/// `job.goal` or `job.words`), keeping untrusted page data separate from user authority.
@MainActor
@Observable
public final class Conductor {
  private enum LaneKind: Hashable { case tool, lookup, page, screen }
  private enum PendingPromotion { case page(String), screen(String) }

  private let toolLane: any JobLane
  private let lookupLane: any JobLane
  private let pageLane: any JobLane
  private let screenLane: any JobLane
  private let limits: ConductorLimits
  private let clock: any ConductorClock
  private let onQuestion: (@MainActor (ConductorQuestion) -> Void)?
  /// Asked once the split is known to be good and before anything else starts. False: one task does it all.
  @ObservationIgnored public var onSplit: (@MainActor ([PlannedJob]) async -> Bool)?
  /// While true nothing new begins; what runs goes on.
  @ObservationIgnored public var isHolding = false {
    didSet { if oldValue, !isHolding, isRunning { schedule() } }
  }
  /// While true the run stays open although everything is settled, because more may be coming.
  @ObservationIgnored public var isExpectingMore = false {
    didSet { if oldValue, !isExpectingMore { schedule(); resumeWaiterIfSettled() } }
  }

  private var ledger = JobLedger()
  private var hasStarted = false
  private var splitConfirmed = false
  private var graceExpired = false
  private var runningTasks: [Int: Task<Void, Never>] = [:]
  private var inFlightKinds: [Int: LaneKind] = [:]
  private var heldByJob: [Int: Set<JobResource>] = [:]
  private var heldResources: Set<JobResource> = []
  private var lockedByHungJobs: Set<JobResource> = []
  private var earlySafeIDs: Set<Int> = []
  private var earlyOpenedApps: [String] = []
  private var pendingPromotions: [Int: PendingPromotion] = [:]
  private var correctedGraceTasks: [Int: Task<Void, Never>] = [:]
  private var streamTask: Task<(parser: JobLineParser, failure: String?), Never>?
  private var questionTimerTask: Task<Void, Never>?
  private var stopGraceTask: Task<Void, Never>?
  private var showTask: Task<Void, Never>?
  private var questionQueue: [ConductorQuestion] = []
  private var droppedIDs: Set<Int> = []
  /// Began early as something that the checked plan does not want; what it says no longer counts.
  private var disowned: Set<Int> = []
  private var focusOrder: [Int] = []
  private var finishWaiter: CheckedContinuation<Void, Never>?

  public private(set) var snapshot = JobLedgerSnapshot(entries: [])
  public private(set) var activeQuestion: ConductorQuestion?
  public private(set) var isRunning = false
  public private(set) var isStopped = false
  public private(set) var finalOutcome: JobPlanOutcome?
  public private(set) var completedBeforeCorrection: [Int: String] = [:]
  public private(set) var restoredFrontJobID: Int?
  public var pendingQuestionCount: Int { (activeQuestion == nil ? 0 : 1) + questionQueue.count }

  public init(
    toolLane: any JobLane, lookupLane: any JobLane, pageLane: any JobLane, screenLane: any JobLane,
    limits: ConductorLimits = ConductorLimits(), clock: any ConductorClock = SystemConductorClock(),
    onQuestion: (@MainActor (ConductorQuestion) -> Void)? = nil
  ) {
    (self.toolLane, self.lookupLane, self.pageLane, self.screenLane) = (toolLane, lookupLane, pageLane, screenLane)
    (self.limits, self.clock, self.onQuestion) = (limits, clock, onQuestion)
  }

  /// Runs a pre-validated list of jobs once. A second call returns immediately.
  public func run(_ jobs: [PlannedJob]) async -> JobLedgerSnapshot {
    guard !hasStarted else { return snapshot }
    hasStarted = true; splitConfirmed = true; isRunning = true; finalOutcome = .jobs(jobs)
    for planned in jobs {
      ledger.append(planned)
      if planned.preFailed == nil, let ask = planned.ask {
        enqueueQuestion(ConductorQuestion(jobID: planned.id, words: planned.job.words, question: ask))
      }
    }
    syncSnapshot(); schedule()
    repeat {
      await waitForSettlement()
      if !isStopped && !graceExpired { await restoreFrontJobIfNeeded() }
      // More may have been said while the last app came to the front.
    } while !isStopped && !isAllSettled()
    cleanup(); return snapshot
  }

  /// Streams NDJSON lines once. Starts safe own-word lookups and installed non-blocked `openApp`s
  /// early. On `{"whole":true}`, broken stream, or invalid split, returns `.whole` IMMEDIATELY
  /// without waiting for in-flight early lookups.
  public func runStreaming(
    request: String, stream: AsyncThrowingStream<Data, Error>,
    now: Date = Date(), timeZone: TimeZone = .current,
    installedApps: [String] = [], appAliases: [String: String] = [:],
    knownSites: [KnownSite] = [], region: String? = nil, done: Set<Int> = [],
    dateDetector: @escaping JobDateDetector = JobPlanValidator.systemDateDetector
  ) async -> ConductorRunResult {
    guard !hasStarted else { return .completed(snapshot) }
    hasStarted = true; isRunning = true

    let task = Task<(parser: JobLineParser, failure: String?), Never> { [weak self] in
      var parser = JobLineParser(request: request, timeZone: timeZone)
      var failure: String?
      let left = Set(1...max(1, JobWords(request).tokens.count)).subtracting(done)
      let mayStartEarly = JobPlanValidator.mayStartEarly(request)
      do {
        for try await chunk in stream {
          guard let selfRef = self else { break }
          let stopped = await MainActor.run { selfRef.isStopped }
          if stopped || Task.isCancelled { break }
          let batch = parser.feed(chunk)
          if let reason = batch.invalidReason { failure = reason; break }
          if batch.requestedWhole { failure = "Model requested whole loop."; break }
          for planned in batch.jobs {
            // All of it on the screen in one go: no need to hear the rest.
            if planned.job.work == .screen, planned.ask == nil, left.isSubset(of: planned.wordIndices) {
              failure = "Single screen job uses the main loop."
              break
            }
            await MainActor.run {
              // Words that are done already are for the whole plan to sort out.
              guard done.isDisjoint(with: planned.wordIndices) else { return }
              selfRef.registerStreamedJob(planned, request: request, mayStart: mayStartEarly, now: now, timeZone: timeZone,
                installedApps: installedApps, appAliases: appAliases, dateDetector: dateDetector)
            }
          }
          if failure != nil { break }
        }
      } catch {
        if !Task.isCancelled { failure = "Stream failed: \(error.localizedDescription)" }
      }
      return (parser, failure)
    }
    streamTask = task
    let streamResult = await task.value
    streamTask = nil
    if let failure = streamResult.failure { return abortWholeImmediately(reason: failure) }
    if isStopped {
      if !graceExpired { await waitForInFlightOrGrace() }
      cleanup(); return .completed(snapshot)
    }
    var parser = streamResult.parser
    let finishedJobs: [PlannedJob]
    switch parser.finish() {
    case .valid(let jobs): finishedJobs = jobs
    case .whole: return abortWholeImmediately(reason: "Model requested whole loop.")
    case .invalid(let reason): return abortWholeImmediately(reason: reason)
    }
    let earlyRes = ledger.doneResults().mapValues { JobWords.sanitizeResult($0, limit: limits.maxResultLength) }
    let outcome = JobPlanValidator.validate(
      finishedJobs, request: request, now: now, timeZone: timeZone,
      installedApps: installedApps, appAliases: appAliases, knownSites: knownSites, region: region,
      done: done, earlyResults: earlyRes, earlyOpenedApps: earlyOpenedApps, dateDetector: dateDetector)
    finalOutcome = outcome
    guard case .jobs(let validated) = outcome else {
      let r = if case .whole(let msg, _, _) = outcome { msg } else { "Invalid split." }
      return abortWholeImmediately(reason: r)
    }
    if let onSplit {
      let isWanted = await onSplit(validated)
      if isStopped {
        if !graceExpired { await waitForInFlightOrGrace() }
        cleanup(); return .completed(snapshot)
      }
      guard isWanted else { return abortWholeImmediately(reason: "One task does it all.") }
    }
    let early = ledger
    ledger = ConductorRules.rebuildValidatedLedger(validated, from: early)
    for id in runningTasks.keys where ledger.state(for: id) != .running {
      disowned.insert(id)
      pendingPromotions[id] = nil
      runningTasks[id]?.cancel()
    }
    pendingPromotions = pendingPromotions.filter { ledger.state(for: $0.key) == .running }
    splitConfirmed = true
    applyPendingPromotions()
    for planned in validated where planned.preFailed == nil {
      if let ask = planned.ask, case .asking = ledger.state(for: planned.id) {
        enqueueQuestion(ConductorQuestion(jobID: planned.id, words: planned.job.words, question: ask))
      }
    }
    syncSnapshot(); schedule()
    repeat {
      await waitForSettlement()
      if !isStopped && !graceExpired { await restoreFrontJobIfNeeded() }
      // More may have been said while the last app came to the front.
    } while !isStopped && !isAllSettled()
    cleanup(); return .completed(snapshot)
  }

  /// Appends additional jobs during a run (e.g. spoken while earlier jobs execute).
  public func append(_ jobs: [PlannedJob]) {
    guard !isStopped else { return }
    for planned in jobs where ledger.append(planned) {
      if planned.preFailed == nil, let ask = planned.ask {
        enqueueQuestion(ConductorQuestion(jobID: planned.id, words: planned.job.words, question: ask))
      }
    }
    syncSnapshot(); schedule()
  }

  /// Replaces a waiting/asking job, or one whose cancelled lane returned without doing anything.
  @discardableResult
  public func replace(jobID: Int, with replacement: PlannedJob) -> Bool {
    guard !isStopped, ledger.replace(jobID, with: replacement, isInFlight: runningTasks[jobID] != nil) else { return false }
    droppedIDs.remove(jobID); removeQuestion(jobID: jobID)
    if replacement.preFailed == nil, let ask = replacement.ask {
      enqueueQuestion(ConductorQuestion(jobID: jobID, words: replacement.job.words, question: ask))
    }
    cancelQuestionTimer(); syncSnapshot(); schedule(); return true
  }

  /// Immediately marks jobs stopped and cancels running tasks. Lanes keep resources until they return.
  public func stop() {
    guard !isStopped else { return }
    isStopped = true
    questionQueue.removeAll(); activeQuestion = nil
    cancelQuestionTimer(); streamTask?.cancel(); showTask?.cancel()
    for task in correctedGraceTasks.values { task.cancel() }; correctedGraceTasks.removeAll()
    for id in ledger.ids { _ = ledger.markStopped(id) }
    for task in runningTasks.values { task.cancel() }
    startStopGraceTimerIfNeeded()
    syncSnapshot(); resumeWaiterIfSettled()
  }

  public func answerQuestion(jobID: Int, with replacement: PlannedJob) {
    guard !isStopped, activeQuestion?.jobID == jobID, ledger.resolveQuestion(jobID, with: replacement) else { return }
    advanceQuestionQueue()
    if case .asking(let q) = ledger.state(for: jobID) { enqueueQuestion(ConductorQuestion(jobID: jobID, words: replacement.job.words, question: q)) }
    cancelQuestionTimer(); syncSnapshot(); schedule()
  }

  public func declineQuestion(jobID: Int) {
    guard !isStopped, activeQuestion?.jobID == jobID else { return }
    _ = ledger.markDeclined(jobID); advanceQuestionQueue(); cancelQuestionTimer()
    propagateSkips(); syncSnapshot(); schedule(); resumeWaiterIfSettled()
  }

  /// Nobody answered.
  public func failQuestion(jobID: Int) {
    guard !isStopped, activeQuestion?.jobID == jobID, case .asking(let question) = ledger.state(for: jobID) else { return }
    _ = ledger.markFailed(jobID, reason: "I needed to know: \(question)"); advanceQuestionQueue()
    propagateSkips(); syncSnapshot(); schedule(); resumeWaiterIfSettled()
  }

  public func correct(jobIDs: Set<Int>) -> CorrectionOutcome {
    var affected = jobIDs, changed = true
    while changed {
      changed = false
      for id in ledger.ids where !affected.contains(id) {
        if let needs = ledger.job(for: id)?.needs, needs.contains(where: affected.contains) { affected.insert(id); changed = true }
      }
    }
    var dropped: [Int] = [], stopped: [Int] = [], kept: [Int: String] = [:]
    for id in ledger.ids where affected.contains(id) {
      guard let state = ledger.state(for: id) else { continue }
      switch state {
      case .done(let text, _): kept[id] = text; completedBeforeCorrection[id] = text
      case .waiting, .asking:
        droppedIDs.insert(id); removeQuestion(jobID: id); _ = ledger.markStopped(id); dropped.append(id)
      case .running:
        droppedIDs.insert(id); _ = ledger.markStopped(id)
        runningTasks[id]?.cancel(); startCorrectedGraceTimer(for: id); stopped.append(id)
      case .failed, .unsure, .declined, .stopped, .skipped: break
      }
    }
    syncSnapshot(); schedule(); resumeWaiterIfSettled()
    return CorrectionOutcome(droppedWaitingIDs: dropped, stoppedRunningIDs: stopped, keptDone: kept,
      continuingIDs: ledger.ids.filter { ledger.state(for: $0)?.isFinished == false })
  }

  /// Returns when none of these jobs is at work any more, so that it is known what each of them did.
  public func settled(_ ids: Set<Int>) async {
    while ids.contains(where: { runningTasks[$0] != nil }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
  }
  /// What is being written right now.
  public var writing: Set<Int> {
    Set(inFlightKinds.keys.filter { id in inFlightKinds[id] == .tool && ledger.job(for: id).map(ConductorRules.isFocusJob) == false })
  }
  /// Open jobs that cannot go on without these.
  public func dependents(of ids: Set<Int>) -> Set<Int> {
    var found = ids
    while let next = ledger.ids.first(where: { id in
      !found.contains(id) && ledger.state(for: id)?.isFinished == false && ledger.job(for: id)?.needs.contains(where: found.contains) == true
    }) { found.insert(next) }
    return found.subtracting(ids)
  }

  // MARK: - Scheduling

  private func registerStreamedJob(
    _ planned: PlannedJob, request: String, mayStart: Bool, now: Date, timeZone: TimeZone,
    installedApps: [String], appAliases: [String: String], dateDetector: JobDateDetector
  ) {
    ledger.append(planned)
    guard mayStart else { return }
    if JobPlanValidator.isEarlyLookupSafe(planned, request: request, dateDetector: dateDetector, now: now, timeZone: timeZone) {
      earlySafeIDs.insert(planned.id); syncSnapshot(); schedule()
    } else if let resolved = JobPlanValidator.isEarlyOpenAppSafe(planned, installedApps: installedApps, appAliases: appAliases) {
      let openJob = Job(id: planned.id, words: planned.job.words, goal: planned.job.goal,
        needs: planned.job.needs, after: planned.job.after, work: .tool(.openApp(resolved)))
      _ = ledger.replace(planned.id, with: PlannedJob(openJob, wordIndices: planned.wordIndices), isInFlight: false)
      earlySafeIDs.insert(planned.id); syncSnapshot(); schedule()
    }
  }

  private func schedule() {
    guard !isStopped else { return }
    propagateSkips()
    guard !isHolding else { syncSnapshot(); resumeWaiterIfSettled(); return }
    let orderedIDs = ledger.ids
    for id in orderedIDs {
      guard ledger.state(for: id) == .waiting, runningTasks[id] == nil, let job = ledger.job(for: id) else { continue }
      guard splitConfirmed || earlySafeIDs.contains(id) else { continue }
      guard ConductorRules.dependenciesSatisfied(for: id, job: job, orderedIDs: orderedIDs, in: ledger) else { continue }
      let kind = laneKind(for: job.work)
      let resources = normalizedResources(for: job, kind: kind)
      if !lockedByHungJobs.isDisjoint(with: resources) {
        _ = ledger.markFailed(id, reason: "Needed resource is still busy after a stopped job did not return.")
        continue
      }
      guard inFlightKinds.values.count(where: { $0 == kind }) < limit(for: kind), heldResources.isDisjoint(with: resources) else { continue }
      startJob(id: id, job: job, kind: kind, resources: resources)
    }
    // Deadlock guard: nothing runs, no question open, yet waiting jobs remain -> fail them cleanly.
    if splitConfirmed, runningTasks.isEmpty, activeQuestion == nil {
      for id in ledger.ids where ledger.state(for: id) == .waiting {
        _ = ledger.markFailed(id, reason: "Could not run because required work or resources could not proceed.")
      }
    }
    maybeStartQuestionTimer(); syncSnapshot(); resumeWaiterIfSettled()
  }

  private func startJob(id: Int, job: Job, kind: LaneKind, resources: Set<JobResource>) {
    guard ledger.markRunning(id) else { return }
    heldByJob[id] = resources; heldResources.formUnion(resources); inFlightKinds[id] = kind
    let raw = ledger.doneResults()
    var results: [Int: String] = [:]
    for needID in job.needs { if let text = raw[needID] { results[needID] = JobWords.sanitizeResult(text, limit: limits.maxResultLength) } }
    let preparedJob = ConductorRules.prepareToolJob(job, results: results)
    let lane = self.lane(for: kind)
    // No strong `self` across `await lane.run`.
    let task = Task { @MainActor [weak self] in
      let ready: Bool = {
        guard let self else { return false }
        if Task.isCancelled || self.isStopped || self.ledger.state(for: id) != .running {
          self.handleSkippedBeforeLaunch(id: id); return false
        }
        return true
      }()
      guard ready else { return }
      let result = await lane.run(preparedJob, results: results)
      self?.handleCompletion(id: id, job: preparedJob, result: result)
    }
    runningTasks[id] = task
  }

  private func handleSkippedBeforeLaunch(id: Int) {
    disowned.remove(id)
    runningTasks.removeValue(forKey: id); correctedGraceTasks.removeValue(forKey: id)?.cancel()
    releaseResources(for: id)
    if ledger.state(for: id) == .running { _ = ledger.markStopped(id) }
    syncSnapshot(); if !isStopped { schedule() } else { resumeWaiterIfSettled() }
  }

  private func handleCompletion(id: Int, job: Job, result: JobResult) {
    runningTasks.removeValue(forKey: id); correctedGraceTasks.removeValue(forKey: id)?.cancel()
    releaseResources(for: id)
    if disowned.remove(id) != nil {
      syncSnapshot(); if isStopped { resumeWaiterIfSettled() } else { schedule() }
      return
    }
    if isStopped || ledger.state(for: id) == .stopped {
      switch result {
      case .done(let text, let proof):
        let safe = JobWords.sanitizeResult(text, limit: limits.maxResultLength)
        _ = ledger.recordLateDone(id, text: safe, proof: proof)
        if case .tool(.openApp(let app)) = job.work, !earlyOpenedApps.contains(app) { earlyOpenedApps.append(app) }
      case .unsure(let reason): _ = ledger.recordLateUnsure(id, reason: reason)
      default: break
      }
      syncSnapshot(); if !isStopped { schedule() } else { resumeWaiterIfSettled() }
      return
    }
    switch result {
    case .done(let text, let proof):
      let safe = JobWords.sanitizeResult(text, limit: limits.maxResultLength)
      if ledger.markDone(id, text: safe, proof: proof) {
        if ConductorRules.isFocusJob(job) { focusOrder.append(id) }
        if !splitConfirmed, case .tool(.openApp(let app)) = job.work, !earlyOpenedApps.contains(app) { earlyOpenedApps.append(app) }
      } else { _ = ledger.markUnsure(id, reason: "Result had no proof of completion.") }
    case .failed(let r): if !ledger.markFailed(id, reason: r) { _ = ledger.markUnsure(id, reason: r) }
    case .unsure(let r): _ = ledger.markUnsure(id, reason: r)
    case .declined: if !ledger.markDeclined(id) { _ = ledger.markUnsure(id, reason: "Declined after state change.") }
    case .stopped: if !ledger.markStopped(id) { _ = ledger.markUnsure(id, reason: "Stopped after state change.") }
    case .needsPage(let r):
      if !splitConfirmed { pendingPromotions[id] = .page(r) }
      else if !ledger.promoteToPage(id, reason: r) { _ = ledger.markFailed(id, reason: "Cannot switch to page: \(r)") }
    case .needsScreen(let r):
      if !splitConfirmed { pendingPromotions[id] = .screen(r) }
      else if !ledger.promoteToScreen(id, reason: r) { _ = ledger.markFailed(id, reason: "Cannot switch to screen: \(r)") }
    }
    syncSnapshot(); schedule()
  }

  private func applyPendingPromotions() {
    let pending = pendingPromotions; pendingPromotions.removeAll()
    for (id, promo) in pending {
      switch promo {
      case .page(let r): if !ledger.promoteToPage(id, reason: r) { _ = ledger.markFailed(id, reason: "Cannot switch to page: \(r)") }
      case .screen(let r): if !ledger.promoteToScreen(id, reason: r) { _ = ledger.markFailed(id, reason: "Cannot switch to screen: \(r)") }
      }
    }
  }

  private func abortWholeImmediately(reason: String) -> ConductorRunResult {
    let earlyRes = ledger.doneResults().mapValues { JobWords.sanitizeResult($0, limit: limits.maxResultLength) }
    let opened = earlyOpenedApps
    finalOutcome = .whole(reason: reason, earlyResults: earlyRes, earlyOpenedApps: opened)
    isStopped = true; questionQueue.removeAll(); activeQuestion = nil
    cancelQuestionTimer(); streamTask?.cancel(); showTask?.cancel()
    for task in correctedGraceTasks.values { task.cancel() }; correctedGraceTasks.removeAll()
    for id in ledger.ids { _ = ledger.markStopped(id) }
    for task in runningTasks.values { task.cancel() }
    syncSnapshot(); cleanup()
    return .whole(reason: reason, earlyResults: earlyRes, earlyOpenedApps: opened, snapshot: snapshot)
  }

  private func startStopGraceTimerIfNeeded() {
    guard !runningTasks.isEmpty, stopGraceTask == nil, !graceExpired else { return }
    let clock = self.clock, grace = limits.stopGraceDuration
    stopGraceTask = Task { [weak self] in
      do { try await clock.sleep(for: grace) } catch { return }
      await MainActor.run { [weak self] in
        guard let self, !Task.isCancelled else { return }
        self.graceExpired = true
        for (id, kind) in self.inFlightKinds {
          if kind == .lookup { _ = self.ledger.markStopped(id) }
          else { _ = self.ledger.recordLateUnsure(id, reason: "Did not return within stop grace period.") }
        }
        self.syncSnapshot(); self.resumeWaiterIfSettled(force: true)
      }
    }
  }

  private func startCorrectedGraceTimer(for id: Int) {
    correctedGraceTasks.removeValue(forKey: id)?.cancel()
    let clock = self.clock, grace = limits.stopGraceDuration
    correctedGraceTasks[id] = Task { [weak self] in
      do { try await clock.sleep(for: grace) } catch { return }
      await MainActor.run { [weak self] in
        guard let self, !Task.isCancelled else { return }
        self.correctedGraceTasks.removeValue(forKey: id)
        guard self.runningTasks[id] != nil else { return }
        _ = self.ledger.recordLateUnsure(id, reason: "Did not return within grace period.")
        if let held = self.heldByJob[id] { self.lockedByHungJobs.formUnion(held) }
        self.runningTasks.removeValue(forKey: id); self.inFlightKinds.removeValue(forKey: id)
        self.syncSnapshot(); self.schedule()
      }
    }
  }

  private func restoreFrontJobIfNeeded() async {
    guard !isStopped, !graceExpired else { return }
    let targetID = ledger.ids.last { id in
      !droppedIDs.contains(id) && (ledger.job(for: id).map(ConductorRules.isFocusJob) ?? false) && {
        if case .done = ledger.state(for: id) { return true } else { return false }
      }()
    }
    guard let targetID, focusOrder.count > 1, focusOrder.last != targetID, let job = ledger.job(for: targetID) else { return }
    let lane = self.lane(for: laneKind(for: job.work)), clock = self.clock, timeout = limits.showTimeout
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      var resumed = false
      let finish: @MainActor () -> Void = {
        guard !resumed else { return }
        resumed = true
        cont.resume()
      }
      let task = Task { [weak self] in
        await lane.show(job)
        await MainActor.run { [weak self] in
          guard let self, !Task.isCancelled, !self.isStopped else { finish(); return }
          self.restoredFrontJobID = targetID
          finish()
        }
      }
      showTask = task
      Task {
        do { try await clock.sleep(for: timeout) } catch { return }
        task.cancel()
        await MainActor.run { finish() }
      }
    }
    showTask = nil
  }

  private func maybeStartQuestionTimer() {
    guard !isStopped, splitConfirmed, runningTasks.isEmpty, let active = activeQuestion, questionTimerTask == nil else {
      if !runningTasks.isEmpty || activeQuestion == nil { cancelQuestionTimer() }; return
    }
    let activeID = active.jobID, clock = self.clock, timeout = limits.questionTimeout
    questionTimerTask = Task { [weak self] in
      do { try await clock.sleep(for: timeout) } catch { return }
      await MainActor.run { [weak self] in
        guard let self, !Task.isCancelled, !self.isStopped, self.activeQuestion?.jobID == activeID else { return }
        self.questionTimerTask = nil
        if case .asking(let q) = self.ledger.state(for: activeID) {
          _ = self.ledger.markFailed(activeID, reason: "I needed to know: \(q)")
        }
        self.advanceQuestionQueue(); self.propagateSkips(); self.syncSnapshot(); self.schedule()
      }
    }
  }

  private func waitForSettlement() async {
    guard !graceExpired else { return }
    if isStopped { await waitForInFlightOrGrace(); return }
    if !isAllSettled() { await withCheckedContinuation { finishWaiter = $0 } }
    if isStopped && !graceExpired { await waitForInFlightOrGrace() }
  }
  private func waitForInFlightOrGrace() async {
    guard !runningTasks.isEmpty, !graceExpired else { return }
    startStopGraceTimerIfNeeded()
    await withCheckedContinuation { cont in if runningTasks.isEmpty || graceExpired { cont.resume() } else { finishWaiter = cont } }
    stopGraceTask?.cancel(); stopGraceTask = nil
  }
  private func propagateSkips() {
    let ordered = ledger.ids; var changed = true
    while changed {
      changed = false
      for (idx, id) in ordered.enumerated() {
        guard let state = ledger.state(for: id), !state.isFinished, let job = ledger.job(for: id),
          let reason = ConductorRules.skipReason(for: id, job: job, index: idx, ordered: ordered, in: ledger)
        else { continue }
        removeQuestion(jobID: id); if ledger.markSkipped(id, reason: reason) { changed = true }
      }
    }
  }
  private func cancelQuestionTimer() { questionTimerTask?.cancel(); questionTimerTask = nil }
  private func isAllSettled() -> Bool { runningTasks.isEmpty && (isStopped || !isExpectingMore && ledger.ids.allSatisfy { ledger.state(for: $0)?.isFinished == true }) }
  private func resumeWaiterIfSettled(force: Bool = false) {
    guard (force || isAllSettled()), let waiter = finishWaiter else { return }; finishWaiter = nil; waiter.resume()
  }
  private func laneKind(for work: JobWork) -> LaneKind {
    switch work { case .tool: .tool; case .lookup: .lookup; case .page: .page; case .screen: .screen }
  }
  private func lane(for kind: LaneKind) -> any JobLane {
    switch kind { case .tool: toolLane; case .lookup: lookupLane; case .page: pageLane; case .screen: screenLane }
  }
  private func limit(for kind: LaneKind) -> Int {
    switch kind { case .tool: limits.maxTools; case .lookup: limits.maxLookups; case .page: limits.maxPages; case .screen: limits.maxScreen }
  }
  private func normalizedResources(for job: Job, kind: LaneKind) -> Set<JobResource> {
    var out: Set<JobResource> = []
    for res in lane(for: kind).resources(for: job) { if case .app(let n) = res { out.insert(.app(n.lowercased())) } else { out.insert(res) } }
    if kind == .screen { out.insert(.screen) }; return out
  }
  private func releaseResources(for id: Int) {
    inFlightKinds.removeValue(forKey: id)
    if let held = heldByJob.removeValue(forKey: id) { heldResources.subtract(held) }
  }
  private func enqueueQuestion(_ q: ConductorQuestion) {
    if activeQuestion == nil { activeQuestion = q; onQuestion?(q) }
    else if !questionQueue.contains(where: { $0.jobID == q.jobID }) { questionQueue.append(q) }
  }
  private func advanceQuestionQueue() {
    cancelQuestionTimer()
    activeQuestion = questionQueue.isEmpty ? nil : questionQueue.removeFirst()
    if let activeQuestion { onQuestion?(activeQuestion) }
  }
  private func removeQuestion(jobID: Int) {
    questionQueue.removeAll { $0.jobID == jobID }
    if activeQuestion?.jobID == jobID { advanceQuestionQueue() }
  }
  private func syncSnapshot() { snapshot = ledger.snapshot() }
  private func cleanup() {
    cancelQuestionTimer(); stopGraceTask?.cancel(); stopGraceTask = nil
    for t in correctedGraceTasks.values { t.cancel() }; correctedGraceTasks.removeAll()
    streamTask?.cancel(); streamTask = nil; showTask?.cancel(); showTask = nil
    questionQueue.removeAll(); activeQuestion = nil; isRunning = false; resumeWaiterIfSettled()
  }
}
