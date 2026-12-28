import AppKit
import OpenfallCore

/// Tasks that work on a web page of their own while the user goes on. Each has its own loop with the
/// same rules, so it asks before anything serious just as a task in front does.
@MainActor @Observable final class BackgroundTasks {
  @MainActor @Observable final class Item: Identifiable {
    let id = UUID()
    let goal: String
    let loop: AgentLoop
    @ObservationIgnored fileprivate let world: WebWorld
    @ObservationIgnored fileprivate var window: NSWindow?
    /// What the user was told of it last.
    @ObservationIgnored fileprivate var told: String?

    fileprivate init(goal: String, world: WebWorld) {
      self.goal = goal
      self.world = world
      loop = AgentLoop(world: world)
    }

    var needsUser: Bool {
      switch loop.state {
      case .confirming, .asking: true
      default: loop.isPaused && window == nil
      }
    }
    var isOver: Bool { !loop.state.isActive }
    /// What the user reads about it.
    var status: String {
      switch loop.state {
      case .finished(let answer): return answer
      case .stopped(let reason): return FailureDiagnostics.sanitize(reason, maxLength: 260)
      case .confirming(let step, let reason): return "\(step)? \(reason)"
      case .asking(let question): return question
      case .acting, .thinking, .idle:
        if loop.isPaused { return "Paused. Close the page and I go on." }
        return (loop.log.last?.text).map { ScreenState.clean($0, 90) } ?? "Starting…"
      }
    }
  }

  private(set) var items: [Item] = []
  static let most = 3
  var working: [Item] { items.filter { !$0.isOver } }
  /// Something here is for the user to decide or to read.
  var hasNews: Bool { items.contains { $0.isOver || $0.needsUser } }

  @ObservationIgnored var brain: () -> (any AgentBrain)? = { nil }
  @ObservationIgnored var approvals: () -> Approvals = { .all }
  @ObservationIgnored var onStandingApproval: (StandingApproval) -> Void = { _ in }
  /// It is over, or waits for the user.
  @ObservationIgnored var onNews: (Item) -> Void = { _ in }
  @ObservationIgnored var onEmpty: () -> Void = {}
  @ObservationIgnored private var closers: [UUID: any NSObjectProtocol] = [:]

  /// Returns what the user is told.
  @discardableResult func start(_ goal: String, isPersistent: Bool = true, at address: URL? = nil) throws -> String {
    guard working.count < Self.most else { throw Problem("\(Self.most) tasks are in the background already.") }
    guard let brain = brain() else { throw Problem("Choose an AI provider and model in Settings → AI first.") }
    let world = WebWorld(isPersistent: isPersistent)
    if let address { world.view.load(URLRequest(url: address)) }
    let item = Item(goal: goal, world: world)
    let loop = item.loop
    loop.approvals = { [weak self] in self?.approvals() ?? .all }
    loop.onStandingApproval = { [weak self] in self?.onStandingApproval($0) }
    loop.onChange = { [weak self, weak item] _ in
      guard let self, let item else { return }
      if item.isOver, item.window == nil { item.world.close() }
      // It is paused while the user has the page, and they know.
      guard item.isOver || item.needsUser && !item.loop.isPaused else { return item.told = nil }
      guard item.told != item.status else { return }
      item.told = item.status
      onNews(item)
    }
    items.append(item)
    loop.start(goal: goal, granted: [WebWorld.name], brain: brain)
    return "On it, in the background."
  }

  func end(_ item: Item) {
    if !item.isOver { item.loop.stop("Stopped.") }
    if let closer = closers.removeValue(forKey: item.id) { NotificationCenter.default.removeObserver(closer) }
    item.window?.close()
    item.window = nil
    item.world.close()
    items.removeAll { $0.id == item.id }
    if items.isEmpty { onEmpty() }
  }

  /// Shows the page in full. The task waits while the user has it, so that they can sign in there.
  func show(_ item: Item) {
    if let window = item.window { return window.makeKeyAndOrderFront(nil) }
    if !item.isOver { _ = item.loop.pause("You have the page.") }
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: CGSize(width: 1180, height: 800)),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    window.title = item.goal
    window.isReleasedWhenClosed = false
    window.contentView = item.world.view
    window.center()
    item.window = window
    closers[item.id] = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self, weak item] _ in
      MainActor.assumeIsolated {
        guard let self, let item else { return }
        if let closer = self.closers.removeValue(forKey: item.id) { NotificationCenter.default.removeObserver(closer) }
        item.window?.contentView = nil
        item.window = nil
        if item.isOver { return item.world.close() }
        item.world.goBackstage()
        _ = item.loop.resume()
      }
    }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }

  /// "In the background, …" said at the start is clear without a model. Anywhere else it may belong to
  /// the request, as in "play music in the background", and the model decides.
  static func goal(in text: String) -> String? {
    let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let match = plain.wholeMatch(of: /(?i)(?:please\s+)?in the background\s*[,:]?\s+(.{4,})/) else { return nil }
    return String(match.1)
  }
}
