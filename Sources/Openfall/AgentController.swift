import AppKit
import OpenfallCore
import SwiftUI

/// Owns the agent for the window: permission, the floating card while it works, and Esc to stop.
@MainActor @Observable final class AgentController {
  @ObservationIgnored let world = DesktopWorld()
  @ObservationIgnored let capture = ScreenCaptureController()
  @ObservationIgnored let loop: AgentLoop
  @ObservationIgnored private var monitor: Any?
  @ObservationIgnored private var takeover = UserTakeoverDetector()
  @ObservationIgnored private var isWaitingForUser = false
  @ObservationIgnored private var returning: TakeoverReturn?
  @ObservationIgnored private var waitingForQuiet: Task<Void, Never>?
  @ObservationIgnored private var fromBar = false
  /// The jobs of the request, when it may hold several.
  private(set) var chain: ChainRun?
  /// When the user last clicked, scrolled or typed, other than for Windwake itself.
  @ObservationIgnored private var lastInput = -Double.infinity
  /// The splits of one run of Windwake share their long instructions in the provider's cache.
  @ObservationIgnored private let splitSession = UUID()
  /// How a task that began while the user spoke becomes a chain once all of it was said.
  @ObservationIgnored private var beginChain: ((_ goal: String, _ sites: SiteBook) -> ChainRun?)?
  /// The app that was in front when the task began, whether or not the task may use it.
  @ObservationIgnored private var startApp: NSRunningApplication?
  /// The app the user means by "the window" now.
  var watchedApp: NSRunningApplication? {
    world.currentPID.flatMap { NSRunningApplication(processIdentifier: $0) } ?? startApp
  }
  /// Where the task was started, to come back to.
  @ObservationIgnored private weak var origin: NSWindow?
  /// Told about every change, after this controller.
  @ObservationIgnored var onChange: ((AgentLoop.State) -> Void)?
  /// Told about session-level changes (steering, pause/resume, plan discard, dedupe, state).
  @ObservationIgnored var onSessionChange: ((AgentSessionSnapshot) -> Void)?
  /// Told about truthful observation status updates from `DesktopWorld.onStatus`.
  @ObservationIgnored var onObservationStatus: ((String) -> Void)?
  /// Live observation status emitted by `DesktopWorld.onStatus` (empty when idle).
  private(set) var observationStatus = ""
  /// True while a spoken answer is awaited.
  @ObservationIgnored var isListening: () -> Bool = { false }
  /// Currently active run's immutable model selection and account, for disconnect cancellation.
  @ObservationIgnored private(set) var activeSelection: ModelSelection?
  var activeAccount: ProviderAccountRef? { activeSelection?.account }
  /// Coherent read-only snapshot of the underlying agent session for QuickBar/AppModel wiring.
  var sessionSnapshot: AgentSessionSnapshot { loop.sessionSnapshot }
  /// Real interactive session UUID (distinct from `loop.activeTaskID`).
  var activeSessionID: UUID? { loop.activeSessionID }
  var isActive: Bool { loop.state.isActive }
  var isPaused: Bool { loop.isPaused }

  init() {
    loop = AgentLoop(world: world)
    loop.captureHook = capture
    world.pointer = .shared
    loop.onChange = { [weak self] in self?.changed($0) }
    loop.onSessionChange = { [weak self] in
      self?.chain?.updateHolding()
      self?.onSessionChange?($0)
    }
    world.onIdleGuide = { [weak self] in self?.stop("I stopped, because nothing happened for five minutes.") }
    world.onStatus = { [weak self] status in
      guard let self, self.observationStatus != status else { return }
      self.observationStatus = status
      self.onObservationStatus?(status)
    }
    loop.onTimingEvent = { [weak world] event in
      guard let clock = world?.stepClock else { return }
      switch event {
      case .reset: clock.reset()
      case .lastWordHeard: clock.markLastWordHeard()
      case .requestSent: clock.markRequestSent()
      case .firstReplyWord: clock.markFirstWordOfReply()
      case .firstVisibleAction: clock.markFirstVisibleAction()
      case .ended(let outcome):
        let kind: StepClock.EndKind = switch outcome {
        case "done": .done
        case "failed": .failed
        case "cancelled": .cancelled
        case "declined": .declined
        default: .stopped
        }
        clock.markEnd(kind: kind)
      }
    }
    loop.clockPerformanceLine = { [weak world] in
      world?.stepClock.summary().performanceLine ?? ""
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self, world, capture] _ in
      MainActor.assumeIsolated {
        self?.endActiveVisualSession(reason: "Windwake is quitting.")
        capture.emergencyStop(reason: "Windwake is quitting.")
        world.restore()
      }
    }
  }

  /// Ends the active interactive visual session. Idempotent; stale ids are ignored by capture.
  func endActiveVisualSession(reason: String = "Session ended.") {
    if let sessionID = activeSessionID {
      capture.endVisualSession(id: sessionID)
      loop.endSession(id: sessionID, reason: reason)
    } else if let captureSessionID = capture.activeSessionID {
      capture.endVisualSession(id: captureSessionID)
    }
  }

  /// Expires all visual consent bound to the previous provider/account/model selection.
  func handleProviderSelectionChange(to selection: ModelSelection?) {
    _ = capture.handleProviderSelectionChange(to: selection)
    capture.invalidateVisualConsentAfterProviderSelectionChange()
  }
  #if DEBUG
    init(loop: AgentLoop) {
      self.loop = loop
      loop.onSessionChange = { [weak self] in self?.onSessionChange?($0) }
    }
  #endif

  @ObservationIgnored private(set) var panel: NSPanel?

  /// Puts the model on this Mac in front of the provider, when there is one.
  @ObservationIgnored var brainFor: (ProviderBrain) -> any AgentBrain = { $0 }
  /// Chains are split and looked up by the provider. Without one the model on this Mac splits the request itself.
  @ObservationIgnored var mayUseProvider: () -> Bool = { true }

  /// Starts the agent with an immutable `ModelSelection` and lazy credential provider.
  /// `fromBar` leaves the front app in front when the task ends; `usesTarget` lets the task read the
  /// target although the request does not name it.
  func start(
    goal: String, target: String, selection: ModelSelection,
    credentialProvider: @escaping @Sendable () async throws -> ProviderCredential,
    fromBar: Bool = false, usesTarget: Bool = false, sites: SiteBook = SiteBook(),
    isHearing: Bool = false, isGuess: Bool = false, already: [String] = [], taught: [TaughtStep] = [],
    wordsLeft: ((String) -> String?)? = nil
  ) -> String? {
    guard AXIsProcessTrusted() else {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
      return
        "Turn on Windwake in System Settings → Privacy & Security → Accessibility, then press Run again."
    }
    guard !loop.state.isActive else { return "A task is running. Stop it first." }
    var named = AgentPolicy.appsNamed(in: goal, installed: Array(Desktop.apps.keys))
    if usesTarget, !AgentPolicy.isBlocked(app: target) { named.append(target) }
    named += Lesson.apps(in: taught)
    self.fromBar = fromBar
    startApp = Desktop.running(target)
    self.activeSelection = selection
    let sessionID = (fromBar ? loop.activeSessionID : nil) ?? loop.beginSession()
    capture.beginVisualSession(id: sessionID)
    origin = NSApp.keyWindow
    let match = sites.match(goal)
    let namedBrowser = named.lazy.compactMap { Desktop.apps[$0] }.first(where: ScreenReader.isBrowser)
    let browser = namedBrowser ?? match.best?.browser
    world.begin(
      with: target, allowed: named.contains(target),
      tabs: goal.lowercased().contains(/\b(tabs?|bookmarks?)\b/),
      browser: browser.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) })
    let isFast = UserDefaults.standard.bool(forKey: "chatGPTFast")
    let brain = brainFor(ProviderBrain(selection: selection, isFast: isFast, credentialProvider: credentialProvider))
    beginChain = nil
    if fromBar, taught.isEmpty, mayUseProvider() {
      beginChain = { [weak self] goal, sites in
        self?.makeChain(
          goal, already: already, left: already.isEmpty ? goal : wordsLeft?(goal), front: usesTarget ? target : nil,
          brain: brain, selection: selection, isFast: isFast, credentialProvider: credentialProvider, sites: sites)
      }
    }
    let chain = isHearing ? nil : beginChain?(goal, sites)
    loop.start(
      goal: goal, granted: named,
      brain: brain,
      // Other sites only distract once the right one is open.
      // What the bar already opened is not opened again.
      sites: match.best.map { [$0] } ?? match.close, opening: already.isEmpty ? match.best : nil,
      isHearing: isHearing, already: already, taught: taught, isHeld: chain != nil, isGuess: isGuess)
    self.chain = chain
    capture.beginTask(
      taskID: loop.activeTaskID,
      targetAppName: usesTarget || named.contains(target) ? target : named.first,
      allowedApps: Set(named)
    )
    watchUser()
    chain?.start()
    // A request from the bar is followed in the bar.
    if !fromBar { float() }
    return nil
  }

  /// nil when the request is only one thing, or when it is not clear what was done of it.
  private func makeChain(
    _ goal: String, already: [String], left: String?, front: String?, brain: any AgentBrain, selection: ModelSelection,
    isFast: Bool, credentialProvider: @escaping @Sendable () async throws -> ProviderCredential, sites: SiteBook
  ) -> ChainRun? {
    guard let left, let done = ChainRun.done(in: goal, left: left), ChainRun.mayBe(goal, done: done) else { return nil }
    let apps = Array(Desktop.apps.keys)
    func context(_ job: Job, _ said: String) -> ScreenJobContext {
      let match = sites.match(job.goal)
      var granted = AgentPolicy.appsNamed(in: said, installed: apps)
      if let front, !AgentPolicy.isBlocked(app: front) { granted.append(front) }
      return ScreenJobContext(granted: granted, sites: match.best.map { [$0] } ?? match.close, opening: match.best)
    }
    return ChainRun(
      ChainRun.Request(text: goal, done: done, already: already, installedApps: apps), loop: loop,
      tools: ChainRun.Tools(
        splitter: ProviderBrain(
          selection: selection, sessionID: splitSession, isFast: isFast, credentialProvider: credentialProvider),
        isStreaming: selection.model.transport == .responses,
        brain: brain,
        search: LiveWebSearchClient(
          selection: { selection }, credential: { try? await credentialProvider() }, isFast: { isFast }),
        approvals: { [weak self] in self?.loop.approvals() ?? .all }, context: context,
        prepare: { [weak self] in self?.prepare($0) },
        quiet: { [weak self] in ProcessInfo.processInfo.systemUptime - (self?.lastInput ?? 0) }))
  }

  /// Gives the screen to one job of a chain: it begins in the app it names, or else in the one in front.
  private func prepare(_ part: ChainPart) {
    let named = AgentPolicy.appsNamed(in: part.goal, installed: Array(Desktop.apps.keys)).filter(part.granted.contains)
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier.flatMap { id in
      Desktop.apps.first { $0.value.caseInsensitiveCompare(id) == .orderedSame }?.key
    }
    let target = named.first { Desktop.running($0) != nil } ?? front ?? ""
    let browser = named.lazy.compactMap { Desktop.apps[$0] }.first(where: ScreenReader.isBrowser) ?? part.opening?.browser
    world.begin(
      with: target, allowed: part.granted.contains(target),
      tabs: part.goal.lowercased().contains(/\b(tabs?|bookmarks?)\b/),
      browser: browser.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) })
    capture.beginTask(
      taskID: part.taskID, targetAppName: part.granted.contains(target) ? target : named.first,
      allowedApps: Set(part.granted))
  }

  /// Starts a task whose steps another program of this Mac gives. It is followed in the bar, too.
  func start(
    goal: String, from guest: AgentDoor.Guest, isKnown: Bool, brain: any AgentBrain
  ) -> String? {
    guard AXIsProcessTrusted() else { return "The user has to turn on Accessibility for Windwake first." }
    guard !loop.state.isActive else { return "The user is using Windwake now. Try again in a minute." }
    fromBar = true
    startApp = nil
    activeSelection = nil
    origin = nil
    beginChain = nil
    // Pictures of the screen are for the provider that the user chose, and for nobody else.
    loop.captureHook = nil
    world.begin(with: "", allowed: false)
    loop.start(
      goal: goal, granted: Array(guest.apps), brain: brain, from: guest.name, isKnownProgram: isKnown,
      mayBrowse: guest.mayBrowse)
    watchUser()
    return nil
  }

  /// Hears when the user uses the Mac, for as long as a task runs.
  private func watchUser() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    takeover.begin(at: ProcessInfo.processInfo.systemUptime)
    // Global monitors do not hear events sent to Windwake itself, so its own card and bar can be
    // used without taking control.
    monitor = NSEvent.addGlobalMonitorForEvents(
      matching: [
        .keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .leftMouseDown,
        .rightMouseDown, .otherMouseDown, .scrollWheel,
      ]
    ) { [weak self] event in
      let isOwn = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DesktopWorld.eventTag
      let input: UserTakeoverDetector.Input
      switch event.type {
      case .keyDown: input = .key(isEscape: event.keyCode == 53)
      case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
        input = .pointerMoved(distance: hypot(event.deltaX, event.deltaY))
      case .scrollWheel: input = .scroll(isMomentum: !event.momentumPhase.isEmpty)
      default: input = .click
      }
      let time = event.timestamp
      // Monitors are called on the main thread; waiting for a task here would let one more click out.
      MainActor.assumeIsolated { self?.userDid(input, isOwn: isOwn, at: time) }
    }
  }

  /// More of a request that is still being said, for the task that began with its first words.
  func hear(_ goal: String, isComplete: Bool, isCorrected: Bool, sites: SiteBook) -> Bool {
    let match = sites.match(goal)
    // All of it is known now, and it may be more than one thing. What was heard wrongly is for the
    // task itself to put right.
    let chain = isComplete && !isCorrected && loop.isHearing ? beginChain?(goal, sites) : nil
    if chain != nil { loop.holdActions() }
    defer {
      if let chain {
        self.chain = chain
        chain.start()
      }
    }
    return loop.hear(
      goal, isComplete: isComplete, isCorrected: isCorrected,
      granted: AgentPolicy.appsNamed(in: goal, installed: Array(Desktop.apps.keys)),
      sites: match.best.map { [$0] } ?? match.close)
  }

  /// Esc stops the task. Any other real use of the mouse or keyboard hands the Mac back.
  private func userDid(_ input: UserTakeoverDetector.Input, isOwn: Bool, at time: Double) {
    if input == .key(isEscape: true), !isOwn {
      // Stopping removes the monitor that is calling, so let it return first.
      Task { self.stop("Stopped with Esc.") }
      return
    }
    // The pointer alone is only on its way to the card.
    if !isOwn, input == .click || input == .scroll(isMomentum: false) || input == .key(isEscape: false) {
      loop.noteUserInput()
      lastInput = time
    }
    if !isOwn { returning?.note(input, at: time) }
    // The user is asked to use the Mac then.
    if loop.isShowing { return }
    // Between two jobs of a chain nothing is taken away from anybody; the next one waits for quiet.
    if loop.isInChain, !loop.isPartRunning { return }
    guard takeover.register(input, isOwn: isOwn, at: time) else { return }
    if loop.yieldToUser() { goOnWhenQuiet(after: input, at: time) }
  }

  /// The task goes on by itself once the user is done, so that nobody has to rescue it. While the
  /// user works in another app it stays out of the way.
  private func goOnWhenQuiet(after input: UserTakeoverDetector.Input, at time: Double) {
    returning = TakeoverReturn(input, at: time)
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let task = loop.activeTaskID
    waitingForQuiet?.cancel()
    waitingForQuiet = Task { [weak self] in
      var wentElsewhere: TakeoverReturn?
      while true {
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, let self, self.loop.isPaused, self.loop.isUserInControl,
          self.loop.activeTaskID == task, let returning = self.returning
        else { return }
        let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard returning.mayGoOn(
          at: ProcessInfo.processInfo.systemUptime, isAtTask: now != nil && now == self.world.currentPID ?? front,
          isPressing: NSEvent.pressedMouseButtons != 0)
        else { continue }
        // Looked at once after each time the user did something.
        guard returning != wentElsewhere else { continue }
        guard await self.world.isWhereTaskWas() else {
          wentElsewhere = returning
          if self.loop.activeTaskID == task {
            self.loop.askToGoOn("You are somewhere else now. Go on from here?")
          }
          continue
        }
        guard !Task.isCancelled, self.loop.isPaused, self.loop.isUserInControl, self.loop.activeTaskID == task,
          self.returning == returning
        else { continue }
        self.returning = nil
        _ = self.resume()
        return
      }
    }
  }

  /// Appends a complete follow-up clause to the active session without dropping pending approvals or questions.
  @discardableResult
  func appendClause(
    _ text: String,
    id: UUID = UUID(),
    source: AgentInputSource = .typed,
    requireCompleteClause: Bool? = nil
  ) -> AgentCommandResult {
    steer(
      text,
      kind: .appendClause,
      id: id,
      source: source,
      requireCompleteClause: requireCompleteClause
    )
  }

  /// Applies a mid-task correction: interrupts in-flight planning, drops stale queued steps,
  /// invalidates any stale unexecuted action confirmation (never visual consent), and re-plans.
  @discardableResult
  func correct(
    _ text: String,
    id: UUID = UUID(),
    source: AgentInputSource = .typed,
    requireCompleteClause: Bool? = nil
  ) -> AgentCommandResult {
    steer(
      text,
      kind: .correction,
      id: id,
      source: source,
      requireCompleteClause: requireCompleteClause
    )
  }

  /// Submits a validated mid-task steering directive to the active session.
  /// Non-blocked apps explicitly named in `text` are passed through to `AgentLoop`.
  @discardableResult
  func steer(
    _ text: String,
    kind: AgentSteerKind,
    id: UUID = UUID(),
    source: AgentInputSource = .typed,
    requireCompleteClause: Bool? = nil
  ) -> AgentCommandResult {
    if let chain, loop.state.isActive,
      let clean = loop.clean(text, source: source, requireCompleteClause: requireCompleteClause),
      chain.hear(clean, id: id, isCorrection: kind == .correction)
    {
      if loop.isPaused { resume() }
      return .accepted(directiveID: id, revision: 0, interruptedPlanning: false)
    }
    // The last job is over and only the report is missing: this is the next request.
    if loop.isInChain, !loop.isPartRunning { return .ignoredInactive }
    let named = AgentPolicy.appsNamed(in: text, installed: Array(Desktop.apps.keys))
    let result = loop.steer(
      text,
      kind: kind,
      id: id,
      source: source,
      requireCompleteClause: requireCompleteClause,
      grantedApps: named
    )
    // A new instruction to a paused task means that it should go on with it.
    if case .accepted = result, loop.isPaused { resume() }
    return result
  }

  /// Pauses the active session at the next safe boundary without discarding pending approvals/questions.
  @discardableResult
  func pause(_ reason: String = "Paused by user.") -> Bool {
    loop.pause(reason)
  }

  /// Resumes a paused session without auto-approving or discarding pending approvals/questions.
  @discardableResult
  func resume() -> Bool {
    takeover.begin(at: ProcessInfo.processInfo.systemUptime)
    return loop.resume()
  }

  /// Stops the active session immediately, ends its visual session, and halts screen capture.
  func stop(_ reason: String = "Stopped.") {
    endActiveVisualSession(reason: reason)
    capture.emergencyStop(reason: reason)
    loop.stop(reason)
  }

  /// Resolves the active action confirmation at most once when `id` matches.
  @discardableResult
  func respond(id: UUID, approved: Bool) -> Bool {
    loop.respond(id: id, approved: approved)
  }

  /// Answers the active non-visual question at most once when `id` matches.
  @discardableResult
  func answer(id: UUID, text: String) -> Bool {
    loop.answer(id: id, text: text)
  }

  /// Stops the active task and revokes visual consent for the disconnected account.
  func stopIfUsing(account: ProviderAccountRef, reason: String) {
    capture.revokeConsent(for: account)
    guard loop.state.isActive, activeAccount == account else { return }
    endActiveVisualSession(reason: reason)
    capture.emergencyStop(reason: reason)
    loop.stop(reason)
  }

  private func changed(_ state: AgentLoop.State) {
    if state.isActive { chain?.loopChanged(state) } else { chain?.loopEnded() }
    switch state {
    case .confirming, .asking: isWaitingForUser = true
    default:
      // The pointer still leaves the button that was just pressed.
      if isWaitingForUser { takeover.begin(at: ProcessInfo.processInfo.systemUptime) }
      isWaitingForUser = false
    }
    if state == .idle {
      endActiveVisualSession(reason: "Session reset.")
      clearObservationStatus()
      closePanel()
    } else if !state.isActive {
      clearObservationStatus()
      finish()
    }
    onChange?(state)
  }

  private func clearObservationStatus() {
    guard !observationStatus.isEmpty else { return }
    observationStatus = ""
    onObservationStatus?("")
  }

  private func closePanel() {
    panel?.close()
    panel = nil
  }

  private func finish() {
    // A successful Quick Bar turn can be followed by another in the same visible session.
    if case .finished = loop.state, fromBar {
      // QuickBar.agentChanged closes the session if the overlay was dismissed.
    } else {
      endActiveVisualSession(reason: "Task ended.")
    }
    capture.emergencyStop(reason: "Task ended.")
    loop.captureHook = capture
    // They hold the lanes, the list of sites and the way to the credentials.
    chain = nil
    beginChain = nil
    world.end()
    activeSelection = nil
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    // The bar shows the result, over the app the user is in.
    guard !fromBar else { return }
    closePanel()
    NSApp.activate()
    (origin ?? window)?.makeKeyAndOrderFront(nil)
  }

  private var window: NSWindow? {
    NSApp.windows.first { $0.title.hasPrefix("Windwake") }
  }

  /// The card in the corner of the screen, over every Space and full-screen app, so that questions
  /// and Stop are always in reach. It never takes the front from the app being worked in.
  private func float() {
    guard panel == nil, let area = (window?.screen ?? .main)?.visibleFrame else { return }
    let size = NSSize(width: 400, height: 80)
    let panel = KeyPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    panel.title = "Agent"
    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    let corner = NSPoint(x: area.maxX - size.width - 16, y: area.maxY - 16)
    let host = NSHostingView(
      rootView: AgentCard(
        loop: loop,
        isListening: isListening,
        onResume: { [weak self] in self?.resume() },
        observationStatus: { [weak self] in self?.observationStatus ?? "" }
      )
      .frame(width: size.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak panel] height in
          // Grows downward from the corner.
          panel?.setFrame(
            NSRect(x: corner.x, y: corner.y - height, width: size.width, height: height),
            display: true)
        })
    host.sizingOptions = []
    panel.contentView = host
    panel.setFrame(
      NSRect(x: corner.x, y: corner.y - size.height, width: size.width, height: size.height),
      display: true)
    panel.orderFrontRegardless()
    self.panel = panel
  }
}
