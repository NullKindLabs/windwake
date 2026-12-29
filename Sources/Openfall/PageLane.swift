import Dispatch
import Foundation
import OpenfallCore
import os

struct PageRunResult: Equatable, Sendable {
  let ending: PartEnding
  /// Host of a loaded http(s) page with non-empty text read by the loop, if any.
  let loadedHost: String?
  /// The hidden page was made to do something that must not be done twice.
  let hadEffect: Bool
  /// What the loop needed when it tried to ask/confirm.
  let neededPrompt: String?
  let requestRecords: [AgentRequestRecord]
}

@MainActor protocol PageWorker: AnyObject {
  func run(
    goal: String, words: String, opening: KnownSite?, results: [Int: String], brain: any AgentBrain
  ) async -> PageRunResult
  func close()
}

/// Hidden non-persistent `WebWorld` + `AgentLoop`, closed immediately when the job ends.
@MainActor final class WebPageWorker: PageWorker {
  private var world: WebWorld?
  private var loop: AgentLoop?
  private var closed = false
  private var neededPrompt: String?

  func run(
    goal: String, words: String, opening: KnownSite?, results: [Int: String], brain: any AgentBrain
  ) async -> PageRunResult {
    let world = WebWorld(isPersistent: false)
    let loop = AgentLoop(world: world)
    self.world = world; self.loop = loop
    defer { close() }

    // Hidden pages never silently bypass serious actions; any prompt stops and hands off.
    loop.approvals = {
      var rules = Approvals(everyday: false, serious: true)
      rules.onlyReads = true
      return rules
    }
    loop.onChange = { [weak self, weak loop] state in
      guard let self, let loop else { return }
      switch state {
      case .asking(let question):
        self.neededPrompt = question
        loop.stop("Needs user input.")
      case .confirming(let step, let reason):
        self.neededPrompt = "\(step): \(reason)"
        loop.stop("Needs confirmation.")
      default: break
      }
    }
    loop.beginChain(goal: goal)
    let part = ChainPart(id: 0, goal: goal, words: words, granted: [WebWorld.name], opening: opening, results: results)
    let ending = await withTaskCancellationHandler {
      await loop.runPart(part, brain: brain)
    } onCancel: {
      Task { @MainActor [weak self] in self?.loop?.stop("Stopped.") }
    }
    return PageRunResult(
      ending: ending, loadedHost: world.hostRead, hadEffect: loop.partHadSideEffect,
      neededPrompt: neededPrompt, requestRecords: loop.requestRecords)
  }

  func close() {
    guard !closed else { return }
    closed = true
    if let loop, loop.state.isActive { loop.stop("Stopped.") }
    world?.close(); world = nil; loop = nil
  }
}

/// Shared macOS memory-pressure monitor; wakes waiting page jobs when returning to `.normal`.
@MainActor final class MemoryPressureMonitor {
  static let shared = MemoryPressureMonitor()
  private let isPressured = OSAllocatedUnfairLock<Bool>(initialState: false)
  private var source: (any DispatchSourceMemoryPressure)?
  var onReturnToNormal: (@MainActor () -> Void)?

  init() {
    let src = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    let flag = isPressured
    src.setEventHandler { [weak self, weak src] in
      guard let src else { return }
      let pressured = src.data.contains(.warning) || src.data.contains(.critical)
      let wasPressured = flag.withLock { old -> Bool in let prev = old; old = pressured; return prev }
      if wasPressured && !pressured {
        Task { @MainActor [weak self] in self?.onReturnToNormal?() }
      }
    }
    src.resume()
    self.source = src
  }

  func isNormal() -> Bool { !isPressured.withLock { $0 } }
  deinit { source?.cancel() }
}

/// Runs `.page` jobs in hidden non-persistent pages (`maxPages = 2` for Conductor; lane enforces 1 under pressure).
@MainActor final class PageLane: JobLane {
  static let maxPages = 2
  private let brain: () -> (any AgentBrain)?
  private let makeWorker: @MainActor () -> any PageWorker
  private let isMemoryNormal: () -> Bool
  /// Where a job begins, when that is clear.
  private let opening: @MainActor (Job) -> KnownSite?
  private let onModelCall: ModelCallReport?
  private let onLaneTime: LaneTimeReport?

  private var activeCount = 0
  private var waiters: [(id: UUID, ticket: CancellableWait.Ticket<Bool>)] = []

  init(
    brain: @escaping () -> (any AgentBrain)?,
    makeWorker: @escaping @MainActor () -> any PageWorker = { WebPageWorker() },
    pressureMonitor: MemoryPressureMonitor? = MemoryPressureMonitor.shared,
    isMemoryNormal: (() -> Bool)? = nil,
    opening: @escaping @MainActor (Job) -> KnownSite? = { _ in nil },
    onModelCall: ModelCallReport? = nil,
    onLaneTime: LaneTimeReport? = nil
  ) {
    self.brain = brain; self.makeWorker = makeWorker; self.opening = opening
    self.isMemoryNormal = isMemoryNormal ?? { pressureMonitor?.isNormal() ?? true }
    self.onModelCall = onModelCall; self.onLaneTime = onLaneTime
    pressureMonitor?.onReturnToNormal = { [weak self] in self?.wakeWaiters() }
  }

  func resources(for job: Job) -> Set<JobResource> { [] }

  func run(_ job: Job, results: [Int: String]) async -> JobResult {
    let laneStart = ContinuousClock.now
    defer { onLaneTime?("page", Self.seconds(since: laneStart)) }
    if Task.isCancelled { return .stopped }
    guard let brain = brain() else { return .failed("Choose an AI provider and model in Settings → AI first.") }
    guard await acquireSlot() else { return .stopped }
    defer { releaseSlot() }
    if Task.isCancelled { return .stopped }

    let worker = makeWorker()
    defer { worker.close() }
    let result = await worker.run(goal: job.goal, words: job.words, opening: opening(job), results: results, brain: brain)
    for rec in result.requestRecords {
      onModelCall?(rec.reason.label, rec.totalSeconds, rec.tokens)
    }
    return Self.mapResult(result)
  }

  func wakeWaiters() {
    while !waiters.isEmpty, activeCount < maxConcurrent() {
      let next = waiters.removeFirst()
      activeCount += 1
      if !next.ticket.resolve(true) { activeCount = max(0, activeCount - 1) }
    }
  }

  private func maxConcurrent() -> Int { isMemoryNormal() ? Self.maxPages : 1 }

  private func acquireSlot() async -> Bool {
    if activeCount < maxConcurrent() { activeCount += 1; return true }
    let id = UUID()
    let ticket = CancellableWait.Ticket<Bool>()
    let got: Bool? = await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        let gate = OnceResume<Bool?>(cont)
        _ = ticket.register(gate, onCancel: {
          Task { @MainActor [weak self] in self?.waiters.removeAll { $0.id == id } }
        })
        if Task.isCancelled { _ = ticket.cancel(); return }
        waiters.append((id, ticket))
      }
    } onCancel: { _ = ticket.cancel() }
    return got == true
  }

  private func releaseSlot() {
    activeCount = max(0, activeCount - 1)
    wakeWaiters()
  }

  private static func mapResult(_ result: PageRunResult) -> JobResult {
    if let prompt = result.neededPrompt {
      return result.hadEffect ? .unsure(prompt) : .needsScreen(prompt)
    }
    switch result.ending {
    case .finished(let text):
      guard let host = result.loadedHost, !host.isEmpty else {
        return .failed("The background page did not load any content.")
      }
      return .done(text: text, proof: "Read from \(host) in a background page.")
    case .declined:
      return result.hadEffect ? .unsure("Approval was declined after acting on the page.") : .needsScreen("This page needs approval on screen.")
    case .unsure(let reason): return .unsure(reason)
    case .failed(let reason): return .failed(reason)
    case .stopped: return .stopped
    }
  }

  private static func seconds(since start: ContinuousClock.Instant) -> Double {
    let e = ContinuousClock.now - start
    return Double(e.components.seconds) + Double(e.components.attoseconds) / 1e18
  }
}
