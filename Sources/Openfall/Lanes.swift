import Foundation
import OpenfallCore

/// One `JobLane` router handed to `Conductor`, dispatching each `JobWork` to its lane.
@MainActor final class Lanes: JobLane {
  let tool: ToolLane
  let lookup: LookupLane
  let page: PageLane
  let screen: ScreenLane

  init(tool: ToolLane, lookup: LookupLane, page: PageLane, screen: ScreenLane) {
    self.tool = tool; self.lookup = lookup; self.page = page; self.screen = screen
  }

  private func lane(for job: Job) -> any JobLane {
    switch job.work {
    case .tool: tool
    case .lookup: lookup
    case .page: page
    case .screen: screen
    }
  }

  func resources(for job: Job) -> Set<JobResource> {
    lane(for: job).resources(for: job)
  }

  func run(_ job: Job, results: [Int: String]) async -> JobResult {
    await lane(for: job).run(job, results: results)
  }

  func show(_ job: Job) async {
    await lane(for: job).show(job)
  }
}
