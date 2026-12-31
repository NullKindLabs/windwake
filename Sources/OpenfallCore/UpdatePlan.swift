import Foundation

/// When to look for a new version without being asked: a while after the start, then four times a day.
public enum UpdatePace {
  public static let interval: TimeInterval = 6 * 3600
  public static let afterStart: TimeInterval = 5 * 60
  /// Somebody is using Windwake just then.
  public static let whenBusy: TimeInterval = 10 * 60
  /// The Mac was asleep when it was time. Its network needs a moment.
  public static let afterWake: TimeInterval = 60

  /// `last` is the last time an answer came. After failures it is tried again sooner, but less and less often.
  public static func next(last: Date?, failures: Int, started: Date, now: Date) -> Date {
    let first = started.addingTimeInterval(afterStart)
    if failures > 0 { return max(first, now.addingTimeInterval(min(interval, 1800 * pow(2, Double(min(failures, 6) - 1))))) }
    // A clock that was set back must not put it off for years.
    guard let last, last <= now else { return max(first, now) }
    return max(first, last.addingTimeInterval(interval))
  }
}

/// What an update waits for, once the user has asked for it.
public enum UpdateHold: CaseIterable, Sendable {
  case task, agent, words, background, lesson, watch, download

  public var text: String {
    switch self {
    case .task: "your task is done"
    case .agent: "the coding agent is done"
    case .words: "you are done talking"
    case .background: "the background task is done"
    case .lesson: "you are done showing"
    case .watch: "no window is watched any more"
    case .download: "the download is done"
    }
  }
}

/// Nothing is interrupted: neither Windwake nor the user did anything for a few seconds.
public struct QuietMoment: Sendable {
  public static let enough: TimeInterval = 3
  private var since: Date?
  public init() {}

  public mutating func isHere(holds: Set<UpdateHold>, withoutInput: TimeInterval, now: Date) -> Bool {
    guard holds.isEmpty else {
      since = nil
      return false
    }
    let began = min(since ?? now, now)
    since = began
    return now.timeIntervalSince(began) >= Self.enough && withoutInput >= Self.enough
  }
}

public enum UpdateProblem: Error, Equatable, Sendable {
  case offline, noFeed, server, signature, content
  case diskImage, translocated, notWritable, diskFull(Int64), missingInstaller
  case download, refused, notInstalled

  /// What Sparkle reports, the outermost error first (`SUErrors.h`; negative ones come from the network).
  public init(codes: [Int], size: Int64) {
    let codes = Set(codes)
    self = switch true {
    case !codes.isDisjoint(with: [3001, 3002]): .refused
    case codes.contains(1000): .signature
    case !codes.isDisjoint(with: [1001, 1002]): .content
    case codes.contains(1003): .diskImage
    case codes.contains(1005): .translocated
    case !codes.isDisjoint(with: [4001, 4008, 4012]): .notWritable
    case !codes.isDisjoint(with: [28, 640]): .diskFull(Self.space(for: size))
    case codes.contains(-1009): .offline
    case codes.contains(2001) || codes.contains(where: { $0 < 0 }): .download
    default: .notInstalled
    }
  }
  /// The archive, what is in it, and the copy of it that takes the place of the app.
  public static func space(for size: Int64) -> Int64 { size * 8 }

  /// What went wrong and what to do about it. The way to the release page stands beside it.
  public var text: String {
    switch self {
    case .offline: "GitHub could not be reached. Check your connection."
    case .noFeed: "The newest release has no update for the app. You can get it on the release page."
    case .server: "GitHub did not answer as expected. Try again later."
    case .signature: "The update information is not signed by Windwake, so it was not used."
    case .content: "The update information could not be read."
    case .diskImage: "Windwake runs from a disk image. Drag it into Applications and open it there first."
    case .translocated: "macOS runs Windwake from a temporary place. Move it into Applications and open it there first."
    case .notWritable: "Windwake may not change the folder it is in. Get the new version on the release page."
    case .diskFull(let bytes): "The disk is too full. The update needs \(bytes.formatted(.byteCount(style: .file))) for a moment."
    case .missingInstaller: "This build cannot install updates. Get the new version on the release page."
    case .download: "The download did not finish."
    case .refused: "The download is not the signed one, so it was not installed."
    case .notInstalled: "The update could not be put in place. The version you had still works."
    }
  }
}

/// How far an update is. Each failure keeps what was offered, so that it can be tried again.
public enum UpdatePhase: Equatable, Sendable {
  /// Not looked yet, or not lately.
  case unknown
  case checking
  /// Nothing newer, as GitHub said at that time.
  case current(Date)
  case available(AppUpdate)
  case downloading(AppUpdate)
  case checkingDownload(AppUpdate)
  case waiting(AppUpdate, UpdateHold?)
  case restarting(AppUpdate)
  case failed(UpdateProblem, AppUpdate?)

  public var offer: AppUpdate? {
    switch self {
    case .unknown, .checking, .current: nil
    case .available(let update), .downloading(let update), .checkingDownload(let update), .waiting(let update, _), .restarting(let update):
      update
    case .failed(_, let update): update
    }
  }
  /// The user has started it, and it goes on by itself.
  public var isUnderWay: Bool {
    switch self {
    case .downloading, .checkingDownload, .waiting, .restarting: true
    default: false
    }
  }
  public var mayStart: Bool { offer != nil && !isUnderWay }

  /// One quiet line, wherever there is something to say about a new version.
  public var line: String? {
    switch self {
    case .unknown, .checking, .current: nil
    case .available(let update): "Windwake \(update.version) is out"
    case .downloading(let update): "Downloading Windwake \(update.version)…"
    case .checkingDownload(let update): "Checking Windwake \(update.version)…"
    case .waiting(_, let hold): "The update waits until \(hold?.text ?? "you pause")"
    case .restarting: "Restarting with the update…"
    case .failed(let problem, let update): update == nil ? nil : problem.text
    }
  }
}

/// "Check for updates" and "update Windwake", said or typed. Only the whole sentence counts: "update my
/// notes" is a request like any other.
public enum UpdateOrder: Equatable, Sendable {
  case check, install

  /// `hasOffer`: a new version is known, so that "install the update" can only mean that one.
  public init?(_ text: String, hasOffer: Bool = false) {
    guard text.count <= 80 else { return nil }
    let words = ScreenOrder.stripPolite(text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .!?\n")))
    let plain = ScreenOrder.collapseSpaces(words.replacing(/[,.]/, with: ""))
      .replacing(/\b(?:wind[ \-]?wake|open[ \-]?fall)\b/, with: "windwake")
    if Self.checks.contains(plain) { self = .check; return }
    if Self.installs.contains(plain) || hasOffer && Self.installsOffer.contains(plain) { self = .install; return }
    return nil
  }

  private static let checks: Set<String> = [
    "check for updates", "check for update", "check for an update", "check for a new version", "check for new versions",
    "check for windwake updates", "check for a windwake update", "check for updates for windwake",
    "check for updates to windwake", "check for updates of windwake", "check for a new version of windwake",
    "look for updates", "look for an update", "look for windwake updates", "look for a new version of windwake",
    "is there a new version of windwake", "is there an update for windwake", "is there a windwake update",
    "is windwake up to date", "are you up to date",
  ]
  private static let installs: Set<String> = [
    "update windwake", "upgrade windwake", "update yourself", "upgrade yourself",
    "update windwake to the latest version", "update windwake to the newest version",
    "install the windwake update", "install the new windwake", "install the new version of windwake",
  ]
  private static let installsOffer: Set<String> = ["install the update", "install update", "install the new version"]
}
