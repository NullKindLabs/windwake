import AppKit
import OpenfallCore
import SwiftUI

/// Finds new versions, and puts one in place when the user says so. Looking is one small request a few
/// times a day. Sparkle is loaded only for an update that was started, and is gone with the restart.
@MainActor @Observable final class Updater {
  /// What stays from one start to the next.
  private struct Memory: Codable {
    var lookedAt: Date?
    /// GitHub's mark for the list we have, so that it is sent again only when it changed.
    var tag: String?
    var feed: Data?
    /// The version whose line the user has put away.
    var putAway: String?
    var installing: Installing?
  }
  /// Written down before the restart, to know afterwards whether it worked.
  private struct Installing: Codable {
    var version: String
    /// How it looked right before Windwake restarted itself; nil when the user has quit it.
    var before: Before?
    struct Before: Codable {
      let date: Date
      let hadWindow: Bool
      let front: pid_t?
    }
  }

  private(set) var phase = UpdatePhase.unknown
  var looksByItself = UserDefaults.standard.object(forKey: "looksForUpdates") as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(looksByItself, forKey: "looksForUpdates")
      wind()
    }
  }
  private var memory = Updater.kept() {
    didSet { UserDefaults.standard.set(try? JSONEncoder().encode(memory), forKey: Self.memoryKey) }
  }

  /// What must not be cut off now.
  @ObservationIgnored var holds: () -> Set<UpdateHold> = { [] }
  /// Shows the user a line in the bar.
  @ObservationIgnored var tell: (String) -> Void = { _ in }
  /// Ends the programs that belong to Windwake.
  @ObservationIgnored var endHelpers: () async -> Void = {}
  /// Windwake goes on after all.
  @ObservationIgnored var goOn: () -> Void = {}

  @ObservationIgnored private var clock: Task<Void, Never>?
  @ObservationIgnored private var looking: Task<Void, Never>?
  @ObservationIgnored private var waiting: Task<Void, Never>?
  @ObservationIgnored private var installer: (any UpdateInstalling)?
  @ObservationIgnored private var failures = 0
  @ObservationIgnored private let started = Date.now

  nonisolated static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
  private static let memoryKey = "update"
  private static let current = AppVersion(version)
  /// The public half of the pair that releases are signed with. A build without it has nothing to check
  /// an update against, so it does not look for any.
  private static let key = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)
    .flatMap { Data(base64Encoded: $0) }.flatMap { $0.count == 32 ? $0 : nil }
  private static let source: UpdateSource = {
    #if DEBUG
      // Checks get their releases from a server on this Mac.
      if let root = ProcessInfo.processInfo.environment["WINDWAKE_CHECK_RELEASES"] { return UpdateSource(root: root) }
    #endif
    return .official
  }()

  var isAble: Bool { Self.key != nil && Self.current != nil }
  var lookedAt: Date? { memory.lookedAt }
  /// The line in the drawer, unless the user has put it away. What is under way always shows.
  var quietLine: String? {
    if case .available(let update) = phase, memory.putAway == update.version.description { return nil }
    return phase.line
  }

  private static func kept() -> Memory {
    UserDefaults.standard.data(forKey: memoryKey).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory()
  }

  // MARK: Looking

  func start() {
    guard isAble else { return }
    // Known from last time, so that the line is there at once.
    if let update = keptOffer { phase = .available(update) }
    greet()
    wind()
  }

  /// Sleeps until it is time to look again. Nothing runs in between.
  private func wind(after pause: TimeInterval? = nil) {
    clock?.cancel()
    clock = nil
    guard isAble, looksByItself, !phase.isUnderWay else { return }
    let due = pause.map { Date.now.addingTimeInterval($0) }
      ?? UpdatePace.next(last: memory.lookedAt, failures: failures, started: started, now: .now)
    clock = Task { [weak self] in
      let wait = max(1, due.timeIntervalSinceNow)
      // Whenever macOS finds it cheap.
      try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(wait / 10), clock: .continuous)
      if Date.now.timeIntervalSince(due) > wait / 10 + UpdatePace.afterWake {
        try? await Task.sleep(for: .seconds(UpdatePace.afterWake), tolerance: .seconds(10))
      }
      guard !Task.isCancelled, let self else { return }
      guard holds().isEmpty else { return wind(after: UpdatePace.whenBusy) }
      await look()
      if !Task.isCancelled { wind() }
    }
  }

  private func isNewer(_ update: AppUpdate) -> Bool {
    let system = ProcessInfo.processInfo.operatingSystemVersion
    guard let current = Self.current, let mac = AppVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
    else { return false }
    // One that needs a newer macOS is none for this Mac.
    return update.version > current && update.system <= mac
  }

  /// Asked by the user. Returns what is known then.
  @discardableResult func check() async -> UpdatePhase {
    guard isAble, !phase.isUnderWay else { return phase }
    looking?.cancel()
    let task = Task { await look(byUser: true) }
    looking = task
    await task.value
    wind()
    return phase
  }

  /// A look of its own says nothing about what went wrong: the next one is not far.
  private func look(byUser: Bool = false) async {
    if byUser { phase = .checking }
    do {
      let update = try await fetch(byUser: byUser)
      guard !Task.isCancelled, !phase.isUnderWay else { return }
      failures = 0
      memory.lookedAt = .now
      phase = isNewer(update) ? .available(update) : .current(.now)
    } catch {
      guard !Task.isCancelled, !phase.isUnderWay else { return }
      failures += 1
      if byUser { phase = .failed(error, keptOffer) }
    }
  }

  private func read(_ feed: Data) throws(UpdateFeed.Problem) -> AppUpdate {
    try UpdateFeed.read(
      feed, key: Self.key ?? Data(), bundleID: Bundle.main.bundleIdentifier ?? "", source: Self.source)
  }

  private var keptOffer: AppUpdate? {
    guard let feed = memory.feed, let update = try? read(feed), isNewer(update) else { return nil }
    return update
  }

  /// One request. It says nothing about this Mac or which version runs.
  private func fetch(byUser: Bool) async throws(UpdateProblem) -> AppUpdate {
    guard let url = URL(string: Self.source.feed) else { throw .server }
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("Windwake", forHTTPHeaderField: "User-Agent")
    request.setValue("en", forHTTPHeaderField: "Accept-Language")
    let known = memory.feed.flatMap { try? read($0) }
    if known != nil, let tag = memory.tag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
    let settings = URLSessionConfiguration.ephemeral
    settings.httpCookieStorage = nil
    settings.urlCache = nil
    settings.allowsConstrainedNetworkAccess = byUser
    let session = URLSession(configuration: settings, delegate: ReleaseHosts(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    guard let (data, response) = try? await session.data(for: request) else { throw .offline }
    let reply = response as? HTTPURLResponse
    switch reply?.statusCode {
    case 304:
      guard let known else { throw .server }
      return known
    case 200:
      do {
        let update = try read(data)
        (memory.feed, memory.tag) = (data, reply?.value(forHTTPHeaderField: "ETag"))
        return update
      } catch .signature { throw .signature } catch { throw .content }
    case 404: throw .noFeed
    default: throw .server
    }
  }

  // MARK: Installing

  func install() {
    guard let update = phase.offer, phase.mayStart else { return }
    if let problem = Self.placeProblem(for: update) { return phase = .failed(problem, update) }
    if installer == nil { installer = Self.loadInstaller() }
    guard let installer else { return phase = .failed(.missingInstaller, update) }
    clock?.cancel()
    looking?.cancel()
    phase = .downloading(update)
    installer.begin(feed: Self.source.feed(of: update.version), version: update.version.description) { [weak self] news, codes in
      self?.heard(news, codes, update)
    }
  }

  private func heard(_ news: UpdateNews, _ codes: [Int], _ update: AppUpdate) {
    switch news {
    case .downloaded: phase = .checkingDownload(update)
    case .ready:
      // From here on it is put in place when Windwake quits, however that happens.
      memory.installing = Installing(version: update.version.description)
      phase = .waiting(update, nil)
      waiting = Task { [weak self] in await self?.restart(update) }
    case .failed: fail(UpdateProblem(codes: codes, size: update.size), update)
    }
  }

  private func fail(_ problem: UpdateProblem, _ update: AppUpdate) {
    waiting?.cancel()
    let wasClosing = if case .restarting = phase { true } else { false }
    memory.installing = nil
    phase = .failed(problem, update)
    if wasClosing { goOn() }
    wind()
  }

  /// Waits for a moment in which a restart interrupts nothing.
  private func restart(_ update: AppUpdate) async {
    var quiet = QuietMoment()
    while !Task.isCancelled {
      let holds = holds()
      if quiet.isHere(holds: holds, withoutInput: KeptRequests.secondsWithoutInput, now: .now) { break }
      let next = UpdatePhase.waiting(update, UpdateHold.allCases.first(where: holds.contains))
      if phase != next { phase = next }
      try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(500))
    }
    guard !Task.isCancelled else { return }
    phase = .restarting(update)
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    memory.installing?.before = .init(
      date: .now, hadWindow: AppDelegate.window?.isVisible == true, front: front == getpid() ? nil : front)
    await endHelpers()
    installer?.install()
    // macOS asks Windwake to quit within seconds. Nobody is left waiting if it does not.
    try? await Task.sleep(for: .seconds(60))
    if !Task.isCancelled, case .restarting = phase { fail(.notInstalled, update) }
  }

  /// Why the app cannot be replaced where it is.
  private static func placeProblem(for update: AppUpdate) -> UpdateProblem? {
    let app = Bundle.main.bundleURL
    if app.path.contains("/AppTranslocation/") { return .translocated }
    let folder = app.deletingLastPathComponent()
    let volume = try? folder.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeAvailableCapacityForImportantUsageKey])
    if volume?.volumeIsReadOnly == true { return .diskImage }
    guard [app, folder].allSatisfy({ FileManager.default.isWritableFile(atPath: $0.path) }) else { return .notWritable }
    let space = UpdateProblem.space(for: update.size)
    return volume?.volumeAvailableCapacityForImportantUsage.map { $0 < space } == true ? .diskFull(space) : nil
  }

  private static func loadInstaller() -> (any UpdateInstalling)? {
    guard let file = Bundle.main.privateFrameworksURL?.appending(path: "libWindwakeInstaller.dylib").path,
      let library = dlopen(file, RTLD_NOW | RTLD_LOCAL), let symbol = dlsym(library, "windwakeUpdateInstaller")
    else { return nil }
    typealias Make = @convention(c) () -> UnsafeMutableRawPointer
    let made = Unmanaged<AnyObject>.fromOpaque(unsafeBitCast(symbol, to: Make.self)()).takeRetainedValue()
    return made as? any UpdateInstalling
  }

  // MARK: After the restart

  /// Windwake has just restarted itself: it comes back the way it was, in front of nobody.
  static let restart: (hadWindow: Bool, front: pid_t?)? = {
    guard let before = kept().installing?.before, abs(before.date.timeIntervalSinceNow) < 300 else { return nil }
    return (before.hadWindow, before.front)
  }()

  /// Says once that it worked, or shows that it did not.
  private func greet() {
    guard let done = memory.installing, let wanted = AppVersion(done.version), let current = Self.current else { return }
    let before = Self.restart
    memory.installing = nil
    guard current >= wanted else { return phase = .failed(.notInstalled, phase.offer) }
    Task { [weak self] in
      // macOS brings an app it opens to the front. The user was somewhere else.
      if let front = before?.front.flatMap(NSRunningApplication.init) {
        for _ in 0..<20 where !NSApp.isActive { try? await Task.sleep(for: .milliseconds(100)) }
        if NSApp.isActive { DesktopWorld.bringForward(front) }
      }
      try? await Task.sleep(for: .seconds(1))
      self?.tell("Windwake is updated to \(current).")
    }
  }

  // MARK: What the user does

  #if DEBUG
    /// For pictures of each state.
    func pretend(_ phase: UpdatePhase) { self.phase = phase }
  #endif

  func putAway() { memory.putAway = phase.offer?.version.description }

  func openReleasePage() { if let url = URL(string: UpdateSource.official.page) { NSWorkspace.shared.open(url) } }

  /// Said or typed. Returns what is said at once; what comes of it is told later.
  func order(_ order: UpdateOrder) -> String {
    guard isAble else {
      openReleasePage()
      return "This build does not update itself. The release page is open in your browser."
    }
    if phase.isUnderWay { return phase.line ?? "" }
    if order == .install, phase.mayStart {
      install()
      return phase.line ?? ""
    }
    Task {
      switch await check() {
      case .available where order == .install: install()
      case .available(let update): tell("Windwake \(update.version) is out. Say “update Windwake” to get it.")
      case .current: tell("Windwake \(Self.version) is the newest version.")
      case .failed(let problem, _): tell(problem.text)
      default: break
      }
    }
    return "Looking for a new version…"
  }
}

/// Follows a request only to where GitHub keeps its releases.
private final class ReleaseHosts: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    UpdateSource.mayFollow(request.url) ? request : nil
  }
}

// MARK: Views

struct UpdateSection: View {
  @Bindable var updater: Updater

  var body: some View {
    Section("Updates") {
      LabeledContent {
        HStack(spacing: 8) { buttons }
      } label: {
        Text("Windwake \(Updater.version)")
        Text(status)
      }
      if let update = updater.phase.offer, !update.notes.isEmpty {
        DisclosureGroup("What is new in \(update.version.description)") {
          ForEach(update.notes, id: \.self) { Text($0).foregroundStyle(.secondary) }
        }
      }
      if updater.isAble {
        Toggle(isOn: $updater.looksByItself) {
          Text("Look for new versions")
          Text("Asks GitHub a few times a day, when nothing else is going on. Nothing about you or this Mac is sent.")
        }
      }
    }
  }

  @ViewBuilder private var buttons: some View {
    let phase = updater.phase
    if phase.isUnderWay || phase == .checking {
      ProgressView().controlSize(.small)
    } else if !updater.isAble {
      Button("Release page") { updater.openReleasePage() }
    } else {
      if case .failed = phase { Button("Release page") { updater.openReleasePage() } }
      if phase.mayStart {
        Button(isFailed ? "Try again" : "Update") { updater.install() }
      } else {
        Button("Check now") { Task { await updater.check() } }
      }
    }
  }
  private var isFailed: Bool { if case .failed = updater.phase { true } else { false } }

  private var status: String {
    if !updater.isAble { return "This build does not update itself. New versions are on the release page." }
    switch updater.phase {
    case .checking: return "Asking GitHub…"
    case .current(let date): return "The newest version, checked \(date.formatted(.relative(presentation: .named)))."
    case .failed(let problem, _): return problem.text
    case .available: return (updater.phase.line ?? "") + ". Updating restarts Windwake once nothing is going on."
    case .unknown:
      return updater.lookedAt.map { "Last checked \($0.formatted(.relative(presentation: .named)))." } ?? "Not checked yet."
    default: return updater.phase.line ?? ""
    }
  }
}
