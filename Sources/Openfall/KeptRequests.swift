import AppKit
import ApplicationServices
import OpenfallCore
import UserNotifications

/// What the user asked for later: saved names, times and windows to watch. It only decides when; the
/// request itself then goes the way of any other, with the same questions.
@MainActor @Observable final class KeptRequests {
  struct Watch: Identifiable {
    let id = UUID()
    let sight: String
    let then: String?
    let app: String
    fileprivate let pid: pid_t
    fileprivate let window: AXRef
    fileprivate let isBrowser: Bool
    fileprivate let began = Date()
  }

  private(set) var list = KeptList()
  private(set) var watches: [Watch] = []
  static let mostWatches = 3

  /// Starts a request. The app it is about is in front by then.
  @ObservationIgnored var run: (String, NSRunningApplication?) -> Void = { _, _ in }
  /// Shows the user a line in the bar.
  @ObservationIgnored var tell: (String) -> Void = { _ in }
  /// Asks the model of the user's provider.
  @ObservationIgnored var ask: (String, String) async throws -> String = { _, _ in throw Problem("No AI provider.") }
  /// Something else is going on, or the user is talking.
  @ObservationIgnored var isBusy: () -> Bool = { false }
  /// What the user asked for last, for "save that as …".
  @ObservationIgnored var lastRequest: () -> String? = { nil }

  @ObservationIgnored var startInBackground: (String) throws -> String = { _ in throw Problem("Not possible now.") }
  @ObservationIgnored var startLesson: (String) throws -> String = { _ in throw Problem("Not possible now.") }
  @ObservationIgnored var makeTool: (String, String) throws -> String = { _, _ in throw Problem("Not possible now.") }

  @ObservationIgnored private let file: URL?
  @ObservationIgnored private var clock: Task<Void, Never>?
  @ObservationIgnored private var waiting: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var eyes: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var observers: [NSObjectProtocol] = []

  static var defaultFile: URL {
    URL.applicationSupportDirectory
      .appending(path: Bundle.main.bundleIdentifier ?? "app.openfall.desktop")
      .appending(path: "saved-requests.json")
  }

  init(file: URL?) { self.file = file }

  /// Reads the list and waits for the next time in it. Nothing runs in between.
  func start() {
    if let file, let data = try? Data(contentsOf: file) {
      if let saved = try? JSONDecoder().decode(KeptList.self, from: data) {
        list = saved
      } else {
        // Never overwrite what cannot be read.
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
      }
    }
    for (center, name) in [
      (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
      (NotificationCenter.default, .NSSystemClockDidChange), (NotificationCenter.default, .NSSystemTimeZoneDidChange),
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.wind() }
        })
    }
    wind()
  }

  private func save() {
    wind()
    guard let file, let data = try? JSONEncoder().encode(list) else { return }
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  // MARK: Changing the list

  /// Takes an order of the task that works in `app`. Returns what the user is told.
  func keep(_ order: KeptOrder, in app: NSRunningApplication?) throws -> String {
    var order = order
    switch order.start {
    case .sight(let sight):
      try watch(sight, then: order.request, in: app)
      return "I am watching \(app?.localizedName ?? "the window") and tell you when \(sight)."
    case .name(let name):
      if order.request == nil { order.request = lastRequest() }
      let item = try list.add(order)
      save()
      if let steps = order.taught {
        return "I know “\(name)” now, in \(steps.count) step\(steps.count == 1 ? "" : "s"). Say it and I do it. You can look at the steps in Settings → Saved."
      }
      return "Saved. Say “\(name)” and I will: \(item.order.request ?? "")"
    case .background: return try startInBackground(order.request ?? "")
    case .tool(let name): return try makeTool(name, order.request ?? name)
    case .lesson(let name): return try startLesson(name)
    case .time:
      let item = try list.add(order)
      save()
      askToNotify()
      return "\(item.order.title()): \(order.isReminder ? "I remind you. " : "")\(order.request ?? "")"
    }
  }

  func remove(_ id: UUID) {
    waiting.removeValue(forKey: id)?.cancel()
    list.remove(id)
    save()
  }

  func setPaused(_ id: UUID, _ isPaused: Bool) {
    if isPaused { waiting.removeValue(forKey: id)?.cancel() }
    list.update(id) { $0.isPaused = isPaused }
    save()
  }

  func runNow(_ item: KeptRequest) {
    if item.wasMissed { list.remove(item.id) }
    save()
    if item.order.taught != nil, case .name(let name) = item.order.start { return run(name, nil) }
    if let request = item.order.request { run(request, nil) }
  }

  /// The request a saved name stands for.
  func request(named text: String) -> String? {
    guard let order = list.named(text)?.order else { return nil }
    if order.taught != nil, case .name(let name) = order.start { return name }
    return order.request
  }
  /// What the user showed for that name.
  func taught(_ text: String) -> [TaughtStep]? { list.named(text)?.order.taught }

  /// Takes one step out of what was shown. Without any left it is gone.
  func removeStep(_ index: Int, of id: UUID) {
    list.update(id) {
      guard var steps = $0.order.taught, steps.indices.contains(index) else { return }
      steps.remove(at: index)
      $0.order.taught = steps
      $0.order.request = Lesson.sentence(steps)
    }
    if list.items.first(where: { $0.id == id })?.order.taught?.isEmpty == true { return remove(id) }
    save()
  }

  // MARK: Times

  /// Sleeps until the next time in the list.
  private func wind() {
    clock?.cancel()
    clock = nil
    guard let next = list.next else { return }
    clock = Task { [weak self] in
      let wait = max(0, next.timeIntervalSinceNow)
      try? await Task.sleep(for: .seconds(min(wait, 6 * 3600)), tolerance: .seconds(1), clock: .continuous)
      guard !Task.isCancelled, let self else { return }
      self.ring()
    }
  }

  private func ring() {
    let due = list.takeDue(at: .now)
    guard !due.isEmpty else { return wind() }
    save()
    for item in due {
      let request = item.item.order.request ?? ""
      if item.item.order.isReminder {
        say(item.isMissed ? "Reminder from earlier: \(request)" : "Reminder: \(request)")
      } else if item.isMissed {
        say("Not done, because the Mac was asleep or Windwake was closed: \(request). You find it in Settings → Saved.")
      } else {
        runWhenQuiet(request, id: item.item.id)
      }
    }
  }

  /// Never takes the Mac out of the user's hands: it waits for a moment without keys and clicks.
  /// `seen` is the window it is about, as it was then.
  private func runWhenQuiet(_ request: String, id: UUID, app: NSRunningApplication? = nil, seen: (AXRef, String)? = nil) {
    waiting[id]?.cancel()
    waiting[id] =
      Task { [weak self] in
        defer { if !Task.isCancelled { self?.waiting[id] = nil } }
        let end = ContinuousClock.now + .seconds(KeptList.grace)
        var hasTold = false
        while !Task.isCancelled, let self {
          if !self.isBusy(), Self.secondsWithoutInput >= 4, !Desktop.isLocked {
            if let app, !app.isTerminated {
              DesktopWorld.bringForward(app)
              for _ in 0..<40 where !app.isActive { try? await Task.sleep(for: .milliseconds(25)) }
              if let (window, title) = seen, !(await Self.raise(window.element, title, of: app)) {
                return self.say("The window in \(app.localizedName ?? "the app") shows something else now, so I did not do this: \(request)")
              }
              guard !Task.isCancelled else { return }
              guard NSWorkspace.shared.frontmostApplication == app else {
                return self.say("\(app.localizedName ?? "The app") did not come forward, so I did not do this: \(request)")
              }
            } else if app != nil {
              return self.say("The app was closed, so I did not do this: \(request)")
            }
            return self.run(request, app)
          }
          guard ContinuousClock.now < end else {
            return self.say("I did not get to this, because the Mac was in use or locked: \(request)")
          }
          if !hasTold {
            hasTold = true
            self.tell("As soon as you pause: \(request)")
          }
          try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(300))
        }
      }
  }

  /// Brings the very window forward. False when it is gone or shows something else by now.
  private static func raise(_ window: AXUIElement, _ title: String, of app: NSRunningApplication) async -> Bool {
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    for _ in 0..<20 {
      if let front = ScreenReader.window(of: app.processIdentifier), CFEqual(front, window) {
        return ScreenReader.string(ScreenReader.attribute(window, kAXTitleAttribute)) == title
      }
      try? await Task.sleep(for: .milliseconds(25))
    }
    return false
  }

  private static var secondsWithoutInput: Double {
    [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel, .leftMouseDragged]
      .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
  }

  // MARK: Watching

  private func watch(_ sight: String, then: String?, in app: NSRunningApplication?) throws {
    guard let app, !app.isTerminated else { throw Problem("Open the window I should watch first.") }
    let name = app.localizedName ?? "the app"
    guard !AgentPolicy.isBlocked(app: name), !AgentPolicy.isBlocked(bundleID: app.bundleIdentifier) else {
      throw Problem("\(name) is off limits.")
    }
    guard let window = ScreenReader.window(of: app.processIdentifier) else {
      throw Problem("\(name) has no window to watch.")
    }
    guard watches.count < Self.mostWatches else {
      throw Problem("I watch \(Self.mostWatches) windows already. End one in Settings → Saved.")
    }
    let watch = Watch(
      sight: sight, then: then, app: name, pid: app.processIdentifier, window: AXRef(element: window),
      isBrowser: ScreenReader.isBrowser(app.bundleIdentifier))
    watches.append(watch)
    askToNotify()
    eyes[watch.id] = Task { [weak self] in await self?.look(watch, app) }
  }

  func endWatch(_ id: UUID) {
    eyes.removeValue(forKey: id)?.cancel()
    watches.removeAll { $0.id == id }
  }

  private func look(_ watch: Watch, _ app: NSRunningApplication) async {
    defer { endWatch(watch.id) }
    var pace = WindowWatch()
    var failures = 0
    while !Task.isCancelled {
      guard Date().timeIntervalSince(watch.began) < WindowWatch.longest else {
        return await sayWhenBack("I stopped watching \(watch.app) after eight hours. I did not see that \(watch.sight).")
      }
      guard !app.isTerminated else { return await sayWhenBack("\(watch.app) was closed, so I stopped watching it.") }
      // Behind the lock screen a window tells nothing, and nobody is there to hear it.
      if Desktop.isLocked {
        try? await Task.sleep(for: .seconds(5), tolerance: .seconds(2))
        continue
      }
      let read = await Task.detached(priority: .utility) {
        ScreenReader.read(
          pid: watch.pid, app: watch.app, browser: watch.isBrowser, tabs: false, window: watch.window.element)
      }.value
      guard !Task.isCancelled else { return }
      if Desktop.isLocked { continue }
      // A minimized window can say nothing for a while. A closed one never says anything again.
      if read.isGone {
        failures += 1
        if failures > 5 { return await sayWhenBack("The window in \(watch.app) is gone, so I stopped watching it.") }
      }
      let title = ScreenReader.string(ScreenReader.attribute(watch.window.element, kAXTitleAttribute))
      if !read.isGone, pace.shouldAsk(about: read.state.rendered, at: .now) {
        do {
          let raw = try await ask(WindowWatch.system, WindowWatch.question(watch.sight, screen: read.state))
          guard !Task.isCancelled else { return }
          failures = 0
          if let answer = WindowWatch.answer(raw) {
            await sayWhenBack(answer)
            guard !Task.isCancelled else { return }
            if let then = watch.then { runWhenQuiet(then, id: watch.id, app: app, seen: (watch.window, title)) }
            return
          }
        } catch let limit as SpendingLimitReached {
          return await sayWhenBack("I stopped watching \(watch.app). \(limit.localizedDescription)")
        } catch {
          failures += 1
          pace = WindowWatch()
          if failures > 5 { return await sayWhenBack("I stopped watching \(watch.app): \(error.localizedDescription)") }
          try? await Task.sleep(for: .seconds(10 * failures))
        }
      }
      try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(500))
    }
  }

  // MARK: Telling

  /// What was seen in a window does not appear on the lock screen.
  private func sayWhenBack(_ text: String) async {
    while Desktop.isLocked, !Task.isCancelled { try? await Task.sleep(for: .seconds(3), tolerance: .seconds(1)) }
    if !Task.isCancelled { say(text) }
  }

  private func say(_ text: String) {
    tell(text)
    notify(text)
  }

  func notify(_ text: String) {
    // A binary outside an app has no notifications.
    guard Bundle.main.bundleURL.pathExtension == "app" else { return }
    let content = UNMutableNotificationContent()
    content.title = "Windwake"
    content.body = text
    content.sound = .default
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }

  /// Asked for only once there is something to tell later.
  private func askToNotify() {
    guard Bundle.main.bundleURL.pathExtension == "app" else { return }
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }
}
