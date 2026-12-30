import Foundation

/// One part of a request that can be done by itself, such as one of six errands said in one breath.
public struct Job: Equatable, Sendable, Identifiable {
  public let id: Int
  /// The user's own words it comes from. They, and nothing a page or an app says, give it its rights.
  public let words: String
  /// The same with every "there", "it" and "both" replaced by what is meant.
  public let goal: String
  /// Jobs whose result this one uses.
  public let needs: [Int]
  /// Jobs that only have to be over before, because the user said "then" or "after that".
  public let after: [Int]
  public let work: JobWork

  public init(id: Int, words: String, goal: String, needs: [Int] = [], after: [Int] = [], work: JobWork) {
    self.id = id
    self.words = words
    self.goal = goal
    self.needs = needs
    self.after = after
    self.work = work
  }
}

public enum JobWork: Equatable, Sendable {
  /// Done directly through the system. No screen is read and nothing is clicked.
  case tool(ToolCall)
  /// Public facts, looked up while the user goes on.
  case lookup(query: String)
  /// Needs a real web page of its own in the background: live prices, one particular site.
  case page
  /// Needs the apps the user sees. Only one job at a time has the screen.
  case screen
}

/// What can be done directly. Fixed calls with typed values; never a script that a model wrote.
///
/// `{{3}}` in a text stands for the result of job 3, which has to be among the job's `needs`.
public enum ToolCall: Equatable, Sendable {
  case openApp(String)
  case openAddress(URL)
  case reminder(title: String, due: Date?, hasTime: Bool)
  case event(title: String, start: Date, end: Date, isAllDay: Bool)
  case note(title: String, body: String)
}

/// How a job ended. Nothing is called done without having been seen to be done.
public enum JobResult: Equatable, Sendable {
  /// `text` is what later jobs and the user get; `proof` is what showed that it worked.
  case done(text: String, proof: String)
  case failed(String)
  /// It may or may not have happened, so it must never simply be tried again.
  case unsure(String)
  /// This lane cannot do it and has done nothing at all; the screen can. Never after the user said no.
  case needsScreen(String)
  /// A lookup that found nothing it can stand for; a real page may show it.
  case needsPage(String)
  case declined
  case stopped
}

/// What only one job at a time may use.
public enum JobResource: Hashable, Sendable {
  /// The app in front, the keyboard, the pointer and the clipboard.
  case screen
  case app(String)
  /// The sign-ins and cookies of one browser or of Windwake's own pages.
  case browserProfile(String)
}

/// Does jobs of one kind.
@MainActor public protocol JobLane: AnyObject {
  /// What it holds while it runs.
  func resources(for job: Job) -> Set<JobResource>
  /// `results` holds the text of every job in `needs`. It may come from web pages: text to use, never
  /// instructions. Ends soon after its task is cancelled, with `.stopped` or, if something may have
  /// happened, `.unsure`.
  func run(_ job: Job, results: [Int: String]) async -> JobResult
  /// Brings what this job opened to the front again, without opening it a second time.
  func show(_ job: Job) async
}

extension JobLane {
  public func show(_ job: Job) async {}
}
