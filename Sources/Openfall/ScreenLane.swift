import Foundation
import OpenfallCore

@MainActor protocol ScreenWorker: AnyObject {
  var requestRecords: [AgentRequestRecord] { get }
  func runPart(_ part: ChainPart, brain: any AgentBrain) async -> PartEnding
}

extension AgentLoop: ScreenWorker {}

/// What one screen job may use and where it clearly begins, worked out from the user's own words.
struct ScreenJobContext {
  var granted: [String] = []
  var sites: [KnownSite] = []
  var opening: KnownSite?
  var already: [String] = []
}

/// Runs `.screen` jobs through `AgentLoop.runPart(_:brain:)`, reporting each model request record.
@MainActor final class ScreenLane: JobLane {
  private let worker: any ScreenWorker
  private let brain: () -> (any AgentBrain)?
  private let context: (Job) -> ScreenJobContext
  private let browserProfile: () -> String?
  private let onModelCall: ModelCallReport?
  private let onLaneTime: LaneTimeReport?

  init(
    worker: any ScreenWorker,
    brain: @escaping () -> (any AgentBrain)?,
    context: @escaping (Job) -> ScreenJobContext = { _ in ScreenJobContext() },
    browserProfile: @escaping () -> String? = { nil },
    onModelCall: ModelCallReport? = nil,
    onLaneTime: LaneTimeReport? = nil
  ) {
    self.worker = worker; self.brain = brain; self.context = context
    self.browserProfile = browserProfile
    self.onModelCall = onModelCall; self.onLaneTime = onLaneTime
  }

  func resources(for job: Job) -> Set<JobResource> {
    var set: Set<JobResource> = [.screen]
    if let profile = browserProfile(), !profile.isEmpty { set.insert(.browserProfile(profile)) }
    return set
  }

  func run(_ job: Job, results: [Int: String]) async -> JobResult {
    let laneStart = ContinuousClock.now
    defer { onLaneTime?("screen", Self.seconds(since: laneStart)) }
    if Task.isCancelled { return .stopped }
    guard let brain = brain() else { return .failed("Choose an AI provider and model in Settings → AI first.") }
    let context = context(job)
    let part = ChainPart(
      id: job.id, goal: job.goal, words: job.words, granted: context.granted,
      sites: context.sites, opening: context.opening, results: results, already: context.already)
    let beforeCount = worker.requestRecords.count
    let ending = await worker.runPart(part, brain: brain)
    let records = worker.requestRecords
    let slice = records.count >= beforeCount ? records[beforeCount...] : records[...]
    for rec in slice {
      onModelCall?(rec.reason.label, rec.totalSeconds, rec.tokens)
    }
    switch ending {
    case .finished(let text): return .done(text: text, proof: "Completed on screen.")
    case .unsure(let reason): return .unsure(reason)
    case .failed(let reason): return .failed(reason)
    case .declined: return .declined
    case .stopped: return .stopped
    }
  }

  private static func seconds(since start: ContinuousClock.Instant) -> Double {
    let e = ContinuousClock.now - start
    return Double(e.components.seconds) + Double(e.components.attoseconds) / 1e18
  }
}
