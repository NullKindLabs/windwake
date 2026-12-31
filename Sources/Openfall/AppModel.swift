import AVFoundation
import AppKit
import OpenfallCore
import SwiftUI

/// Compatibility alias while callers migrate to `OpenCodeKeyStore`.
enum KeyStore {
  static func load() -> String? { OpenCodeKeyStore.load() }
  static func save(_ key: String) -> Bool { OpenCodeKeyStore.save(key) }
  static func remove() { OpenCodeKeyStore.remove() }
}

/// What the window, the bar and the agent share for as long as Windwake runs.
@MainActor @Observable final class AppModel {
  /// One request of this session. Kept in memory only.
  struct Activity: Identifiable {
    enum Outcome { case running, done, failed, stopped }
    let id = UUID()
    var request: String
    let date = Date()
    var outcome: Outcome
    var result: String
    var origin: TaskOrigin = .unknown
    /// Asked for by a coding agent. Only that can ask for it again, never the user's own name for it.
    var isForeign = false
    var performanceSummary: String? = nil
    var performanceDetail: String? = nil
  }

  let agent = AgentController()
  /// Does the simple requests on this Mac.
  let localModel = LocalModel()
  var capture: ScreenCaptureController { agent.capture }
  /// Real interactive session UUID (distinct from the active task ID), nil when idle/ended.
  var activeSessionID: UUID? { agent.activeSessionID }
  let speech = LocalSpeechService.shared
  let bar: QuickBar
  let visited = BrowserHistory()
  let providers = ProviderController()
  let kept = KeptRequests(file: KeptRequests.defaultFile)
  let background = BackgroundTasks()
  let recorder = Recorder()
  let door = AgentDoor()
  let updater = Updater()
  /// What the user means by "this".
  @ObservationIgnored let finger = Finger()
  let miniApps = MiniApps(folder: KeptRequests.defaultFile.deletingLastPathComponent().appending(path: "mini-apps"))
  /// The request being started is about the app in front, without naming it.
  @ObservationIgnored private var isAboutFrontApp = false
  private(set) var activity: [Activity] = []
  /// Origin of the active or most recently started agent task, preserved after `AgentController` clears selection.
  private(set) var lastRunOrigin: TaskOrigin = .unknown
  /// Latest coherent session snapshot from `AgentLoop.onSessionChange`, stored observably so
  /// SwiftUI refreshes when observation-ignored inference stages change.
  private(set) var agentSessionSnapshot: AgentSessionSnapshot?
  /// Latest measured performance feedback from local commands or agent tasks.
  private(set) var lastPerformance: PerformanceFeedback?
  var settingsPage = SettingsPage.general
  @ObservationIgnored private var hasStarted = false
  @ObservationIgnored private var openSettingsHandler: (id: UUID, action: @MainActor () -> Void)?
  /// Bounded stable-ID ledger for local voice controls (stop/pause/resume/dismiss).
  @ObservationIgnored private var handledVoiceLocalIDs: Set<UUID> = []
  @ObservationIgnored private var handledVoiceLocalOrder: [UUID] = []
  /// Coalesces permission notifications so repeated activation/accessibility events issue one TCC scan.
  @ObservationIgnored private var permissionCheckTask: Task<Void, Never>?
  @ObservationIgnored private var lastPermissionCheck: ContinuousClock.Instant?

  var microphoneStatus: MicrophonePermissionState { .from(microphone) }

  var speechStatusSummary: SpeechStatusSummary {
    SpeechStatusSummary.from(
      readiness: .from(speech.readiness, selectedModelName: speech.selectedModel?.displayName),
      isRefreshing: speech.isRefreshing,
      micStatus: microphoneStatus
    )
  }

  /// What still keeps Windwake from working, the most important first.
  enum Missing: Identifiable {
    case key, localModel, control, speech, microphone
    var id: Self { self }
    var title: String {
      switch self {
      case .key: "AI provider"
      case .localModel: "Model on this Mac"
      case .control: "Accessibility"
      case .speech: "Local speech"
      case .microphone: "Microphone"
      }
    }
    var detail: String {
      switch self {
      case .key:
        "Needed for longer tasks. Add an OpenCode key or connect ChatGPT. Opening apps and sites works without one."
      case .localModel: "“This Mac only” needs it. Download it once in Settings → AI, or choose another mode there."
      case .control: "Lets Windwake read and use your apps."
      case .speech:
        "On-device speech recognition isn’t ready yet. Set it up in Voice settings; typing works without it."
      case .microphone: "Used only while the bar listens."
      }
    }
    var button: String {
      switch self {
      case .key, .localModel, .speech: "Set up"
      case .control, .microphone: "Allow"
      }
    }
  }
  var missing: [Missing] {
    var result: [Missing] = []
    if isLocalOnly {
      if localModel.blocker != nil { result.append(.localModel) }
    } else if !providers.hasActiveCredential || providers.missingPreviousModelID != nil
      || providers.selectedModel == nil
    {
      result.append(.key)
    }
    if !canControl { result.append(.control) }
    if !speech.isReady { result.append(.speech) } else if microphone != .authorized { result.append(.microphone) }
    return result
  }
  /// The user wants no request to go to an AI provider.
  var isLocalOnly: Bool { localModel.mode == .local }
  private(set) var tokens = 0
  @ObservationIgnored private var countedTokens = 0

  var key: String {
    get { providers.key }
    set { providers.key = newValue }
  }
  var isKeySaved: Bool { providers.isKeySaved }
  var hasSavedKey: Bool { providers.hasSavedKey }
  var provider: Provider {
    get { providers.provider }
    set { providers.provider = newValue }
  }
  /// The result of the last connection test.
  var connection: (isGood: Bool, text: String)? { providers.connection }
  var isTesting: Bool { providers.isTesting }

  var approvals: Approvals {
    didSet {
      UserDefaults.standard.set(approvals.everyday, forKey: "asksEveryday")
      UserDefaults.standard.set(approvals.serious, forKey: "asksSerious")
      UserDefaults.standard.set(
        try? JSONEncoder().encode(approvals.standing), forKey: "standingApprovals")
    }
  }

  /// What was used today, and what it may cost. Kept only on this Mac.
  private(set) var spent = SpendingDay()
  /// US dollars a day; nil for no limit.
  var dailyLimit: Double? {
    didSet {
      UserDefaults.standard.set(dailyLimit ?? 0, forKey: "dailyLimit")
      Spending.shared.setLimit(dailyLimit, plansCount: limitsPlans)
    }
  }
  /// What a plan covers counts for the limit too.
  var limitsPlans: Bool {
    didSet {
      UserDefaults.standard.set(limitsPlans, forKey: "limitsPlans")
      Spending.shared.setLimit(dailyLimit, plansCount: limitsPlans)
    }
  }

  private(set) var canControl = AXIsProcessTrusted()
  private(set) var microphone = AVCaptureDevice.authorizationStatus(for: .audio)

  init() {
    bar = QuickBar(speech: speech)
    let defaults = UserDefaults.standard
    approvals = Approvals(
      everyday: defaults.bool(forKey: "asksEveryday"),
      serious: defaults.object(forKey: "asksSerious") as? Bool ?? true,
      standing: defaults.data(forKey: "standingApprovals")
        .flatMap { try? JSONDecoder().decode(Set<StandingApproval>.self, from: $0) } ?? [])
    let limit = defaults.object(forKey: "dailyLimit") as? Double ?? 5
    dailyLimit = limit > 0 ? limit : nil
    limitsPlans = defaults.bool(forKey: "limitsPlans")
    // The initial permission properties above already sampled TCC once at launch.
    lastPermissionCheck = ContinuousClock.now
  }

  /// Registers SwiftUI's `openSettings` action while `HomeWindow` is mounted.
  func setOpenSettingsHandler(id: UUID, _ action: (@MainActor () -> Void)?) {
    if let action {
      openSettingsHandler = (id, action)
    } else if openSettingsHandler?.id == id {
      openSettingsHandler = nil
    }
  }

  /// Opens the Settings window on `page`, falling back to AppKit before `HomeWindow` appears.
  func openSettings(page: SettingsPage) {
    settingsPage = page
    NSApp.activate()
    if let openSettingsHandler {
      openSettingsHandler.action()
    } else {
      _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
  }

  /// Starts app-wide services, global shortcuts, and bar/settings hooks once.
  func start() {
    guard !hasStarted else { return }
    hasStarted = true
    let saved = UserDefaults.standard.data(forKey: "spendingDay").flatMap { try? JSONDecoder().decode(SpendingDay.self, from: $0) }
    Spending.shared.setLimit(dailyLimit, plansCount: limitsPlans)
    Spending.shared.begin(with: saved) { day in
      if let data = try? JSONEncoder().encode(day) { UserDefaults.standard.set(data, forKey: "spendingDay") }
      Task { @MainActor [weak self] in self?.spent = day }
    }
    spent = Spending.shared.day
    agent.loop.goOnToday = { Spending.shared.goOnToday() }
    background.goOnToday = { Spending.shared.goOnToday() }
    providers.onTokensUsed = { [weak self] used in self?.tokens += used }
    providers.onDisconnectAccount = { [weak self] account in
      self?.capture.revokeConsent(for: account)
      self?.agent.stopIfUsing(account: account, reason: "Account disconnected.")
    }
    providers.onSelectionChange = { [weak self] selection in
      self?.agent.handleProviderSelectionChange(to: selection)
    }
    providers.onKeyChanged = { [weak self] _ in
      guard let self else { return }
      capture.resetVisualPermissionForKeyChange()
      // A running task still holds the old key.
      if agent.activeAccount?.provider.isOpenCode == true { agent.stop("The API key changed.") }
    }
    providers.start()
    // The model on this Mac reads no pictures, so nobody is asked for them.
    capture.currentSelection = { [weak self] in
      guard let self, !isLocalOnly else { return nil }
      return providers.activeSelection
    }
    localModel.onModeChange = { [weak self] in
      guard let self else { return }
      if agent.loop.state.isActive, !agent.loop.isForeign { agent.stop("Stopped: you changed who does the thinking.") }
      agent.handleProviderSelectionChange(to: isLocalOnly ? nil : providers.activeSelection)
      if !isLocalOnly { providers.refreshCatalog(force: false) }
    }
    capture.personKeyForAccount = { [weak self] account in
      if account.provider == .chatGPT,
        let profile = self?.providers.chatGPTProfiles.first(where: { $0.accountRef == account })
      {
        return VisualPersonIdentity.hash(
          provider: .chatGPT,
          accountID: account.accountID,
          chatGPTAccountID: profile.chatGPTAccountID,
          email: profile.email,
          issuer: profile.issuer,
          subject: profile.subject
        )
      }
      return account.visualPersonHash()
    }
    capture.migrateLegacyAlwaysShareOnce(
      activeAccount: providers.hasActiveCredential ? providers.activeAccount : nil
    )
    capture.onPermissionOfferChange = { [weak self] offer in
      self?.bar.visualPermissionOfferText = offer.map { "Let \($0.providerName) see your screen?" }
    }
    bar.answerVisualPermission = { [weak self] approved in
      _ = self?.capture.answerVisualPermissionOffer(approved)
    }
    bar.dismissVisualPermissionOffer = { [weak self] in
      self?.capture.dismissVisualPermissionOffer()
    }
    Task {
      await speech.refresh()
      bar.syncVoiceReadiness()
    }

    AppDelegate.toggleBar = { [bar] in bar.toggle() }
    AppDelegate.keepWindow()
    // Looks through the app folders once, which takes a moment, before anything asks for it.
    Task.detached(priority: .utility) { _ = InstalledApps.catalog }
    watchPermissions()
    visited.refresh()
    bar.task = agent.loop
    bar.jobs = { [agent] in agent.chain?.jobs ?? [] }
    AgentPointer.shared.onTarget = { [weak self] in self?.bar.makeRoom(for: $0) }
    agent.loop.approvals = { [weak self] in self?.approvals ?? .all }
    agent.loop.onStandingApproval = { [weak self] in self?.approvals.standing.insert($0) }
    agent.isListening = { [bar] in bar.isAnswering }
    agent.onChange = { [weak self] in self?.changed($0) }
    agent.onObservationStatus = { [weak self] status in
      self?.bar.observationStatus = status
    }
    bar.sites = { [visited] in visited.book }
    bar.onOpen = { [visited, finger] in
      visited.refresh()
      finger.begin()
    }
    bar.onWords = { [finger] in finger.heard($0) }
    agent.loop.pointed = { [weak self] in
      guard let self else { return nil }
      return await finger.read(agent.loop.goal)
    }
    bar.isAgentActive = { [agent] in agent.loop.state.isActive }
    bar.answerAgent = { [agent] in agent.loop.answer($0) }
    bar.stopAgent = { [agent] in agent.stop("Stopped by voice.") }
    bar.resumeAgent = { [agent] _ in
      agent.resume()
      return nil
    }
    bar.endVisualSession = { [weak self] reason in
      self?.agent.endActiveVisualSession(reason: reason)
    }
    bar.stopCapture = { [weak self] reason in
      self?.capture.emergencyStop(reason: reason)
    }
    bar.cancelInFlightRequests = { _ in
      (Planner.defaultTransport as? EphemeralHTTPTransport)?.cancelAll()
    }
    bar.agentSessionSnapshot = { [weak self] in self?.agent.sessionSnapshot }
    bar.steerAgent = { [weak self] instruction in
      self?.submitRedirect(instruction, id: nil, source: .typed)
    }
    bar.steerAgentWithSource = { [weak self] instruction, id, source in
      self?.submitRedirect(
        instruction,
        id: id,
        source: source == .voice ? .voice : .typed,
        requireCompleteClause: source == .voice ? true : nil
      )
    }
    bar.safeClauseHandler = { [weak self] text, id in
      guard let self, self.bar.acceptsVoiceSafeClauses else { return false }
      guard !self.bar.isConfirming, !self.bar.isAsking, !self.bar.isVisualConsentPending else {
        return false
      }
      let decision = VoiceDirectiveIntent.resolve(
        text,
        id: id,
        source: .voice,
        pathway: .stableClause,
        host: self.voiceDirectiveHostState
      )
      let directive = decision.directiveText ?? text
      if self.agent.loop.state.isActive {
        switch decision.intent {
        case .local(let command):
          return self.performVoiceLocalCommand(command, id: id)
        case .appendClause:
          switch self.agent.appendClause(
            directive, id: id, source: .voice, requireCompleteClause: true)
          {
          case .accepted, .ignoredDuplicate:
            return true
          case .ignoredInactive:
            // Busy-state race: the task ended between the state check and append. A complete safe
            // local action may still dispatch early; other text stays for the final transcript.
            return self.bar.earlyDispatchSafeLocalAction(text: text, id: id)
          case .rejected:
            return false
          }
        case .correction:
          switch self.agent.correct(
            directive, id: id, source: .voice, requireCompleteClause: true)
          {
          case .accepted, .ignoredDuplicate:
            return true
          case .ignoredInactive:
            break
          case .rejected:
            return false
          }
        case .hold, .blocked:
          return false
        }
      }
      switch decision.intent {
      case .local(let command):
        return self.performVoiceLocalCommand(command, id: id)
      case .hold, .blocked:
        return false
      case .appendClause, .correction:
        return self.bar.earlyDispatchSafeLocalAction(text: text, id: id)
      }
    }
    bar.pendingConsentSummary = { [weak self] in
      guard let self else { return nil }
      let descriptor = self.capture.visualSharingDescriptor
      if descriptor.isPendingReview { return "Approval needed" }
      if descriptor.isSharingEnabled || descriptor.isCapturing || descriptor.isRecordingLocalReplay {
        return descriptor.shortLabel
      }
      return nil
    }
    bar.onPerformance = { [weak self] feedback in
      self?.applyPerformance(feedback)
    }
    agentSessionSnapshot = agent.sessionSnapshot
    agent.onSessionChange = { [weak self] snapshot in
      self?.agentSessionSnapshot = snapshot
      self?.bar.observeAgentSession(snapshot)
    }
    bar.onInstant = { [weak self] request, result in
      guard let self else { return }
      let performance = self.bar.performance
      let failed = performance?.outcomeLabel == "failed"
      self.record(
        request,
        failed ? .failed : .done,
        result,
        origin: .localCommand,
        performanceSummary: performance?.compactSummary,
        performanceDetail: performance?.detailLine
      )
    }
    bar.agentOrigin = { [weak self] in self?.lastRunOrigin ?? .unknown }
    bar.microphonePermissionOverride = { [weak self] in self?.microphoneStatus ?? .notDetermined }
    bar.aiSummary = { [weak self] in
      guard let self else { return "AI · Remote text" }
      if isLocalOnly { return "AI · This Mac only" }
      return self.providers.hasActiveCredential
        ? self.providers.activeSourceLabel
        : "Local only · No AI provider"
    }
    bar.speechSummary = { [weak self] in
      self?.speechStatusSummary.footerLabel ?? "Speech · Checking…"
    }
    bar.openAISettings = { [weak self] in
      self?.openSettings(page: .ai)
    }
    bar.openSpeechSettings = { [weak self] in
      self?.openSettings(page: .voice)
    }
    bar.openAccessibilitySettings = { [weak self] in
      self?.allowControl()
    }
    bar.openMicrophoneSettings = { [weak self] in
      self?.allowMicrophone()
    }
    bar.onRetry = { [weak self] request in
      guard let self else { return }
      if !self.bar.isOpen, self.bar.panel != nil {
        self.bar.open(docked: false, listens: false)
        self.bar.typed(request)
        self.bar.submit()
      } else {
        self.runAgain(request)
      }
    }
    bar.startAgent = { [weak self] request, front in
      self?.startFromBar(request, front: front) ?? "Windwake is closing."
    }
    bar.onWake = { [weak self] in self?.localModel.wake() }
    agent.brainFor = { [weak self] in self?.localModel.brain(for: $0) ?? $0 }
    agent.mayUseProvider = { [weak self] in self?.isLocalOnly != true }
    bar.startEarlyAgent = { [weak self] request, front, already in
      guard let self else { return "Windwake is closing." }
      return startFromBar(request, front: front, isHearing: true, already: already)
    }
    bar.hearMore = { [weak self] request, isComplete, isCorrected in
      guard let self,
        agent.hear(
          request, isComplete: isComplete, isCorrected: isCorrected, sites: visited.book)
      else { return false }
      if let index = activity.firstIndex(where: { $0.outcome == .running }) {
        activity[index].request = request
      }
      return true
    }
    startKept()
    startDoor()
    startUpdater()
    bar.activate()
  }

  /// New versions. A restart takes away nothing that is still going on.
  private func startUpdater() {
    updater.holds = { [weak self] in
      guard let self else { return [.task] }
      var holds: Set<UpdateHold> = []
      if agent.loop.state.isActive { holds.insert(agent.loop.isForeign ? .agent : .task) }
      if bar.isTakingWords || bar.isStarting || !bar.text.isEmpty { holds.insert(.words) }
      if !background.working.isEmpty || !miniApps.making.isEmpty { holds.insert(.background) }
      if !kept.watches.isEmpty { holds.insert(.watch) }
      if recorder.isOn { holds.insert(.lesson) }
      if localModel.isInstalling || speech.installingModelID != nil { holds.insert(.download) }
      return holds
    }
    updater.tell = { [weak self] in self?.bar.tell($0) }
    updater.endHelpers = { [weak self] in
      guard let self else { return }
      // Coding agents come back by themselves, to the new version.
      door.close()
      localModel.release()
      bar.close()
      await speech.releaseWarmWorkers()
    }
    updater.goOn = { [weak self] in self?.door.begin() }
    bar.updater = updater
    updater.start()
  }

  /// Coding agents, when the user lets them in.
  private func startDoor() {
    door.loop = { [weak self] in self?.agent.loop }
    door.stop = { [weak self] in self?.agent.stop($0) }
    door.start = { [weak self] goal, guest, isKnown, brain in
      guard let self else { return "Windwake is closing." }
      guard !Desktop.isLocked else { return "The screen is locked, so no app can be used. Try again once the user is back." }
      guard !bar.isTakingWords, !bar.isStarting, bar.text.isEmpty, !recorder.isOn else { return "The user is talking to Windwake. Try again in a minute." }
      agent.loop.onForeignAllowed = { [weak self] in self?.door.allowed(guest) }
      if let problem = agent.start(goal: goal, from: guest, isKnown: isKnown, brain: brain) { return problem }
      lastRunOrigin = .localCommand
      record("\(guest.name): \(goal)", .running, "", origin: .localCommand, isForeign: true)
      bar.showForeign()
      return nil
    }
    door.begin()
    // A program must not go on behind the lock screen, not even with steps it has given already.
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.agent.loop.isForeign, self.agent.loop.state.isActive else { return }
        self.agent.stop("The screen was locked.")
      }
    }
  }

  /// Saved names, times and watched windows. What they start goes through the bar like anything else.
  private func startKept() {
    kept.isBusy = { [weak self] in
      guard let self else { return true }
      return agent.loop.state.isActive || bar.isTakingWords || bar.isStarting || !bar.text.isEmpty
    }
    kept.lastRequest = { [weak self] in self?.activity.first { $0.outcome == .done && !$0.isForeign }?.request }
    kept.tell = { [weak self] in self?.bar.tell($0) }
    kept.run = { [weak self] request, app in
      guard let self else { return }
      isAboutFrontApp = app != nil
      bar.runKept(request)
      isAboutFrontApp = false
    }
    kept.ask = { [weak self] in try await self?.ask($0, $1) ?? "" }
    agent.loop.keep = { [weak self] order in
      guard let self else { throw Problem("Windwake is closing.") }
      return try kept.keep(order, in: agent.watchedApp)
    }
    background.brain = { [weak self] in
      guard let self else { return nil }
      if isLocalOnly { return localModel.onlyBrain() }
      guard let selection = providers.selectionSnapshot() else { return nil }
      return ProviderBrain(
        selection: selection, isFast: UserDefaults.standard.bool(forKey: "chatGPTFast"),
        credentialProvider: providers.credentialProvider(for: selection))
    }
    background.approvals = { [weak self] in self?.approvals ?? .all }
    background.onStandingApproval = { [weak self] in self?.approvals.standing.insert($0) }
    background.onNews = { [weak self] item in
      guard let self else { return }
      bar.showBackground()
      guard item.isOver else { return kept.notify("Needs you: \(item.goal)") }
      tokens += item.loop?.tokens ?? 0
      kept.notify(item.status)
      var outcome = Activity.Outcome.done
      if case .stopped = item.state { outcome = .stopped }
      record(item.goal, outcome, item.status, origin: .localCommand)
    }
    background.onEmpty = { [weak self] in self?.bar.backgroundIsEmpty() }
    kept.startInBackground = { [weak self] in
      guard let self else { throw Problem("Windwake is closing.") }
      return try background.start($0)
    }
    miniApps.ask = { [weak self] in try await self?.ask($0, $1, isLong: true) ?? "" }
    miniApps.tell = { [weak self] in self?.bar.tell($0) }
    miniApps.start()
    kept.makeTool = { [miniApps] in try miniApps.make($0, $1) }
    bar.background = background
    bar.openMiniApp = { [miniApps] said in
      guard let app = miniApps.app(named: said) else { return false }
      Task { await miniApps.open(app) }
      return true
    }
    bar.savedRequest = { [kept] in kept.request(named: $0) }
    bar.isTaught = { [kept] in kept.taught($0) != nil }
    bar.recorder = recorder
    recorder.tell = { [weak self] in self?.bar.tell($0) }
    recorder.save = { [kept] in
      try kept.keep(KeptOrder(start: .name($0), request: Lesson.sentence($1), taught: $1), in: nil)
    }
    recorder.onChange = { [weak self] in self?.bar.watchingChanged() }
    kept.startLesson = { [weak self] name in
      guard let self else { throw Problem("Windwake is closing.") }
      try recorder.start(name, in: agent.watchedApp)
      return "I am watching. Do it once, then say “done”."
    }
    bar.kept = kept
    kept.start()
  }

  private func startFromBar(
    _ request: String, front: String?, isHearing: Bool = false, already: [String] = []
  ) -> String? {
    if isLocalOnly, let blocker = localModel.blocker { return blocker }
    guard let selection = isLocalOnly ? LocalModel.selection : providers.selectionSnapshot() else {
      return providers.startBlockerMessage() ?? "Configure an AI provider and model in Settings → AI."
    }
    let credential: @Sendable () async throws -> ProviderCredential =
      if isLocalOnly { { throw Problem(CloudGate.explanation) } } else { providers.credentialProvider(for: selection) }
    let origin = isLocalOnly ? TaskOrigin.localCommand : .remoteProvider(selection.provider.shortName)
    finger.taskBegins()
    // What the pointer is on may lie beside the app in front.
    let pointed = Pointed.isMeant(by: request) ? finger.found?.pointed : nil
    let front = pointed?.place != nil && pointed.map { Desktop.running($0.app) != nil } == true ? pointed?.app : front
    let problem = agent.start(
      goal: request, target: front ?? "", selection: selection,
      credentialProvider: credential, fromBar: true,
      // What was opened for this request a moment ago is what the rest of it is about.
      usesTarget: front != nil && (BarRoute.meansFrontApp(request) || !already.isEmpty || isAboutFrontApp),
      sites: visited.book,
      isHearing: isHearing, isGuess: isHearing && bar.earlyIsGuess, already: already, taught: kept.taught(request) ?? [],
      wordsLeft: { [bar] in bar.wordsLeft(of: $0) })
    if problem == nil {
      lastRunOrigin = origin
      record(request, .running, "", origin: origin)
    }
    return problem
  }

  /// One reply outside of any task.
  private func ask(_ system: String, _ user: String, isLong: Bool = false) async throws -> String {
    if isLocalOnly { return try await localModel.ask(system, user, isLong: isLong) }
    guard let selection = providers.selectionSnapshot() else { throw Problem("No AI provider is set up.") }
    let brain = ProviderBrain(
      selection: selection, isLong: isLong, transport: isLong ? Planner.patientTransport : Planner.defaultTransport,
      credentialProvider: providers.credentialProvider(for: selection))
    let (text, used) = try await brain.reply(system: system, user: user)
    tokens += used
    return text
  }

  func record(
    _ request: String,
    _ outcome: Activity.Outcome,
    _ result: String,
    origin: TaskOrigin = .unknown,
    isForeign: Bool = false,
    performanceSummary: String? = nil,
    performanceDetail: String? = nil
  ) {
    activity.insert(
      Activity(
        request: request,
        outcome: outcome,
        result: result,
        origin: origin,
        isForeign: isForeign,
        performanceSummary: performanceSummary,
        performanceDetail: performanceDetail
      ),
      at: 0
    )
    if activity.count > 50 { activity.removeLast() }
  }
  private func submitRedirect(
    _ instruction: String,
    id: UUID?,
    source: AgentInputSource,
    requireCompleteClause: Bool? = nil
  ) -> String? {
    if source == .voice {
      return submitVoiceDirective(
        instruction,
        id: id ?? UUID(),
        pathway: .finalTranscript
      )
    }
    let result: AgentCommandResult
    if let id {
      result = agent.correct(
        instruction, id: id, source: source, requireCompleteClause: requireCompleteClause)
    } else {
      result = agent.correct(
        instruction, source: source, requireCompleteClause: requireCompleteClause)
    }
    switch result {
    case .accepted:
      return nil
    case .ignoredDuplicate:
      return "That redirect was already sent."
    case .ignoredInactive:
      return "No task is running."
    case .rejected(let reason):
      return reason
    }
  }

  /// Routes a classified spoken final directive to local control, `appendClause`, or an explicit
  /// `correct`, preserving the caller's stable ID and the final transcript's original text.
  private func submitVoiceDirective(
    _ text: String,
    id: UUID,
    pathway: VoiceDirectivePathway
  ) -> String? {
    let decision = VoiceDirectiveIntent.resolve(
      text,
      id: id,
      source: .voice,
      pathway: pathway,
      host: voiceDirectiveHostState
    )
    let directive = decision.directiveText ?? text
    switch decision.intent {
    case .appendClause:
      switch agent.appendClause(
        directive, id: decision.id, source: .voice, requireCompleteClause: true)
      {
      case .accepted, .ignoredDuplicate:
        return nil
      case .ignoredInactive:
        return "No task is running."
      case .rejected(let reason):
        return reason
      }
    case .correction:
      switch agent.correct(
        directive, id: decision.id, source: .voice, requireCompleteClause: true)
      {
      case .accepted, .ignoredDuplicate:
        return nil
      case .ignoredInactive:
        return "No task is running."
      case .rejected(let reason):
        return reason
      }
    case .local(let command):
      return performVoiceLocalCommand(command, id: decision.id) ? nil : "No task is running."
    case .hold(let reason):
      return reason.message
    case .blocked(let reason):
      return reason.message
    }
  }

  /// Snapshot of prompt/session state used to hold spoken directives that must not bypass a
  /// pending approval, question, or visual-consent prompt.
  private var voiceDirectiveHostState: VoiceDirectiveHostState {
    let snapshot = agent.sessionSnapshot
    let visual = bar.isVisualConsentPending
    return VoiceDirectiveHostState(
      isTaskActive: agent.loop.state.isActive || snapshot.phase.isActive,
      isPaused: agent.isPaused || snapshot.isPaused,
      isConfirming: bar.isConfirming || snapshot.pendingConfirmationID != nil,
      isAsking: snapshot.pendingQuestionID != nil || (bar.isAsking && !visual),
      isVisualConsentPending: visual
    )
  }

  /// Executes a local spoken control at most once per stable voice directive ID. Local controls
  /// never approve actions, answer questions, or resolve visual consent.
  @discardableResult
  private func performVoiceLocalCommand(_ command: VoiceLocalCommand, id: UUID) -> Bool {
    guard claimVoiceLocalCommand(id) else { return true }
    switch command {
    case .stop:
      guard agent.loop.state.isActive else { return true }
      stopActiveTask(reason: "Stopped by voice.")
    case .pause:
      guard agent.loop.state.isActive, !agent.isPaused else { return true }
      _ = agent.pause("Paused by voice.")
    case .resume:
      guard agent.loop.state.isActive, agent.isPaused else { return true }
      _ = agent.resume()
    case .dismiss:
      dismissOverlay()
    }
    return true
  }

  private func claimVoiceLocalCommand(_ id: UUID) -> Bool {
    guard handledVoiceLocalIDs.insert(id).inserted else { return false }
    handledVoiceLocalOrder.append(id)
    if handledVoiceLocalOrder.count > 512 {
      handledVoiceLocalIDs.remove(handledVoiceLocalOrder.removeFirst())
    }
    return true
  }
  func stopActiveTask(reason: String = "Stopped by user.") {
    bar.stopActiveTask(reason: reason)
  }
  func dismissOverlay() {
    bar.dismiss()
  }
  private func applyPerformance(_ feedback: PerformanceFeedback) {
    lastPerformance = feedback
    guard let index = activity.firstIndex(where: { $0.outcome == .running })
      ?? activity.indices.first
    else { return }
    activity[index].performanceSummary = feedback.compactSummary
    activity[index].performanceDetail = detailedPerformanceLine(
      feedback.detailLine, request: activity[index].request)
  }
  private func detailedPerformanceLine(_ base: String, request: String) -> String {
    guard !agent.loop.requestRecords.isEmpty, request == agent.loop.goal else { return base }
    let summary = agent.loop.timingSummary
    guard !summary.isEmpty, !base.contains(summary) else { return base }
    return base.isEmpty ? summary : "\(base) · \(summary)"
  }

  func runAgain(_ request: String) {
    if !bar.isOpen { bar.open(docked: true, listens: false) }
    bar.typed(request)
    bar.submit()
  }
  func clearActivity() { activity.removeAll { $0.outcome != .running } }

  private func changed(_ state: AgentLoop.State) {
    door.changed(state)
    bar.agentChanged(state)
    if !state.isActive {
      tokens += agent.loop.tokens - countedTokens
      countedTokens = agent.loop.tokens
    }
    if let perf = bar.performance { lastPerformance = perf }
    guard let index = activity.firstIndex(where: { $0.outcome == .running }) else { return }
    if let perf = bar.performance {
      activity[index].performanceSummary = perf.compactSummary
      activity[index].performanceDetail = detailedPerformanceLine(
        perf.detailLine, request: activity[index].request)
    }
    switch state {
    case .finished(let text):
      activity[index].outcome = .done
      activity[index].result = text
      if activity[index].origin == .unknown { activity[index].origin = lastRunOrigin }
    case .stopped(let reason):
      let safe = FailureDiagnostics.sanitize(reason, maxLength: 260)
      activity[index].outcome = .stopped
      activity[index].result = safe
      if activity[index].origin == .unknown { activity[index].origin = lastRunOrigin }
    default: break
    }
  }

  // MARK: Provider Credentials & Connection

  func saveKey() { providers.saveKey() }
  /// Takes the OpenCode key out of the Keychain; it stays in use until Windwake quits.
  func forgetKey() { providers.forgetKey() }
  func testConnection() { providers.testConnection() }

  // MARK: Permissions

  /// The switches are in System Settings. macOS says when the one for Accessibility changes, a
  /// moment before it counts; the other is looked at when the user comes back.
  private func watchPermissions() {
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.schedulePermissionCheck(after: .milliseconds(300))
      }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.schedulePermissionCheck() }
    }
  }

  /// Requests one permission scan, coalescing notification bursts and capping TCC reads.
  /// Permission state is still refreshed on live activation/accessibility notifications.
  private func schedulePermissionCheck(after delay: Duration = .zero) {
    guard permissionCheckTask == nil else { return }
    let minimumInterval = Duration.milliseconds(250)
    let now = ContinuousClock.now
    var wait = delay
    if let lastPermissionCheck {
      let elapsed = now - lastPermissionCheck
      if elapsed < minimumInterval {
        wait = max(wait, minimumInterval - elapsed)
      }
    }
    permissionCheckTask = Task { @MainActor [weak self] in
      if wait > .zero { try? await Task.sleep(for: wait) }
      guard let self, !Task.isCancelled else { return }
      self.permissionCheckTask = nil
      self.checkPermissions()
    }
  }

  func checkPermissions() {
    permissionCheckTask?.cancel()
    permissionCheckTask = nil
    lastPermissionCheck = ContinuousClock.now
    // Setting a value again would redraw the window.
    let control = AXIsProcessTrusted()
    if control != canControl { canControl = control }
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    if status != microphone {
      microphone = status
      bar.syncVoiceReadiness()
    }
    capture.checkPermission()
  }
  func allowControl() {
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    openSettings("Privacy_Accessibility")
  }
  func allowMicrophone() {
    guard microphone == .notDetermined else { return openSettings("Privacy_Microphone") }
    Task {
      _ = await AVCaptureDevice.requestAccess(for: .audio)
      checkPermissions()
    }
  }
  private func openSettings(_ pane: String) {
    NSWorkspace.shared.open(
      URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
  }
}
