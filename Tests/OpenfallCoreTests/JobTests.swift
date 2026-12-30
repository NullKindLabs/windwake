import Foundation
import OpenfallCore
import Synchronization

/// Streams a canned split response in caller-chosen byte chunk sizes for deterministic tests.
public struct ScriptedSplitModel: Sendable {
  public let payload: Data
  public let chunkSizes: [Int]
  public init(_ text: String, chunkSizes: [Int] = []) {
    self.payload = Data(text.utf8); self.chunkSizes = chunkSizes
  }
  public func stream() -> AsyncThrowingStream<Data, Error> {
    let payload = self.payload, sizes = self.chunkSizes
    return AsyncThrowingStream { cont in
      var offset = 0, i = 0
      while offset < payload.count {
        let size = sizes.isEmpty ? payload.count : max(1, sizes[i % sizes.count])
        let end = min(payload.count, offset + size)
        cont.yield(Data(payload[offset..<end])); offset = end; i += 1
      }
      cont.finish()
    }
  }
}

/// Deterministic barrier clock for stop-grace, show, and question timeouts (zero real sleeps).
@MainActor final class ManualClock: ConductorClock {
  struct Waiter { let duration: Duration; let cont: CheckedContinuation<Void, Error> }
  private(set) var waiters: [Waiter] = []
  private var sleepWaiters: [CheckedContinuation<Void, Never>] = []

  func sleep(for duration: Duration) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        waiters.append(Waiter(duration: duration, cont: cont))
        if let w = sleepWaiters.popLast() { w.resume() }
      }
    } onCancel: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let items = self.waiters; self.waiters.removeAll()
        for w in items { w.cont.resume(throwing: CancellationError()) }
      }
    }
  }
  func waitForSleep(count: Int = 1) async {
    while waiters.count < count {
      await withCheckedContinuation { sleepWaiters.append($0) }
    }
  }
  func fireNext() {
    guard !waiters.isEmpty else { fatalError("No pending clock waiter") }
    waiters.removeFirst().cont.resume()
  }
}

/// Hand-released fake lane with explicit barriers for start, completion, and show.
@MainActor final class FakeJobLane: JobLane {
  struct Pending { let job: Job; let results: [Int: String]; let cont: CheckedContinuation<JobResult, Never> }
  let name: String
  var resourceProvider: @MainActor (Job) -> Set<JobResource> = { _ in [] }
  var showBlocks = false
  private(set) var started: [Int] = [], startedJobs: [Job] = [], shownIDs: [Int] = []
  private(set) var receivedResults: [Int: [Int: String]] = [:]
  private(set) var pending: [Int: Pending] = [:]
  private var startWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
  private var showWaiters: [CheckedContinuation<Void, Never>] = []
  private var finishWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
  private var finishedIDs: Set<Int> = []
  private var autoReplies: [Int: JobResult] = [:]

  init(_ name: String) { self.name = name }
  func resources(for job: Job) -> Set<JobResource> { resourceProvider(job) }
  func setAutoReply(for id: Int, _ result: JobResult) { autoReplies[id] = result }

  func show(_ job: Job) async {
    shownIDs.append(job.id)
    if let w = showWaiters.popLast() { w.resume() }
    if showBlocks {
      await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
    }
  }
  func waitForShow() async {
    if !shownIDs.isEmpty { return }
    await withCheckedContinuation { showWaiters.append($0) }
  }

  func run(_ job: Job, results: [Int: String]) async -> JobResult {
    started.append(job.id); startedJobs.append(job); receivedResults[job.id] = results
    if let w = startWaiters.removeValue(forKey: job.id) { w.resume() }
    let res: JobResult
    if let auto = autoReplies.removeValue(forKey: job.id) { res = auto }
    else { res = await withCheckedContinuation { pending[job.id] = Pending(job: job, results: results, cont: $0) } }
    finishedIDs.insert(job.id)
    if let w = finishWaiters.removeValue(forKey: job.id) { w.resume() }
    return res
  }

  func waitForStart(_ id: Int) async {
    if started.contains(id) { return }
    await withCheckedContinuation { startWaiters[id] = $0 }
  }
  func waitForLaneReturn(_ id: Int) async {
    if finishedIDs.contains(id) { return }
    await withCheckedContinuation { finishWaiters[id] = $0 }
  }
  func finish(_ id: Int, with result: JobResult) {
    guard let p = pending.removeValue(forKey: id) else { fatalError("\(name): job \(id) not pending") }
    p.cont.resume(returning: result)
  }
  func finishIfPending(_ id: Int, with result: JobResult) {
    if let p = pending.removeValue(forKey: id) { p.cont.resume(returning: result) }
  }
}

@MainActor struct JobTests {
  let tz = TimeZone(secondsFromGMT: 0)!
  var now: Date {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    return cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 10, minute: 0))!
  }
  func makeLanes() -> (FakeJobLane, FakeJobLane, FakeJobLane, FakeJobLane) {
    (FakeJobLane("tool"), FakeJobLane("lookup"), FakeJobLane("page"), FakeJobLane("screen"))
  }

  private final class TestWatchdog: Sendable {
    private struct State: Sendable { var currentName = "starting"; var stopped = false }
    private let state = Mutex(State())

    func set(_ name: String) {
      state.withLock { $0.currentName = name }
      FileHandle.standardError.write(Data("[JobTests] \(name)\n".utf8))
    }

    func start(timeoutSeconds: TimeInterval = 20) {
      Thread { [weak self] in
        var elapsed: TimeInterval = 0
        while elapsed < timeoutSeconds {
          Thread.sleep(forTimeInterval: 0.25)
          elapsed += 0.25
          guard let self else { return }
          if self.state.withLock({ $0.stopped }) { return }
        }
        guard let self else { return }
        let name = self.state.withLock { $0.currentName }
        FileHandle.standardError.write(Data("[JobTests] WATCHDOG TIMEOUT after \(Int(timeoutSeconds))s in: \(name)\n".utf8))
        exit(2)
      }.start()
    }

    func stop() {
      state.withLock { $0.stopped = true }
    }
  }

  func all() async {
    let watchdog = TestWatchdog()
    watchdog.start(timeoutSeconds: 20)
    defer { watchdog.stop() }
    func step(_ name: String, _ body: () async -> Void) async {
      watchdog.set(name)
      await body()
    }
    await step("symbolsAndPromptBudget") { symbolsAndPromptBudget() }
    await step("wholeReturnsImmediatelyWithoutWaiting") { await wholeReturnsImmediatelyWithoutWaiting() }
    await step("earlyLookupAndOpenAppStreaming") { await earlyLookupAndOpenAppStreaming() }
    await step("lateDoneWithProofKeptAfterStopAndCorrect") { await lateDoneWithProofKeptAfterStopAndCorrect() }
    await step("stopGraceExpiresWithNoFurtherWait") { await stopGraceExpiresWithNoFurtherWait() }
    await step("correctedHungJobKeepsResourcesLocked") { await correctedHungJobKeepsResourcesLocked() }
    await step("needsPageThenNeedsScreenOnceEach") { await needsPageThenNeedsScreenOnceEach() }
    await step("cancelBeforeLaunchNeverEntersLane") { await cancelBeforeLaunchNeverEntersLane() }
    await step("questionTimerAdvancesToNextQuestion") { await questionTimerAdvancesToNextQuestion() }
    await step("appendReplaceAndDeadlockGuard") { await appendReplaceAndDeadlockGuard() }
    await step("showTimeoutLimit") { await showTimeoutLimit() }
    await step("JobScenarioTests") { await JobScenarioTests().all() }
  }

  private func symbolsAndPromptBudget() {
    // Fault 10: preserve symbols while stripping edge sentence punctuation.
    let w = JobWords("Email anna@example.com about $50, 30% off C++ at 3:30!")
    let texts = w.tokens.map(\.text)
    expect(texts.contains("anna@example.com") && texts.contains("$50") && texts.contains("30%"))
    expect(texts.contains("C++") && texts.contains("3:30"))
    // Faults 11, 13, 14: prompt stays under ~700 tokens and carries Request + Done already.
    expect(JobPrompt.system.count < 2600, "System prompt too large: \(JobPrompt.system.count)")
    let user = JobPrompt.user(request: "Open Notes and find weather", now: now, timeZone: tz, apps: ["Notes"], done: [1, 2])
    expect(user.contains("Request: Open Notes and find weather"))
    expect(user.contains("Done already: words 1-2"))
    expect(user.contains("Words: 1:Open 2:Notes"))
    expect(user.contains("Next days: "))
  }

  private func wholeReturnsImmediatelyWithoutWaiting() async {
    // Fault 15: {"whole":true} returns immediately without waiting for an in-flight lookup.
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    var cont: AsyncThrowingStream<Data, Error>.Continuation!
    let stream = AsyncThrowingStream<Data, Error> { cont = $0 }
    let task = Task {
      await conductor.runStreaming(request: "weather Rome and open Notes", stream: stream, now: now, timeZone: tz, installedApps: ["Notes"])
    }
    cont.yield(Data("{\"id\":1,\"w\":\"1-2\",\"q\":\"weather Rome\"}\n".utf8))
    await lookup.waitForStart(1)
    cont.yield(Data("{\"whole\":true}\n".utf8))
    let result = await task.value
    guard case .whole(let reason, _, _, _) = result else { fatalError("Expected immediate .whole") }
    expect(reason.contains("whole"))
    expect(lookup.pending[1] != nil, "Lookup was still pending when .whole returned immediately")
    lookup.finish(1, with: .stopped)
  }

  private func earlyLookupAndOpenAppStreaming() async {
    // Fault 16: line-by-line stream starts safe lookup and installed openApp early; .whole reports opened app.
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    var cont: AsyncThrowingStream<Data, Error>.Continuation!
    let stream = AsyncThrowingStream<Data, Error> { cont = $0 }
    let task = Task {
      await conductor.runStreaming(request: "open Notes weather Rome", stream: stream, now: now, timeZone: tz, installedApps: ["Notes"])
    }
    cont.yield(Data("{\"id\":1,\"w\":\"1-2\",\"t\":\"openApp\",\"app\":\"Notes\"}\n".utf8))
    await tool.waitForStart(1)
    tool.finish(1, with: .done(text: "Opened Notes", proof: "front"))
    cont.yield(Data("{\"id\":2,\"w\":\"3-4\",\"q\":\"weather Rome\"}\n".utf8))
    await lookup.waitForStart(2)
    lookup.finish(2, with: .done(text: "Sunny", proof: "api"))
    cont.yield(Data("{\"whole\":true}\n".utf8))
    let result = await task.value
    guard case .whole(_, let early, let opened, _) = result else { fatalError("Expected .whole") }
    expect(early[2] == "Sunny" && opened == ["Notes"])
  }

  private func lateDoneWithProofKeptAfterStopAndCorrect() async {
    // Fault 17: late .done with proof is recorded, while dependents still do not start.
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "open Notes", goal: "open Notes", work: .tool(.openApp("Notes")))),
        PlannedJob(Job(id: 2, words: "write note", goal: "write note", needs: [1], work: .tool(.note(title: "n", body: "{{1}}")))),
      ])
    }
    await tool.waitForStart(1)
    _ = conductor.correct(jobIDs: [1])
    tool.finish(1, with: .done(text: "Opened Notes", proof: "running"))
    let snap = await task.value
    if case .done(let text, _) = snap.entries.first(where: { $0.id == 1 })?.state {
      expect(text == "Opened Notes")
    } else { fatalError("Late done with proof must be kept") }
    expect(!tool.started.contains(2), "Dependent job must not start after correction")
  }

  private func stopGraceExpiresWithNoFurtherWait() async {
    // Fault 18: stop grace expires once; run returns immediately with effect unsure and lookup stopped.
    let clock = ManualClock()
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(
      toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen,
      limits: ConductorLimits(stopGraceDuration: .seconds(5)), clock: clock)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "write note", goal: "write note", work: .tool(.note(title: "n", body: "b")))),
        PlannedJob(Job(id: 2, words: "find weather", goal: "find weather", work: .lookup(query: "weather"))),
      ])
    }
    await tool.waitForStart(1); await lookup.waitForStart(2)
    conductor.stop()
    await clock.waitForSleep()
    clock.fireNext()
    let snap = await task.value
    if case .unsure = snap.entries.first(where: { $0.id == 1 })?.state {} else { fatalError("Hung tool must be unsure") }
    if case .stopped = snap.entries.first(where: { $0.id == 2 })?.state {} else { fatalError("Hung lookup must be stopped") }
  }

  private func correctedHungJobKeepsResourcesLocked() async {
    // Faults 18 & 19: corrected hung job keeps its resource locked and fails conflicting waiting job.
    let clock = ManualClock()
    let (tool, lookup, page, screen) = makeLanes()
    tool.resourceProvider = { _ in [.app("Notes")] }
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen, clock: clock)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "note 1", goal: "note 1", work: .tool(.note(title: "1", body: "a")))),
        PlannedJob(Job(id: 2, words: "note 2", goal: "note 2", work: .tool(.note(title: "2", body: "b")))),
      ])
    }
    await tool.waitForStart(1)
    _ = conductor.correct(jobIDs: [1])
    await clock.waitForSleep()
    clock.fireNext()
    let snap = await task.value
    if case .unsure = snap.entries.first(where: { $0.id == 1 })?.state {} else { fatalError("Hung corrected job must be unsure") }
    if case .failed(let r) = snap.entries.first(where: { $0.id == 2 })?.state {
      expect(r.contains("busy"))
    } else { fatalError("Job needing locked resource must fail cleanly") }
  }

  private func needsPageThenNeedsScreenOnceEach() async {
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    let task = Task {
      await conductor.run([PlannedJob(Job(id: 1, words: "find price", goal: "find price", work: .lookup(query: "price")))])
    }
    await lookup.waitForStart(1)
    lookup.finish(1, with: .needsPage("live site"))
    await page.waitForStart(1)
    page.finish(1, with: .needsScreen("sign-in"))
    await screen.waitForStart(1)
    screen.finish(1, with: .done(text: "$99", proof: "visible"))
    let snap = await task.value
    expect(snap.entries[0].promotedToPage && snap.entries[0].promotedToScreen)
    if case .done(let text, _) = snap.entries[0].state { expect(text == "$99") } else { fatalError("Expected done") }
  }

  private func cancelBeforeLaunchNeverEntersLane() async {
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    // Inside job 2's resources(for:) callback, job 1's Task was already created in startJob()
    // but has not yet executed on @MainActor, so stop() cancels job 1 before it enters lane.run.
    tool.resourceProvider = { job in
      if job.id == 2 { conductor.stop() }
      return []
    }
    let snap = await conductor.run([
      PlannedJob(Job(id: 1, words: "open Notes", goal: "open Notes", work: .tool(.openApp("Notes")))),
      PlannedJob(Job(id: 2, words: "open Calendar", goal: "open Calendar", work: .tool(.openApp("Calendar")))),
    ])
    expect(tool.started.isEmpty, "Cancelled before launch must never call lane.run")
    if case .stopped = snap.entries[0].state {} else { fatalError("Expected stopped") }
  }

  private func questionTimerAdvancesToNextQuestion() async {
    // Fault 20: question timer fails only active question, skips its dependents, moves to next.
    let clock = ManualClock()
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen, clock: clock)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "first", goal: "first", work: .screen), ask: "Which first?"),
        PlannedJob(Job(id: 2, words: "dep", goal: "dep", needs: [1], work: .tool(.note(title: "d", body: "{{1}}")))),
        PlannedJob(Job(id: 3, words: "second", goal: "second", work: .screen), ask: "Which second?"),
      ])
    }
    await clock.waitForSleep(count: 1)
    clock.fireNext()
    await clock.waitForSleep(count: 1)
    expect(conductor.activeQuestion?.jobID == 3)
    clock.fireNext()
    let snap = await task.value
    if case .failed = snap.entries.first(where: { $0.id == 1 })?.state {} else { fatalError("Q1 must fail") }
    if case .skipped = snap.entries.first(where: { $0.id == 2 })?.state {} else { fatalError("Dep must skip") }
    if case .failed = snap.entries.first(where: { $0.id == 3 })?.state {} else { fatalError("Q3 must fail") }
  }

  private func appendReplaceAndDeadlockGuard() async {
    // Fault 24: append and replace during a run; Fault 22: deadlock guard fails stuck waiting jobs.
    let (tool, lookup, page, screen) = makeLanes()
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "open Notes", goal: "open Notes", work: .tool(.openApp("Notes")))),
        PlannedJob(Job(id: 2, words: "bad", goal: "bad", after: [1], work: .tool(.openApp("Calendar")))),
      ])
    }
    await tool.waitForStart(1)
    expect(conductor.replace(jobID: 2, with: PlannedJob(Job(id: 2, words: "replaced", goal: "replaced", work: .lookup(query: "replaced")))))
    conductor.append([PlannedJob(Job(id: 3, words: "appended", goal: "appended", work: .lookup(query: "appended")))])
    await lookup.waitForStart(2); await lookup.waitForStart(3)
    tool.finish(1, with: .done(text: "ok", proof: "p"))
    lookup.finish(2, with: .done(text: "r2", proof: "p"))
    lookup.finish(3, with: .done(text: "r3", proof: "p"))
    let snap = await task.value
    expect(snap.entries.count == 3 && snap.isFinished)
  }

  private func showTimeoutLimit() async {
    // Fault 23: hung lane.show() returns when showTimeout fires.
    let clock = ManualClock()
    let (tool, lookup, page, screen) = makeLanes()
    tool.showBlocks = true
    let conductor = Conductor(
      toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen,
      limits: ConductorLimits(showTimeout: .seconds(3)), clock: clock)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "open Calendar", goal: "open Calendar", work: .tool(.openApp("Calendar")))),
        PlannedJob(Job(id: 2, words: "open Notes", goal: "open Notes", work: .tool(.openApp("Notes")))),
      ])
    }
    await tool.waitForStart(1); await tool.waitForStart(2)
    tool.finish(2, with: .done(text: "Notes", proof: "p"))
    tool.finish(1, with: .done(text: "Calendar", proof: "p"))
    await tool.waitForShow()
    await clock.waitForSleep()
    clock.fireNext()
    let snap = await task.value
    expect(snap.isFinished && tool.shownIDs == [2])
  }
}
