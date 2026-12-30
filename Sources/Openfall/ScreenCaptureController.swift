import Foundation
import OpenfallCore
#if canImport(AppKit)
  import AppKit
#endif
#if canImport(ScreenCaptureKit)
  import ScreenCaptureKit
#endif

/// Thread-safe snapshot checked synchronously right before every image HTTP send (including retries).
private final class LiveImageGuardState: @unchecked Sendable {
  struct Snapshot: Sendable {
    var consentGeneration: UInt64 = 0
    var stateGeneration: UInt64 = 0
    var activeTaskID: UUID?
    var activeAccount: ProviderAccountRef?
    var modelID: String?
    var exclusions: CaptureExclusions = CaptureExclusions()
    var maxFrameAgeSeconds: TimeInterval = CapturePolicy.accessibilityDefault.maxFrameAgeSeconds
    var capturedAt: Date?
    var frameAppName: String?
    var frameBundleID: String?
    var frameWindowID: UInt32?
    var allowed = false
  }
  private let lock = NSLock()
  private var snapshot = Snapshot()

  func update(_ mutate: (inout Snapshot) -> Void) {
    lock.withLock { mutate(&snapshot) }
  }
  func read() -> Snapshot {
    lock.withLock { snapshot }
  }
}

/// Optional test seams allowing real `ScreenCaptureController` instances to run fully offline.
struct CaptureControllerTestHooks {
  var preflightPermission: (() -> Bool)?
  var isSecureInputActive: (() -> Bool)?
  var resolveRunningApp: ((String) -> (bundleID: String?, pid: pid_t?))?
  var now: (@Sendable () -> Date)?
  var onStopUploadStream: ((String) -> Void)?
  var onStartLocalReplay: (() -> Void)?
  var hasActiveUploadStream: (() -> Bool)?
}

/// Coordinates observation mode, ScreenCaptureKit permissions, target selection, exclusions,
/// task-scoped live capture, optional local MP4 replay recording, local preview, and teardown.
@MainActor @Observable final class ScreenCaptureController: VisualCaptureHook {
  private static let policyKey = "windwake.capture.policy.v1"
  private static let persistentConsentKey = "windwake.capture.persistentConsent.v1"
  private static let alwaysSharesKey = "windwake.capture.alwaysSharesWith.v1"
  private static let visualPermissionsKey = "windwake.capture.visualPermissionByPerson.v1"

  var policy: CapturePolicy {
    didSet {
      guard policy != oldValue else { return }
      persistPolicy()
      let previous = oldValue
      if policy.mode == .accessibility {
        publishGuardState(bumpConsent: true, bumpState: true)
        consentStore.revokeAll(reason: .accessibilityMode)
        clearPendingPreview()
        resetLiveStreamState()
        scheduleLiveSessionStop(reason: "Switched to Accessibility-only mode.", abortedForSensitivity: false)
      } else if policy.mode == .screenshot && previous.mode.streamsLive {
        publishGuardState(bumpState: true)
        if pendingPreviewFrame?.source == .liveSample {
          clearPendingPreview()
        }
        resetLiveStreamState()
        scheduleLiveSessionStop(reason: "Switched to still Screenshot mode.", abortedForSensitivity: false)
      } else if policy.mode == .live && previous.mode != .live {
        publishGuardState(bumpState: true)
        if pendingPreviewFrame?.source == .still {
          clearPendingPreview()
        }
        resetLiveStreamState()
        scheduleLiveSessionStop(reason: "Switched to Live capture mode.", abortedForSensitivity: false)
        restartLiveStreamIfTaskActive()
      } else if policy.mode == .adaptive && previous.mode == .live && !policy.effectiveLocalReplayRecordingEnabled {
        publishGuardState(bumpState: true)
        resetLiveStreamState()
        scheduleLiveSessionStop(reason: "Switched to Adaptive mode.", abortedForSensitivity: false)
      } else if policy.target != previous.target {
        publishGuardState(bumpConsent: true, bumpState: true)
        clearPendingPreview()
        activeTarget = nil
        resetLiveStreamState()
        if previous.mode.streamsLive {
          scheduleLiveSessionStop(reason: "Capture target changed.", abortedForSensitivity: false)
        }
        restartLiveStreamIfTaskActive()
      } else if policy.exclusions != previous.exclusions {
        publishGuardState(bumpConsent: true, bumpState: true)
        resetLiveStreamState()
        if let frame = pendingPreviewFrame,
          policy.exclusions.isExcludedWindow(
            windowID: frame.targetWindowID,
            ownerName: frame.targetAppName,
            ownerBundleID: frame.targetBundleID
          )
        {
          clearPendingPreview()
        }
        scheduleLiveSessionStop(reason: "Capture exclusions changed.", abortedForSensitivity: false)
        restartLiveStreamIfTaskActive()
      } else if policy.requiresLiveStreamRestart(comparedTo: previous) {
        publishGuardState(bumpState: true)
        resetLiveStreamState()
        let reason = policy.effectiveLocalReplayRecordingEnabled != previous.effectiveLocalReplayRecordingEnabled
          ? (policy.effectiveLocalReplayRecordingEnabled ? "Local replay recording turned on." : "Local replay recording turned off.")
          : "Capture stream settings changed."
        scheduleLiveSessionStop(reason: reason, abortedForSensitivity: false)
        restartLiveStreamIfTaskActive()
      }
      let expired = handleCapturePolicyChange(from: previous, to: policy)
      if expired || previous.mode != policy.mode || previous.target != policy.target
        || previous.exclusions != policy.exclusions
      {
        publishGuardState(bumpConsent: true, bumpState: false)
      } else {
        publishGuardState()
      }
      if previous.mode != policy.mode {
        visualConsentPromptTracker.resetAll()
        clearPendingPreview()
      }
      refreshConsentSummary()
      refreshStatus()
    }
  }

  private(set) var status: CaptureStatus = .accessibilityOnly
  private(set) var liveStreamState: LiveStreamState = .idle
  private(set) var droppedStaleFrames: Int = 0
  private(set) var droppedBufferFrames: Int = 0
  private(set) var lastLiveFrameAt: Date?
  private(set) var permissionGranted: Bool = false
  private(set) var availableDisplays: [CaptureDisplayOption] = []
  private(set) var availableApps: [CaptureAppOption] = []
  private(set) var availableWindows: [CaptureWindowOption] = []
  private(set) var pendingPreviewFrame: CapturedFrame?
  var showsLocalPreview = false
  private(set) var lastReplay: ScreenReplayRecord?
  private(set) var replays: [ScreenReplayRecord] = []
  private(set) var lastError: String?
  private(set) var consentSummary: String = "Remote visual upload off"
  var showsReplaySheet = false
  /// Pure per-person permission state (stores SHA-256 hash -> `"yes"` / `"no"` only; absent = `undecided`).
  private var permissionState = VisualPermissionState() {
    didSet {
      let raw = permissionState.rawDictionary
      if raw != oldValue.rawDictionary {
        defaults.set(raw, forKey: Self.visualPermissionsKey)
      }
      if permissionState.pendingOffer != oldValue.pendingOffer {
        onPermissionOfferChange?(permissionState.pendingOffer)
      }
      publishGuardState()
    }
  }
  /// Small non-blocking offer shown when the signed-in person is `.undecided`.
  var pendingVisualPermissionOffer: VisualPermissionOffer? { permissionState.pendingOffer }
  /// Computes the hashed person identity for an account, or `nil` if identity parts are missing.
  @ObservationIgnored var personKeyForAccount: ((ProviderAccountRef) -> String?)?
  @ObservationIgnored var onPermissionOfferChange: ((VisualPermissionOffer?) -> Void)?

  @ObservationIgnored let consentStore = VisualConsentStore()
  @ObservationIgnored let replayStore: ScreenReplayStore
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let testHooks: CaptureControllerTestHooks
  @ObservationIgnored private let liveImageGuard = LiveImageGuardState()
  @ObservationIgnored var currentSelection: () -> ModelSelection? = { nil }
  @ObservationIgnored var onStatusMessage: ((String) -> Void)?

  @ObservationIgnored private var activeTaskID: UUID?
  @ObservationIgnored private(set) var activeSessionID: UUID?
  @ObservationIgnored let visualConsentPromptTracker = VisualConsentPromptTracker()
  @ObservationIgnored private var activeTarget: ActiveCaptureTarget?
  @ObservationIgnored private var activeAllowedApps: Set<String> = []
  @ObservationIgnored private var declinedTaskIDs: Set<UUID> = []
  @ObservationIgnored private var stateGeneration: UInt64 = 0
  @ObservationIgnored private var consentGeneration: UInt64 = 0
  @ObservationIgnored private var lastAuthorizedConsentGeneration: UInt64?
  @ObservationIgnored private var lastAuthorizedStateGeneration: UInt64?
  @ObservationIgnored private var lastAuthorizedCapturedAt: Date?
  @ObservationIgnored private var lastAuthorizedFrameMeta: (app: String, bundle: String?, windowID: UInt32?)?
  @ObservationIgnored private var lastLiveStreamFailureAt: Date?
  @ObservationIgnored private var pendingStopTask: Task<Void, Never>?
  @ObservationIgnored private var terminateObserver: NSObjectProtocol?
  #if canImport(ScreenCaptureKit)
    @ObservationIgnored private var liveSession: LiveCaptureSession?
    @ObservationIgnored private var liveSessionID: UUID?
    @ObservationIgnored private let pickerBridge = ContentSharingPickerBridge()
  #endif

  init(
    replayStore: ScreenReplayStore = ScreenReplayStore(),
    defaults: UserDefaults = .standard,
    testHooks: CaptureControllerTestHooks = CaptureControllerTestHooks()
  ) {
    self.replayStore = replayStore
    self.defaults = defaults
    self.testHooks = testHooks
    self.policy = Self.loadPolicy(defaults: defaults)
    self.permissionState = Self.loadVisualPermissionState(defaults: defaults)
    self.permissionGranted = testHooks.preflightPermission?() ?? ScreenCaptureService.preflightPermission()
    self.replays = replayStore.list()
    if let restored = Self.loadPersistedPersistentConsent(policy: policy, defaults: defaults) {
      consentStore.restorePersistentGrant(restored)
    } else {
      defaults.removeObject(forKey: Self.persistentConsentKey)
    }
    publishGuardState()
    refreshConsentSummary()
    refreshStatus()
    #if canImport(AppKit)
      terminateObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          if let sessionID = self?.activeSessionID {
            self?.endVisualSession(id: sessionID)
          }
          self?.emergencyStop(reason: "Windwake is quitting.")
        }
      }
    #endif
  }

  private func now() -> Date {
    testHooks.now?() ?? Date()
  }

  private func isSecureInputActive() -> Bool {
    testHooks.isSecureInputActive?() ?? ScreenCaptureService.isSecureInputActive()
  }

  // MARK: Permissions & Targets

  func checkPermission() {
    let granted = testHooks.preflightPermission?() ?? ScreenCaptureService.preflightPermission()
    if granted != permissionGranted {
      permissionGranted = granted
      if granted && liveStreamState.isUnavailable {
        resetLiveStreamState()
      } else if !granted && policy.mode.streamsLive && !liveStreamState.isPausedSensitive {
        liveStreamState = .unavailable(reason: "Screen Recording permission is off")
      }
      refreshStatus()
    }
  }

  func requestScreenRecordingPermission() {
    status = .requestingPermission
    let granted = ScreenCaptureService.requestPermission()
    permissionGranted = granted
    if !granted {
      lastError = "Screen Recording access was not granted. Accessibility mode remains available."
      status = .permissionDenied(lastError!)
      #if canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
          NSWorkspace.shared.open(url)
        }
      #endif
    } else {
      lastError = nil
      refreshStatus()
    }
  }

  func openScreenRecordingSettings() {
    #if canImport(AppKit)
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func refreshTargets() async {
    checkPermission()
    #if canImport(ScreenCaptureKit)
      guard permissionGranted else {
        status = .permissionDenied("Grant Screen Recording access to list capturable windows and displays.")
        return
      }
      do {
        let inventory = try await ScreenCaptureService.listTargets(exclusions: policy.exclusions)
        availableDisplays = inventory.displays
        availableApps = inventory.apps
        availableWindows = inventory.windows
        lastError = nil
        refreshStatus()
      } catch {
        lastError = error.localizedDescription
        status = .failed(error.localizedDescription)
      }
    #endif
  }

  func presentSystemPicker() {
    #if canImport(ScreenCaptureKit)
      guard policy.mode.usesScreenCapture else { return }
      pickerBridge.onPicked = { [weak self] in
        Task { @MainActor [weak self] in
          await self?.refreshTargets()
        }
      }
      pickerBridge.onCancelled = {}
      pickerBridge.onError = { [weak self] message in
        self?.lastError = message
        self?.status = .failed(message)
      }
      pickerBridge.present(exclusions: policy.exclusions)
    #endif
  }

  // MARK: Visual Session Lifecycle

  /// Binds scoped session consent to the real app/agent session ID. Never grants or creates consent.
  func beginVisualSession(id: UUID) {
    if activeSessionID == id {
      refreshStatus()
      return
    }
    if let previous = activeSessionID, previous != id {
      endVisualSession(id: previous)
    } else if let record = consentStore.current(),
      case .session(let existingID, _, _, _, _, _) = record.scope,
      existingID != id
    {
      _ = expireVisualSession(existingID, reason: .sessionEnded)
      visualConsentPromptTracker.resetAll()
    }
    if activeSessionID != id {
      publishGuardState(bumpConsent: true, bumpState: true)
    }
    activeSessionID = id
    visualConsentPromptTracker.resetAll()
    refreshConsentSummary()
    refreshStatus()
  }

  /// Ends the active session: expires only matching `.session` consent, preserves explicit `.provider`
  /// opt-in, invalidates in-flight uploads/previews, and stops live capture. Stale ids are ignored so
  /// late async task cleanup cannot disturb a newer session.
  func endVisualSession(id: UUID) {
    let consentMatchesSession: Bool = {
      guard case .session(let currentID, _, _, _, _, _) = consentStore.current()?.scope else {
        return false
      }
      return currentID == id
    }()
    guard activeSessionID == id || consentMatchesSession else { return }
    if activeSessionID == id { activeSessionID = nil }
    visualConsentPromptTracker.resetAll()
    _ = expireVisualSession(id, reason: .sessionEnded)
    clearPendingPreview()
    publishGuardState(bumpConsent: true, bumpState: true)
    resetLiveStreamState()
    scheduleLiveSessionStop(reason: "Session ended.", abortedForSensitivity: false)
    refreshConsentSummary()
    refreshStatus()
  }

  // MARK: Consent Management

  func grantConsentForCurrentProviderModel() {
    guard let selection = currentSelection() else {
      lastError = "Select a provider and vision-capable model first."
      return
    }
    guard visualPermission(for: selection) != .no else {
      lastError = "Screen sharing is turned off for this account."
      return
    }
    guard selection.model.isVerified && selection.model.capabilities.supportsImageInput,
      ImageInputSupport.isUsable(for: selection.modelID)
    else {
      lastError = "The selected model does not accept image input."
      return
    }
    consentStore.grantForProvider(selection: selection)
    lastError = nil
    if let taskID = activeTaskID { declinedTaskIDs.remove(taskID) }
    clearPendingPreview()
    publishGuardState(bumpConsent: true, bumpState: false)
    refreshConsentSummary()
    refreshStatus()
  }

  func dismissPendingPreview() {
    clearPendingPreview()
  }

  private func personHash(for account: ProviderAccountRef) -> String? {
    personKeyForAccount?(account) ?? account.visualPersonHash()
  }

  /// Single path that advances generations and publishes the locked image-send guard snapshot
  /// synchronously in the same turn.
  private func publishGuardState(bumpConsent: Bool = false, bumpState: Bool = false) {
    if bumpConsent { consentGeneration &+= 1 }
    if bumpState { stateGeneration &+= 1 }
    if bumpConsent { lastAuthorizedConsentGeneration = nil }
    if bumpState { lastAuthorizedStateGeneration = nil }
    if bumpConsent || bumpState {
      lastAuthorizedCapturedAt = nil
      lastAuthorizedFrameMeta = nil
    }
    let selection = currentSelection()
    let activeAccount = selection?.account
    let modelID = selection?.modelID
    let modelUsable = selection.map {
      $0.model.isVerified && $0.model.capabilities.supportsImageInput
        && ImageInputSupport.isUsable(for: $0.modelID)
    } ?? false
    let hasActiveTask = activeTaskID != nil
    let taskDeclined = activeTaskID.map { declinedTaskIDs.contains($0) } ?? false
    let modeAllows = policy.mode.usesScreenCapture
    let choice = activeAccount.map { permissionState.choice(for: personHash(for: $0)) } ?? .undecided
    let explicitActive = consentStore.current()?.isActive == true
    let allowed = hasActiveTask && !taskDeclined && modeAllows && modelUsable
      && choice != .no && (choice == .yes || explicitActive)
    let consentGen = consentGeneration
    let stateGen = stateGeneration
    let taskID = activeTaskID
    let exclusions = policy.exclusions
    let maxAge = policy.maxFrameAgeSeconds
    let capturedAt = lastAuthorizedCapturedAt
    let frameMeta = lastAuthorizedFrameMeta
    liveImageGuard.update { snap in
      snap.consentGeneration = consentGen
      snap.stateGeneration = stateGen
      snap.activeTaskID = taskID
      snap.activeAccount = activeAccount
      snap.modelID = modelID
      snap.exclusions = exclusions
      snap.maxFrameAgeSeconds = maxAge
      snap.capturedAt = capturedAt
      snap.frameAppName = frameMeta?.app
      snap.frameBundleID = frameMeta?.bundle
      snap.frameWindowID = frameMeta?.windowID
      snap.allowed = allowed
    }
  }

  private func stopUploadOnlyLiveStreamIfNeeded(reason: String) {
    guard !policy.effectiveLocalReplayRecordingEnabled else { return }
    resetLiveStreamState()
    scheduleLiveSessionStop(reason: reason, abortedForSensitivity: false)
    testHooks.onStopUploadStream?(reason)
  }

  /// One-time migration called once at startup for the account signed in right then, regardless of model.
  /// Always removes the legacy key afterwards so it can never spread to another account.
  func migrateLegacyAlwaysShareOnce(activeAccount: ProviderAccountRef?) {
    guard let legacyKey = defaults.string(forKey: Self.alwaysSharesKey), !legacyKey.isEmpty else {
      return
    }
    defer { defaults.removeObject(forKey: Self.alwaysSharesKey) }
    let hash = activeAccount.flatMap { personHash(for: $0) }
    if permissionState.migrateLegacy(
      legacyProfileKey: legacyKey, activeAccount: activeAccount, activePersonHash: hash)
    {
      defaults.set(permissionState.rawDictionary, forKey: Self.visualPermissionsKey)
    }
  }

  /// Resets identity-less key providers (OpenCode Go/Console) back to `.undecided` when the key changes.
  func resetVisualPermissionForKeyChange() {
    let accounts: [ProviderAccountRef] = [
      .openCodeDefault(provider: .go),
      .openCodeDefault(provider: .console),
    ]
    let hashes = accounts.compactMap { personHash(for: $0) }
    permissionState.reset(personHashes: hashes)
    for account in accounts {
      revokeConsent(for: account)
    }
    stopUploadOnlyLiveStreamIfNeeded(reason: "API key changed.")
  }

  /// Returns `.yes`, `.no`, or `.undecided` for the person behind `selection` (or the active account).
  func visualPermission(for selection: ModelSelection? = nil) -> VisualPermissionChoice {
    guard let resolved = selection ?? currentSelection() else { return .undecided }
    return permissionState.choice(for: personHash(for: resolved.account))
  }

  /// True when the person behind `selection` (or the chosen model's account) allowed screen pictures.
  func alwaysShares(with selection: ModelSelection? = nil) -> Bool {
    visualPermission(for: selection) == .yes
  }

  /// Records `.yes`, `.no`, or `.undecided` for the person behind `selection` (or the active account).
  @discardableResult
  func setVisualPermission(
    _ choice: VisualPermissionChoice,
    for selection: ModelSelection? = nil
  ) -> Bool {
    guard let resolved = selection ?? currentSelection() else {
      lastError = "Choose an AI model first."
      return false
    }
    guard let hash = personHash(for: resolved.account) else {
      lastError = "Sign in again to store a screen-sharing choice for this account."
      return false
    }
    permissionState.set(choice, for: hash)
    lastError = nil
    switch choice {
    case .yes:
      if resolved.model.isVerified, resolved.model.capabilities.supportsImageInput,
        ImageInputSupport.isUsable(for: resolved.modelID),
        policy.mode.usesScreenCapture
      {
        grantConsentForCurrentProviderModel()
      } else {
        refreshConsentSummary()
      }
      publishGuardState()
    case .no, .undecided:
      revokeInMemoryConsent(keepPersonChoice: true)
      stopUploadOnlyLiveStreamIfNeeded(
        reason: choice == .no ? "Screen sharing turned off." : "Screen sharing reset."
      )
    }
    return true
  }

  /// "Let <provider> see my screen" toggle in Settings. Turning off records `.no` so it never asks again.
  @discardableResult
  func setAlwaysShares(_ isOn: Bool) -> Bool {
    setVisualPermission(isOn ? .yes : .no)
  }

  /// Answers the non-blocking offer in the bar. Refuses to apply if the account changed since it appeared.
  @discardableResult
  func answerVisualPermissionOffer(_ approved: Bool) -> Bool {
    let current = currentSelection()
    let currentHash = current.flatMap { personHash(for: $0.account) }
    guard permissionState.answerOffer(
      approved, currentAccount: current?.account, currentPersonHash: currentHash)
    else { return false }
    lastError = nil
    if approved, let current {
      if current.model.isVerified, current.model.capabilities.supportsImageInput,
        ImageInputSupport.isUsable(for: current.modelID),
        policy.mode.usesScreenCapture
      {
        grantConsentForCurrentProviderModel()
      } else {
        refreshConsentSummary()
      }
      publishGuardState()
    } else {
      revokeInMemoryConsent(keepPersonChoice: true)
      stopUploadOnlyLiveStreamIfNeeded(reason: "Screen sharing declined.")
    }
    return true
  }

  /// Hides the non-blocking offer for this app run without changing the person's `.undecided` state.
  func dismissVisualPermissionOffer() {
    permissionState.dismissOffer()
  }

  /// Consent records belong to one model. The user's `.yes` choice belongs to the person,
  /// so it is renewed here right before consent is checked (never when `.no` or model rejects images).
  private func renewAlwaysShare(for selection: ModelSelection?) {
    guard let selection else { return }
    guard visualPermission(for: selection) == .yes, policy.mode.usesScreenCapture,
      selection.model.isVerified, selection.model.capabilities.supportsImageInput,
      ImageInputSupport.isUsable(for: selection.modelID),
      !consentStore.matchesTaskOrProvider(
        selection: selection, taskID: nil, targetScopeKey: policy.target.scopeKey)
    else { return }
    consentStore.grantForProvider(selection: selection)
    refreshConsentSummary()
    publishGuardState()
  }

  private func revokeInMemoryConsent(keepPersonChoice: Bool) {
    if !keepPersonChoice, let selection = currentSelection() {
      permissionState.revokeToUndecided(for: personHash(for: selection.account))
    }
    visualConsentPromptTracker.resetAll()
    consentStore.revokeAll()
    consentStore.revokeNonProviderConsent()
    clearPendingPreview()
    publishGuardState(bumpConsent: true, bumpState: true)
    stopUploadOnlyLiveStreamIfNeeded(reason: "Screen sharing revoked.")
    refreshConsentSummary()
    refreshStatus()
  }

  /// "Revoke now": clears active grants and resets the current person's choice to `.undecided`
  /// (never writes a lasting `.no`).
  func revokeAllConsent() {
    revokeInMemoryConsent(keepPersonChoice: false)
  }

  /// Clears in-memory grants, waiting previews, and offers for `account` (e.g. on sign-out).
  /// Keeps the person's saved choice so signing back in restores their preference.
  func revokeConsent(for account: ProviderAccountRef) {
    let prior = consentStore.current()
    let affectedConsent = prior?.account == account
    permissionState.clearOffer(for: account)
    consentStore.revokeAccount(account)
    if affectedConsent {
      visualConsentPromptTracker.resetAll()
      clearPendingPreview()
      publishGuardState(bumpConsent: true, bumpState: true)
      stopUploadOnlyLiveStreamIfNeeded(reason: "Account changed or signed out.")
    } else {
      publishGuardState(bumpConsent: true, bumpState: false)
    }
    refreshConsentSummary()
    refreshStatus()
  }

  func visualConsentDeclined(taskID: UUID) {
    declinedTaskIDs.insert(taskID)
    if pendingPreviewFrame?.taskID == taskID || activeTaskID == taskID {
      clearPendingPreview()
    }
    consentStore.revokeTask(taskID)
    publishGuardState(bumpConsent: true, bumpState: false)
    refreshConsentSummary()
    refreshStatus()
  }

  private func clearPendingPreview() {
    pendingPreviewFrame = nil
    showsLocalPreview = false
    publishGuardState()
  }

  private func refreshConsentSummary() {
    let current = consentStore.current()
    consentSummary = current?.summary ?? "Remote visual upload off"
    persistPersistentConsent(current)
  }

  /// Persists only explicit `.persistent` selected-app grants across launches; every other scope
  /// remains ephemeral and any revocation/expiry removes the stored grant immediately.
  private func persistPersistentConsent(_ record: VisualConsentRecord?) {
    guard let record, record.isPersistentScoped else {
      defaults.removeObject(forKey: Self.persistentConsentKey)
      return
    }
    guard let data = try? JSONEncoder().encode(record) else {
      defaults.removeObject(forKey: Self.persistentConsentKey)
      return
    }
    defaults.set(data, forKey: Self.persistentConsentKey)
  }

  /// Invalidates in-flight authorization snapshots, offers, and tracker state after a
  /// provider/account/model selection change even when no active grant existed yet.
  func invalidateVisualConsentAfterProviderSelectionChange() {
    visualConsentPromptTracker.resetAll()
    permissionState.clearOffer()
    clearPendingPreview()
    publishGuardState(bumpConsent: true, bumpState: true)
    stopUploadOnlyLiveStreamIfNeeded(reason: "Provider, account, or model changed.")
    refreshConsentSummary()
    refreshStatus()
  }

  /// Defensively expires all consent bound to a stale provider/account/model selection.
  @discardableResult
  private func expireConsentIfSelectionChanged(selection: ModelSelection?) -> Bool {
    var expired = handleProviderSelectionChange(to: selection ?? currentSelection())
    if let selection, let current = currentSelection(),
      current.account != selection.account || current.provider != selection.provider
        || current.modelID != selection.modelID
    {
      expired = handleProviderSelectionChange(to: current) || expired
    }
    if expired {
      visualConsentPromptTracker.resetAll()
      publishGuardState(bumpConsent: true, bumpState: false)
      refreshConsentSummary()
    }
    return expired
  }

  /// Defensively expires stale policy-bound consent before planning or upload.
  @discardableResult
  private func expireConsentIfPolicyChanged(_ currentPolicy: CapturePolicy) -> Bool {
    let expired = handleCapturePolicyChange(to: currentPolicy)
    if expired {
      visualConsentPromptTracker.resetAll()
      publishGuardState(bumpConsent: true, bumpState: false)
      refreshConsentSummary()
    }
    return expired
  }

  // MARK: Task Lifecycle & Capture

  func beginTask(
    taskID: UUID,
    targetAppName: String?,
    allowedApps: Set<String>
  ) {
    let previousTaskID = activeTaskID
    if let previousTaskID {
      visualConsentPromptTracker.resetForTaskEnd(previousTaskID)
    } else {
      _ = visualConsentPromptTracker.cancelPending()
    }
    resetLiveStreamState()
    // Task boundaries clear only `.once`/`.task`; active `.session` and `.provider` approvals survive.
    consentStore.revokeTaskScopedConsent()
    clearPendingPreview()
    publishGuardState(bumpConsent: true, bumpState: true)
    scheduleLiveSessionStop(reason: "Replaced by a new task.", abortedForSensitivity: false)

    activeTaskID = taskID
    activeAllowedApps = allowedApps
    declinedTaskIDs = []
    publishGuardState()
    if let targetAppName {
      let resolved = resolveRunningApp(named: targetAppName)
      activeTarget = ActiveCaptureTarget(
        appName: targetAppName,
        bundleID: resolved.bundleID,
        pid: resolved.pid,
        windowTitle: nil,
        windowID: nil,
        scopeKey: nil
      )
    } else {
      activeTarget = nil
    }
    lastError = nil
    refreshConsentSummary()
    checkPermission()

    guard policy.mode.usesScreenCapture else {
      status = .accessibilityOnly
      onStatusMessage?("")
      return
    }
    guard permissionGranted else {
      liveStreamState = .unavailable(reason: "Screen Recording permission is off")
      status = .permissionDenied("Screen Recording off · Using Accessibility only")
      onStatusMessage?("Screen Recording off · Using Accessibility only")
      return
    }

    // Start task-scoped live stream only when local replay is enabled or picture permission allows capture.
    let mayStartStream = policy.effectiveLocalReplayRecordingEnabled
      || alwaysShares(with: currentSelection())
      || consentStore.current()?.isActive == true
    if LiveObservationRouter.shouldStartContinuousStream(for: policy), mayStartStream {
      #if canImport(ScreenCaptureKit)
        // A front-task target is resolved on the first observation turn when no app was supplied.
        if policy.target == .frontTaskWindow && activeTarget == nil {
          refreshStatus()
          return
        }
        let warmingTarget = activeTarget?.appName ?? policy.target.displayLabel
        liveStreamState = .warming(target: warmingTarget, startedAt: Date(), reason: "Starting stream")
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policy.mode,
          targetLabel: warmingTarget,
          isRecording: policy.effectiveLocalReplayRecordingEnabled,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
        let gen = stateGeneration
        Task { [weak self] in
          await self?.startLiveStreamIfNeeded(taskID: taskID, generation: gen)
        }
      #else
        liveStreamState = .unavailable(reason: "ScreenCaptureKit is unavailable on this platform")
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policy.mode,
          targetLabel: policy.target.displayLabel,
          isRecording: false,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
      #endif
    } else {
      refreshStatus()
    }
  }

  private func resetLiveStreamState() {
    liveStreamState = .idle
    lastLiveStreamFailureAt = nil
    lastLiveFrameAt = nil
    droppedStaleFrames = 0
    droppedBufferFrames = 0
  }

  private func restartLiveStreamIfTaskActive() {
    let mayStartStream = policy.effectiveLocalReplayRecordingEnabled
      || alwaysShares(with: currentSelection())
      || consentStore.current()?.isActive == true
    guard let taskID = activeTaskID,
      permissionGranted,
      mayStartStream,
      LiveObservationRouter.shouldStartContinuousStream(for: policy)
    else { return }
    #if canImport(ScreenCaptureKit)
      // Wait for the next observation turn to resolve an unbound front-task target instead
      // of failing the restart and entering retry backoff.
      if policy.target == .frontTaskWindow && activeTarget == nil {
        liveStreamState = .idle
        refreshStatus()
        return
      }
      let warmingTarget = activeTarget?.appName ?? policy.target.displayLabel
      liveStreamState = .warming(target: warmingTarget, startedAt: Date(), reason: "Restarting stream")
      status = LiveObservationRouter.captureStatus(
        for: liveStreamState,
        mode: policy.mode,
        targetLabel: warmingTarget,
        isRecording: policy.effectiveLocalReplayRecordingEnabled,
        recordingSeconds: 0
      )
      onStatusMessage?(status.label)
      let gen = stateGeneration
      Task { [weak self] in
        await self?.startLiveStreamIfNeeded(taskID: taskID, generation: gen)
      }
    #else
      liveStreamState = .unavailable(reason: "ScreenCaptureKit is unavailable on this platform")
      status = LiveObservationRouter.captureStatus(
        for: liveStreamState,
        mode: policy.mode,
        targetLabel: policy.target.displayLabel,
        isRecording: false,
        recordingSeconds: 0
      )
      onStatusMessage?(status.label)
    #endif
  }

  #if canImport(ScreenCaptureKit)
    private func startLiveStreamIfNeeded(
      taskID: UUID,
      generation: UInt64,
      preResolved: (filter: SCContentFilter, meta: ResolvedCaptureMetadata, width: Int, height: Int)? = nil
    ) async {
      await pendingStopTask?.value
      guard activeTaskID == taskID,
        stateGeneration == generation,
        liveSession == nil,
        !Task.isCancelled,
        policy.mode.usesScreenCapture,
        LiveObservationRouter.shouldStartContinuousStream(for: policy)
      else { return }

      guard !ScreenCaptureService.isSecureInputActive() else {
        liveStreamState = .pausedSensitive(reason: "Secure input active")
        status = .pausedSensitive(reason: "Secure input active")
        onStatusMessage?(status.label)
        return
      }

      do {
        let resolved: (filter: SCContentFilter, meta: ResolvedCaptureMetadata, width: Int, height: Int)
        if let preResolved {
          resolved = preResolved
        } else {
          resolved = try await ScreenCaptureService.resolveFilter(
            selection: policy.target,
            exclusions: policy.exclusions,
            frontTaskAppName: activeTarget?.appName,
            frontTaskBundleID: activeTarget?.bundleID,
            frontTaskPID: activeTarget?.pid,
            frontTaskWindowTitle: activeTarget?.windowTitle,
            allowedTaskApps: activeAllowedApps
          )
        }

        guard activeTaskID == taskID,
          stateGeneration == generation,
          liveSession == nil,
          !Task.isCancelled,
          policy.mode.usesScreenCapture,
          LiveObservationRouter.shouldStartContinuousStream(for: policy),
          !ScreenCaptureService.isSecureInputActive()
        else { return }

        guard !policy.exclusions.isExcludedWindow(
          windowID: resolved.meta.targetWindowID,
          ownerName: resolved.meta.targetAppName,
          ownerBundleID: resolved.meta.targetBundleID
        ) else {
          liveStreamState = .pausedSensitive(reason: "\(resolved.meta.targetAppName) is excluded")
          status = .pausedSensitive(reason: "\(resolved.meta.targetAppName) is excluded")
          onStatusMessage?(status.label)
          return
        }

        guard resolved.meta.targetApproved else {
          liveStreamState = .unavailable(reason: "Active target is not approved for this task")
          refreshStatus()
          return
        }

        let instanceID = UUID()
        // Only the label crosses into callbacks. SCContentFilter stays out of them.
        let targetLabel = resolved.meta.targetLabel
        let modeSnapshot = policy.mode
        let recordingSnapshot = policy.effectiveLocalReplayRecordingEnabled
        let session = LiveCaptureSession(
          policy: policy,
          meta: resolved.meta,
          taskID: taskID,
          replayStore: replayStore,
          sensitivityCheck: { ScreenCaptureService.isSecureInputActive() },
          onStats: { [weak self] stats in
            Task { @MainActor [weak self] in
              guard let self, self.activeTaskID == taskID, self.liveSessionID == instanceID else { return }
              self.droppedStaleFrames = stats.droppedStaleFrames
              self.droppedBufferFrames = stats.droppedBufferFrames
              if let sampledAt = stats.lastSampledAt {
                self.lastLiveFrameAt = sampledAt
              }
              if stats.hasFrameForCurrentEpoch && stats.sampledFrames > 0
                && !self.liveStreamState.isPausedSensitive
              {
                self.lastLiveStreamFailureAt = nil
                self.lastError = nil
                self.liveStreamState = .active(
                  target: targetLabel,
                  sampledFrames: stats.sampledFrames,
                  droppedIdleFrames: stats.droppedIdleFrames,
                  lastSampledAt: stats.lastSampledAt
                )
              } else if !self.liveStreamState.isSuspended && !self.liveStreamState.isPausedSensitive {
                let startedAt: Date
                if case .warming(_, let existing, _) = self.liveStreamState {
                  startedAt = existing
                } else {
                  startedAt = Date()
                }
                self.liveStreamState = .warming(
                  target: targetLabel,
                  startedAt: startedAt,
                  reason: "Waiting for first frame"
                )
              }
              self.status = LiveObservationRouter.captureStatus(
                for: self.liveStreamState,
                mode: modeSnapshot,
                targetLabel: targetLabel,
                isRecording: stats.isRecording,
                recordingSeconds: stats.recordingSeconds
              )
              self.onStatusMessage?(self.status.label)
            }
          },
          onEvent: { [weak self] event in
            Task { @MainActor [weak self] in
              guard let self, self.activeTaskID == taskID, self.liveSessionID == instanceID else { return }
              switch event {
              case .signalIdle, .signalBlank:
                break
              case .suspended(let reason):
                self.liveStreamState = .suspended(target: targetLabel, reason: reason)
                self.status = LiveObservationRouter.captureStatus(
                  for: self.liveStreamState,
                  mode: modeSnapshot,
                  targetLabel: targetLabel,
                  isRecording: recordingSnapshot,
                  recordingSeconds: 0
                )
                self.onStatusMessage?(self.status.label)
              case .sensitiveAbort(let reason):
                self.clearPendingPreview()
                self.publishGuardState(bumpState: true)
                self.liveSession = nil
                self.liveSessionID = nil
                self.liveStreamState = .pausedSensitive(reason: reason)
                self.status = .pausedSensitive(reason: reason)
                self.onStatusMessage?(self.status.label)
              case .stopped(let reason):
                self.liveSession = nil
                self.liveSessionID = nil
                self.lastLiveStreamFailureAt = Date()
                self.lastError = reason
                self.liveStreamState = .unavailable(reason: reason)
                self.status = LiveObservationRouter.captureStatus(
                  for: self.liveStreamState,
                  mode: modeSnapshot,
                  targetLabel: targetLabel,
                  isRecording: false,
                  recordingSeconds: 0
                )
                self.onStatusMessage?(self.status.label)
              }
            }
          },
          onError: { [weak self] message in
            Task { @MainActor [weak self] in
              guard let self, self.activeTaskID == taskID, self.liveSessionID == instanceID else { return }
              self.liveSession = nil
              self.liveSessionID = nil
              self.lastError = message
              if self.liveStreamState.isPausedSensitive {
                self.status = .pausedSensitive(reason: message)
              } else {
                self.lastLiveStreamFailureAt = Date()
                self.liveStreamState = .unavailable(reason: message)
                self.status = LiveObservationRouter.captureStatus(
                  for: self.liveStreamState,
                  mode: modeSnapshot,
                  targetLabel: targetLabel,
                  isRecording: false,
                  recordingSeconds: 0
                )
              }
              self.onStatusMessage?(self.status.label)
            }
          },
          onReplayFinished: { [weak self] record in
            Task { @MainActor [weak self] in
              guard let self else { return }
              if self.replayStore.videoURL(for: record) != nil {
                self.lastReplay = record
              }
              self.replays = self.replayStore.list()
            }
          }
        )
        liveSession = session
        liveSessionID = instanceID
        if policy.target == .frontTaskWindow {
          activeTarget = ActiveCaptureTarget(
            appName: resolved.meta.targetAppName,
            bundleID: resolved.meta.targetBundleID,
            pid: resolved.meta.targetPID,
            windowTitle: activeTarget?.windowTitle,
            windowID: resolved.meta.targetWindowID,
            scopeKey: resolved.meta.targetScopeKey
          )
        }
        liveStreamState = .warming(target: targetLabel, startedAt: Date(), reason: "Connecting stream")
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: modeSnapshot,
          targetLabel: targetLabel,
          isRecording: recordingSnapshot,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
        try session.configure(filter: resolved.filter, width: resolved.width, height: resolved.height)
        try await session.start()
        guard activeTaskID == taskID, stateGeneration == generation, liveSessionID == instanceID, !Task.isCancelled else {
          await session.stop(reason: "Task or target changed before live capture started.")
          if liveSessionID == instanceID {
            liveSession = nil
            liveSessionID = nil
          }
          return
        }
        // Remain in `.warming` until the first `.complete` frame arrives for this epoch.
        if !liveStreamState.isActive && !liveStreamState.isSuspended && !liveStreamState.isPausedSensitive {
          let startedAt: Date
          if case .warming(_, let existing, _) = liveStreamState {
            startedAt = existing
          } else {
            startedAt = Date()
          }
          liveStreamState = .warming(target: targetLabel, startedAt: startedAt, reason: "Waiting for first frame")
          status = LiveObservationRouter.captureStatus(
            for: liveStreamState,
            mode: modeSnapshot,
            targetLabel: targetLabel,
            isRecording: recordingSnapshot,
            recordingSeconds: 0
          )
          onStatusMessage?(status.label)
        }
      } catch ScreenCaptureServiceError.targetExcluded(let name) {
        guard activeTaskID == taskID, stateGeneration == generation else { return }
        liveSession = nil
        liveSessionID = nil
        liveStreamState = .pausedSensitive(reason: "\(name) is excluded")
        status = .pausedSensitive(reason: "\(name) is excluded")
        onStatusMessage?(status.label)
      } catch ScreenCaptureServiceError.permissionDenied {
        guard activeTaskID == taskID, stateGeneration == generation else { return }
        permissionGranted = false
        liveSession = nil
        liveSessionID = nil
        liveStreamState = .unavailable(reason: "Screen Recording permission is off")
        status = .permissionDenied("Screen Recording off · Using Accessibility fallback")
        onStatusMessage?(status.label)
      } catch ScreenCaptureServiceError.targetNotFound(let label) {
        guard activeTaskID == taskID, stateGeneration == generation else { return }
        liveSession = nil
        liveSessionID = nil
        lastLiveStreamFailureAt = Date()
        let reason = "Target not found: \(label)"
        lastError = reason
        liveStreamState = .unavailable(reason: reason)
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policy.mode,
          targetLabel: label,
          isRecording: false,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
      } catch is CancellationError {
        return
      } catch {
        guard activeTaskID == taskID, stateGeneration == generation else { return }
        liveSession = nil
        liveSessionID = nil
        lastLiveStreamFailureAt = Date()
        lastError = error.localizedDescription
        liveStreamState = .unavailable(reason: error.localizedDescription)
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policy.mode,
          targetLabel: policy.target.displayLabel,
          isRecording: false,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
      }
    }
  #endif

  func captureSinglePreview() async {
    checkPermission()
    guard policy.mode.usesScreenCapture else { return }
    #if canImport(ScreenCaptureKit)
      guard permissionGranted else {
        status = .permissionDenied("Grant Screen Recording access first.")
        return
      }
      // Hard invariant: Live mode NEVER calls `captureStill`.
      if policy.mode == .live {
        guard !ScreenCaptureService.isSecureInputActive() else {
          liveStreamState = .pausedSensitive(reason: "Secure input active")
          status = .pausedSensitive(reason: "Secure input active")
          return
        }
        guard let taskID = activeTaskID,
          let session = liveSession,
          session.taskID == taskID,
          let sampled = session.takeLatestFreshFrame(maxAge: policy.maxFrameAgeSeconds),
          LiveObservationRouter.isFrameEligible(
            sampled,
            expectedSource: .liveSample,
            policy: policy,
            currentTarget: activeTarget ?? ActiveCaptureTarget(
              appName: policy.target.displayLabel,
              windowTitle: nil,
              windowID: nil,
              scopeKey: policy.target.scopeKey
            ),
            sessionPID: session.meta.targetPID,
            taskID: taskID,
            allowedApps: activeAllowedApps
          )
        else {
          let message = "Live mode never falls back to still capture. \(liveStreamState.summary). Switch to Screenshot mode for an on-demand still preview."
          lastError = message
          onStatusMessage?(message)
          return
        }
        clearPendingPreview()
        pendingPreviewFrame = sampled
        showsLocalPreview = true
        lastError = nil
        return
      }
      let gen = stateGeneration
      let taskID = activeTaskID
      let policySnapshot = policy
      status = .capturingStill(target: policy.target.displayLabel)
      do {
        let result = try await ScreenCaptureService.captureStill(
          policy: policySnapshot,
          frontTaskAppName: activeTarget?.appName,
          frontTaskBundleID: activeTarget?.bundleID,
          frontTaskPID: activeTarget?.pid,
          frontTaskWindowTitle: activeTarget?.windowTitle,
          allowedTaskApps: activeAllowedApps,
          taskID: taskID
        )
        guard !Task.isCancelled,
          stateGeneration == gen,
          activeTaskID == taskID,
          policy == policySnapshot,
          policy.mode.allowsStillCapture,
          !isSecureInputActive(),
          !policy.exclusions.isExcludedWindow(
            windowID: result.frame.targetWindowID,
            ownerName: result.frame.targetAppName,
            ownerBundleID: result.frame.targetBundleID
          )
        else {
          refreshStatus()
          return
        }
        clearPendingPreview()
        pendingPreviewFrame = result.frame
        showsLocalPreview = true
        lastError = nil
        refreshStatus()
      } catch is CancellationError {
        refreshStatus()
      } catch {
        guard stateGeneration == gen, activeTaskID == taskID else { return }
        lastError = error.localizedDescription
        status = .failed(error.localizedDescription)
      }
    #endif
  }

  func emergencyStop(reason: String = "Stopped by user.") {
    resetLiveStreamState()
    let finishedTaskID = activeTaskID
    if let finishedTaskID {
      visualConsentPromptTracker.resetForTaskEnd(finishedTaskID)
    } else {
      _ = visualConsentPromptTracker.cancelPending()
    }
    activeTaskID = nil
    activeTarget = nil
    activeAllowedApps = []
    declinedTaskIDs = []
    clearPendingPreview()
    if let finishedTaskID { consentStore.revokeTask(finishedTaskID) }
    // Preserve active `.session` and `.provider` approvals across task stop; full revoke is explicit.
    consentStore.revokeTaskScopedConsent()
    publishGuardState(bumpConsent: true, bumpState: true)
    refreshConsentSummary()
    status = .stopping
    onStatusMessage?("Stopping capture…")
    #if canImport(ScreenCaptureKit)
      let session = liveSession
      liveSession = nil
      liveSessionID = nil
      let priorStop = pendingStopTask
      pendingStopTask = Task { [weak self] in
        await priorStop?.value
        if let session {
          await session.stop(reason: reason)
        }
        await MainActor.run { [weak self] in
          guard let self else { return }
          self.replays = self.replayStore.list()
          self.refreshStatus()
          self.onStatusMessage?("")
        }
      }
    #else
      refreshStatus()
      onStatusMessage?("")
    #endif
  }

  func stopCapture(taskID: UUID? = nil, reason: String) async {
    if let taskID {
      consentStore.revokeTask(taskID)
      visualConsentPromptTracker.resetForTaskEnd(taskID)
      declinedTaskIDs.remove(taskID)
      if let activeTaskID, activeTaskID != taskID {
        refreshConsentSummary()
        return
      }
      if activeTaskID == nil {
        await pendingStopTask?.value
        refreshConsentSummary()
        return
      }
    }
    resetLiveStreamState()
    let finishedTaskID = activeTaskID
    activeTaskID = nil
    activeTarget = nil
    activeAllowedApps = []
    declinedTaskIDs = []
    if let finishedTaskID {
      visualConsentPromptTracker.resetForTaskEnd(finishedTaskID)
    } else if let taskID {
      visualConsentPromptTracker.resetForTaskEnd(taskID)
    } else {
      _ = visualConsentPromptTracker.cancelPending()
    }
    clearPendingPreview()
    if let finishedTaskID { consentStore.revokeTask(finishedTaskID) }
    // Task end never clears active `.session` or explicit `.provider` approvals.
    consentStore.revokeTaskScopedConsent()
    publishGuardState(bumpConsent: true, bumpState: true)
    refreshConsentSummary()
    await stopLiveSession(reason: reason, abortedForSensitivity: false)
    replays = replayStore.list()
    refreshStatus()
    onStatusMessage?("")
  }

  private func scheduleLiveSessionStop(reason: String, abortedForSensitivity: Bool) {
    #if canImport(ScreenCaptureKit)
      let session = liveSession
      liveSession = nil
      liveSessionID = nil
      let priorStop = pendingStopTask
      pendingStopTask = Task { [weak self] in
        await priorStop?.value
        if let session {
          await session.stop(reason: reason, abortedForSensitivity: abortedForSensitivity)
        }
        await MainActor.run { [weak self] in
          guard let self else { return }
          self.replays = self.replayStore.list()
          self.refreshStatus()
        }
      }
    #endif
  }

  private func stopLiveSession(reason: String, abortedForSensitivity: Bool) async {
    #if canImport(ScreenCaptureKit)
      let session = liveSession
      liveSession = nil
      liveSessionID = nil
      let priorStop = pendingStopTask
      pendingStopTask = nil
      await priorStop?.value
      if let session {
        status = .stopping
        await session.stop(reason: reason, abortedForSensitivity: abortedForSensitivity)
      }
    #endif
  }

  // MARK: VisualCaptureHook (called by AgentLoop)

  func prepareVisualContext(
    for screen: ScreenState,
    goal: String,
    taskID: UUID,
    selection: ModelSelection?,
    allowedApps: Set<String>
  ) async -> VisualHookOutcome {
    guard policy.mode.usesScreenCapture else { return .none }
    guard activeTaskID == taskID, !Task.isCancelled else {
      return .noteOnly("Task is no longer active; skipping visual capture.")
    }
    let policySnapshot = policy
    let selectionIsStale: Bool = {
      guard let selection, let current = currentSelection() else { return false }
      return current.account != selection.account || current.provider != selection.provider
        || current.modelID != selection.modelID
    }()
    _ = expireConsentIfSelectionChanged(selection: selection)
    _ = expireConsentIfPolicyChanged(policySnapshot)
    if selectionIsStale {
      return .noteOnly("AI provider, account, or model changed; visual consent expired and capture skipped.")
    }
    // Decide permission and model picture support BEFORE resolving windows or starting a Live stream.
    let initialBundle = resolveRunningApp(named: screen.app).bundleID
    let initialScopeKey = policySnapshot.target.scopeKey
    let initialSource: CaptureFrameSource? = {
      switch policySnapshot.mode {
      case .live: .liveSample
      case .screenshot: .still
      case .adaptive, .accessibility: nil
      }
    }()
    let hasExplicitGrant = consentStore.matchesForSessionPlanning(
      selection: selection,
      taskID: taskID,
      sessionID: activeSessionID,
      policy: policySnapshot,
      appName: screen.app,
      bundleID: initialBundle,
      targetScopeKey: initialScopeKey,
      source: initialSource,
      pendingFrame: pendingPreviewFrame
    )
    let earlyDecision = permissionState.evaluateCapture(
      selection: selection,
      personHash: selection.flatMap { personHash(for: $0.account) },
      hasExplicitGrant: hasExplicitGrant,
      localReplayOn: policySnapshot.effectiveLocalReplayRecordingEnabled
    )
    switch earlyDecision {
    case .mayCapture:
      if let selection, !ImageInputSupport.isUsable(for: selection.modelID) {
        return .noteOnly("This model does not accept pictures; continuing with words from the app.")
      }
    case .skipCapture(let offer):
      if offer != nil {
        return .noteOnly("Screen sharing is not decided yet; continuing with Accessibility only.")
      }
      return .noteOnly("Screen sharing is turned off for this account; continuing with Accessibility only.")
    case .localReplayOnly:
      // Keep user-enabled local replay running without delaying the task or capturing for upload.
      if permissionGranted,
        LiveObservationRouter.shouldStartContinuousStream(for: policySnapshot),
        CaptureTargetTracker.isAppAllowed(screen.app, allowedApps: allowedApps)
      {
        if let onStartLocalReplay = testHooks.onStartLocalReplay {
          onStartLocalReplay()
        } else {
          #if canImport(ScreenCaptureKit)
            if liveSession == nil,
              LiveObservationRouter.canRetryStart(lastFailureAt: lastLiveStreamFailureAt, policy: policySnapshot)
            {
              let gen = stateGeneration
              Task { [weak self] in
                await self?.startLiveStreamIfNeeded(taskID: taskID, generation: gen)
              }
            }
          #endif
        }
      }
      return .noteOnly("Local replay stays on this Mac; continuing with Accessibility only.")
    }
    checkPermission()
    activeAllowedApps = allowedApps

    let running = resolveRunningApp(named: screen.app)
    let hasSecureField = VisualAdaptationPolicy.hasSecureField(in: screen)
    var isSensitive = isSecureInputActive() || hasSecureField
    let initialBundleID = running.bundleID
    let initialPID = running.pid
    var resolvedBundleID = initialBundleID
    var resolvedPID = initialPID
    var resolvedWindowID: UInt32?
    var resolvedScopeKey: String?
    var isTargetExcluded = CaptureTargetTracker.isTargetExcluded(
      policy: policySnapshot,
      screenApp: screen.app,
      screenBundleID: initialBundleID,
      resolvedWindowID: nil
    )
    var isTargetAuthorized: Bool = {
      if policySnapshot.target == .frontTaskWindow {
        return CaptureTargetTracker.isAppAllowed(screen.app, allowedApps: allowedApps)
      }
      return true
    }()

    #if canImport(ScreenCaptureKit)
      var preResolved: (filter: SCContentFilter, meta: ResolvedCaptureMetadata, width: Int, height: Int)?
      if policySnapshot.target == .frontTaskWindow,
        permissionGranted,
        !isSensitive,
        !isTargetExcluded,
        isTargetAuthorized
      {
        do {
          let resolved = try await ScreenCaptureService.resolveFilter(
            selection: .frontTaskWindow,
            exclusions: policySnapshot.exclusions,
            frontTaskAppName: screen.app,
            frontTaskBundleID: initialBundleID,
            frontTaskPID: initialPID,
            frontTaskWindowTitle: screen.window,
            allowedTaskApps: allowedApps
          )
          guard activeTaskID == taskID, !Task.isCancelled, policy == policySnapshot else {
            return .noteOnly("Task or capture settings changed; skipping stale visual context.")
          }
          preResolved = resolved
          resolvedBundleID = resolved.meta.targetBundleID ?? initialBundleID
          resolvedPID = resolved.meta.targetPID ?? initialPID
          resolvedWindowID = resolved.meta.targetWindowID
          resolvedScopeKey = resolved.meta.targetScopeKey
          isTargetAuthorized = resolved.meta.targetApproved
            && CaptureTargetTracker.isAppAllowed(resolved.meta.targetAppName, allowedApps: allowedApps)
          isTargetExcluded = CaptureTargetTracker.isTargetExcluded(
            policy: policySnapshot,
            screenApp: resolved.meta.targetAppName,
            screenBundleID: resolvedBundleID,
            resolvedWindowID: resolvedWindowID
          )
        } catch ScreenCaptureServiceError.targetExcluded {
          guard activeTaskID == taskID, !Task.isCancelled else {
            return .noteOnly("Task is no longer active; skipping visual capture.")
          }
          isTargetExcluded = true
        } catch ScreenCaptureServiceError.targetNotFound {
          guard activeTaskID == taskID, !Task.isCancelled else {
            return .noteOnly("Task is no longer active; skipping visual capture.")
          }
          clearPendingPreview()
          consentStore.revokeTaskScopedConsent()
          publishGuardState(bumpConsent: true, bumpState: true)
          await stopLiveSession(reason: "Front task window is no longer available.", abortedForSensitivity: false)
          activeTarget = nil
          refreshConsentSummary()
          refreshStatus()
          return .noteOnly("Could not match the front task window; continuing with Accessibility only.")
        } catch {
          guard activeTaskID == taskID, !Task.isCancelled else {
            return .noteOnly("Task is no longer active; skipping visual capture.")
          }
          lastError = error.localizedDescription
          return .noteOnly("Could not verify capture target; continuing with Accessibility only.")
        }
      }
    #endif

    isSensitive = isSensitive || isSecureInputActive()

    let currentTarget: ActiveCaptureTarget = {
      if policySnapshot.target == .frontTaskWindow {
        return ActiveCaptureTarget(
          appName: screen.app,
          bundleID: resolvedBundleID,
          pid: resolvedPID,
          windowTitle: screen.window,
          windowID: resolvedWindowID,
          scopeKey: resolvedScopeKey
        )
      }
      return activeTarget ?? ActiveCaptureTarget(
        appName: screen.app,
        bundleID: resolvedBundleID,
        pid: resolvedPID,
        windowTitle: screen.window,
        windowID: nil,
        scopeKey: policySnapshot.target.scopeKey
      )
    }()

    let targetChange = CaptureTargetTracker.evaluateChange(
      policyTarget: policySnapshot.target,
      previous: activeTarget,
      current: currentTarget
    )

    let liveSessionMismatch: Bool = {
      #if canImport(ScreenCaptureKit)
        guard let session = liveSession else { return false }
        if session.taskID != taskID { return true }
        switch policySnapshot.target {
        case .frontTaskWindow:
          if session.meta.targetWindowID != currentTarget.windowID { return true }
          if session.meta.targetPID != currentTarget.pid { return true }
          if session.meta.targetScopeKey != currentTarget.scopeKey { return true }
          if !CaptureTargetTracker.isAppAllowed(session.meta.targetAppName, allowedApps: allowedApps) {
            return true
          }
          return false
        case .window(let windowID, _, _, _):
          return session.meta.targetWindowID != windowID || session.meta.targetScopeKey != policySnapshot.target.scopeKey
        case .application:
          return session.meta.targetScopeKey != policySnapshot.target.scopeKey
        case .display(let displayID, _, _, _):
          return session.meta.targetDisplayID != displayID || session.meta.targetScopeKey != policySnapshot.target.scopeKey
        }
      #else
        return false
      #endif
    }()

    if isTargetExcluded || isSensitive {
      lastLiveStreamFailureAt = nil
      clearPendingPreview()
      publishGuardState(bumpState: true)
      await stopLiveSession(reason: "Sensitive or excluded target became active.", abortedForSensitivity: true)
      if policySnapshot.target == .frontTaskWindow {
        activeTarget = nil
      }
      let reason = isTargetExcluded
        ? "This app or window is excluded from screen capture."
        : hasSecureField
          ? "Password or secure field is visible; screen capture is paused."
          : "Secure input is active; screen capture is paused."
      liveStreamState = .pausedSensitive(reason: reason)
      status = .pausedSensitive(reason: reason)
      onStatusMessage?(status.label)
      return .noteOnly(reason)
    }

    if policySnapshot.target == .frontTaskWindow && !isTargetAuthorized {
      clearPendingPreview()
      consentStore.revokeTaskScopedConsent()
      publishGuardState(bumpConsent: true, bumpState: true)
      await stopLiveSession(reason: "Active app is not authorized for this task.", abortedForSensitivity: false)
      activeTarget = nil
      resetLiveStreamState()
      refreshConsentSummary()
      refreshStatus()
      return .noteOnly("Current window is not authorized for visual capture; continuing with Accessibility only.")
    }

    if targetChange == .reboundRequired || liveSessionMismatch {
      resetLiveStreamState()
      clearPendingPreview()
      // Switching among approved front-window apps keeps `.session`/`.provider`; only task/once expire.
      consentStore.revokeTaskScopedConsent()
      publishGuardState(bumpConsent: true, bumpState: true)
      await stopLiveSession(reason: "Capture target changed.", abortedForSensitivity: false)
      if policySnapshot.target == .frontTaskWindow {
        activeTarget = currentTarget
      }
      refreshConsentSummary()
      refreshStatus()
    } else if targetChange == .windowContentChanged {
      clearPendingPreview()
      publishGuardState(bumpState: true)
      #if canImport(ScreenCaptureKit)
        if let session = liveSession {
          session.clearBufferedFrames()
          liveStreamState = .warming(
            target: session.meta.targetLabel,
            startedAt: Date(),
            reason: "Refreshing after window navigation"
          )
          status = LiveObservationRouter.captureStatus(
            for: liveStreamState,
            mode: policySnapshot.mode,
            targetLabel: session.meta.targetLabel,
            isRecording: policySnapshot.effectiveLocalReplayRecordingEnabled,
            recordingSeconds: 0
          )
          onStatusMessage?(status.label)
        }
      #endif
      activeTarget = currentTarget
    } else if policySnapshot.target == .frontTaskWindow {
      activeTarget = currentTarget
    }

    if declinedTaskIDs.contains(taskID) {
      return .noteOnly("Visual upload declined for this task; continuing with Accessibility only.")
    }

    let gen = stateGeneration

    if LiveObservationRouter.shouldStartContinuousStream(for: policySnapshot),
      isTargetAuthorized,
      permissionGranted
    {
      #if canImport(ScreenCaptureKit)
        if liveSession == nil,
          LiveObservationRouter.canRetryStart(lastFailureAt: lastLiveStreamFailureAt, policy: policySnapshot)
        {
          await startLiveStreamIfNeeded(taskID: taskID, generation: gen, preResolved: preResolved)
          guard activeTaskID == taskID, stateGeneration == gen, !Task.isCancelled else {
            return .noteOnly("Task or target changed; skipping stale visual context.")
          }
        }
      #else
        liveStreamState = .unavailable(reason: "ScreenCaptureKit is unavailable on this platform")
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policySnapshot.mode,
          targetLabel: currentTarget.appName,
          isRecording: false,
          recordingSeconds: 0
        )
        onStatusMessage?(status.label)
      #endif
    }

    _ = expireConsentIfSelectionChanged(selection: selection)
    _ = expireConsentIfPolicyChanged(policySnapshot)
    let planningScopeKey = currentTarget.scopeKey ?? policySnapshot.target.scopeKey
    let hasVision = selection.map {
      $0.model.isVerified && $0.model.capabilities.supportsImageInput
        && ImageInputSupport.isUsable(for: $0.modelID)
    } ?? false
    let expectedSource: CaptureFrameSource? = {
      switch policySnapshot.mode {
      case .live: .liveSample
      case .screenshot: .still
      case .adaptive, .accessibility: nil
      }
    }()
    renewAlwaysShare(for: selection)
    let hasConsent = consentStore.matchesForSessionPlanning(
      selection: selection,
      taskID: taskID,
      sessionID: activeSessionID,
      policy: policySnapshot,
      appName: currentTarget.appName,
      bundleID: currentTarget.bundleID,
      targetScopeKey: planningScopeKey,
      source: expectedSource,
      pendingFrame: pendingPreviewFrame
    )
    let axInsufficient = VisualAdaptationPolicy.isAXInsufficient(screen)

    let plan = VisualAdaptationPolicy.decide(
      policy: policySnapshot,
      axIsInsufficient: axInsufficient,
      goalRequestsVisual: VisualAdaptationPolicy.goalSuggestsVisualContext(goal),
      hasScreenPermission: permissionGranted,
      isSensitiveContext: isSensitive,
      isTargetExcluded: isTargetExcluded,
      hasVisionModel: hasVision,
      hasRemoteConsent: hasConsent
    )

    switch plan {
    case .accessibilityOnly(let reason):
      return .noteOnly(reason)
    case .pauseSensitive(let reason):
      clearPendingPreview()
      publishGuardState(bumpState: true)
      await stopLiveSession(reason: reason, abortedForSensitivity: true)
      liveStreamState = .pausedSensitive(reason: reason)
      status = .pausedSensitive(reason: reason)
      onStatusMessage?(status.label)
      return .noteOnly(reason)
    case .askUser(let question, _):
      return .noteOnly(question)
    case .captureLocalOnly(_, let reason):
      return .noteOnly(reason)
    case .captureAndAttach(let preferredSource, let reason):
      guard let selection else {
        return .noteOnly("No model selected for visual capture; continuing with Accessibility only.")
      }
      let frame: CapturedFrame?
      let fallbackReason: String?
      #if canImport(ScreenCaptureKit)
        let acquired = await acquireFrame(
          preferredSource: preferredSource,
          taskID: taskID,
          expectedGeneration: gen,
          expectedTarget: currentTarget,
          allowedApps: allowedApps,
          policySnapshot: policySnapshot
        )
        frame = acquired.frame
        fallbackReason = acquired.fallbackReason
      #else
        frame = nil
        fallbackReason = policySnapshot.mode == .live
          ? "Live stream is unavailable (ScreenCaptureKit is unavailable on this platform); continuing with Accessibility only."
          : "No visual frame was available; continuing with Accessibility only."
      #endif
      guard activeTaskID == taskID,
        stateGeneration == gen,
        !Task.isCancelled,
        policy == policySnapshot,
        !isSecureInputActive()
      else {
        return .noteOnly("Capture cancelled, revoked, or target changed before upload; continuing with Accessibility only.")
      }
      guard let frame else {
        return .noteOnly(fallbackReason ?? "No new visual frame was available; continuing with Accessibility only.")
      }
      _ = expireConsentIfSelectionChanged(selection: selection)
      _ = expireConsentIfPolicyChanged(policySnapshot)
      let verdict = VisualUploadGate.authorize(
        frame: frame,
        policy: policySnapshot,
        selection: selection,
        consentStore: consentStore,
        activeTaskID: taskID,
        allowedTargetApps: allowedApps,
        activeSessionID: activeSessionID,
        now: now()
      )
      refreshConsentSummary()
      switch verdict {
      case .success(let authorized):
        clearPendingPreview()
        lastAuthorizedConsentGeneration = consentGeneration
        lastAuthorizedStateGeneration = stateGeneration
        lastAuthorizedCapturedAt = frame.capturedAt
        lastAuthorizedFrameMeta = (frame.targetAppName, frame.targetBundleID, frame.targetWindowID)
        publishGuardState()
        return .attached(authorized, note: reason)
      case .failure(let denial):
        if case .consentRequired = denial {
          _ = permissionState.evaluateCapture(
            selection: selection,
            personHash: personHash(for: selection.account),
            hasExplicitGrant: false,
            localReplayOn: policySnapshot.effectiveLocalReplayRecordingEnabled
          )
          return .noteOnly("Screen sharing is not decided yet; continuing with Accessibility only.")
        }
        return .noteOnly(denial.localizedDescription)
      }
    }
  }

  /// Test helper: authorizes a caller-supplied fake frame through the real controller gate & guard.
  func authorizeFrameForTest(
    _ frame: CapturedFrame,
    screen: ScreenState,
    taskID: UUID,
    selection: ModelSelection,
    allowedApps: Set<String>
  ) -> Result<AuthorizedVisualFrame, VisualUploadDenial> {
    renewAlwaysShare(for: selection)
    let verdict = VisualUploadGate.authorize(
      frame: frame,
      policy: policy,
      selection: selection,
      consentStore: consentStore,
      activeTaskID: taskID,
      allowedTargetApps: allowedApps,
      activeSessionID: activeSessionID,
      now: now()
    )
    if case .success = verdict {
      lastAuthorizedConsentGeneration = consentGeneration
      lastAuthorizedStateGeneration = stateGeneration
      lastAuthorizedCapturedAt = frame.capturedAt
      lastAuthorizedFrameMeta = (frame.targetAppName, frame.targetBundleID, frame.targetWindowID)
      publishGuardState()
    }
    return verdict
  }

  func confirmUploadStillAllowed(
    frame: AuthorizedVisualFrame,
    screen: ScreenState,
    taskID: UUID,
    selection: ModelSelection,
    allowedApps: Set<String>
  ) -> Bool {
    guard activeTaskID == taskID,
      policy.mode.usesScreenCapture,
      visualPermission(for: selection) != .no,
      ImageInputSupport.isUsable(for: selection.modelID),
      !declinedTaskIDs.contains(taskID),
      !isSecureInputActive(),
      !VisualAdaptationPolicy.hasSecureField(in: screen),
      frame.taskID == taskID,
      frame.account == selection.account,
      frame.provider == selection.provider,
      frame.modelID == selection.modelID,
      lastAuthorizedConsentGeneration == consentGeneration,
      lastAuthorizedStateGeneration == stateGeneration
    else { return false }

    if let current = currentSelection(),
      current.account != selection.account || current.provider != selection.provider
        || current.modelID != selection.modelID
    {
      visualConsentPromptTracker.resetAll()
      publishGuardState(bumpConsent: true, bumpState: true)
      return false
    }
    if expireConsentIfSelectionChanged(selection: selection) { return false }
    if expireConsentIfPolicyChanged(policy) { return false }

    switch policy.mode {
    case .live:
      guard frame.source == .liveSample else { return false }
    case .screenshot:
      guard frame.source == .still else { return false }
    case .adaptive:
      guard frame.source == .still || frame.source == .liveSample else { return false }
    case .accessibility:
      return false
    }

    let currentTime = now()
    guard frame.authorizedAt <= currentTime.addingTimeInterval(5),
      currentTime.timeIntervalSince(frame.authorizedAt) <= policy.maxFrameAgeSeconds
    else { return false }
    guard let capturedAt = lastAuthorizedCapturedAt,
      capturedAt <= currentTime.addingTimeInterval(5),
      currentTime.timeIntervalSince(capturedAt) <= policy.maxFrameAgeSeconds
    else { return false }

    switch policy.target {
    case .frontTaskWindow:
      guard !frame.targetScopeKey.hasPrefix("display:") else { return false }
    case .window, .application, .display:
      guard frame.targetScopeKey == policy.target.scopeKey else { return false }
    }

    if policy.target == .frontTaskWindow {
      guard CaptureTargetTracker.isAppAllowed(screen.app, allowedApps: allowedApps) else {
        return false
      }
      let frameApp = frame.targetAppName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let screenApp = screen.app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard frameApp == screenApp else { return false }
      if let target = activeTarget,
        target.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != screenApp
      {
        return false
      }
    }

    let running = resolveRunningApp(named: screen.app)
    if CaptureTargetTracker.isTargetExcluded(
      policy: policy,
      screenApp: screen.app,
      screenBundleID: running.bundleID,
      resolvedWindowID: activeTarget?.windowID
    ) {
      return false
    }

    guard let current = consentStore.current(), current.isActive else { return false }
    switch current.scope {
    case .session:
      return consentStore.matchesSession(
        sessionID: activeSessionID,
        selection: selection,
        policy: policy,
        appName: frame.targetAppName,
        bundleID: running.bundleID,
        targetScopeKey: frame.targetScopeKey,
        source: frame.source
      )
    case .task, .provider:
      return consentStore.matchesTaskOrProvider(
        selection: selection,
        taskID: taskID,
        targetScopeKey: frame.targetScopeKey
      )
    case .persistent:
      return consentStore.matchesPersistent(
        selection: selection,
        policy: policy,
        appName: frame.targetAppName,
        bundleID: running.bundleID,
        targetScopeKey: frame.targetScopeKey,
        source: frame.source
      )
    case .once, .none:
      return false
    }
  }

  /// Returns a thread-safe check evaluated synchronously after encoding/building the request,
  /// immediately before transport sends (including retries).
  func imageSendGuard(
    frame: AuthorizedVisualFrame,
    screen: ScreenState,
    taskID: UUID,
    selection: ModelSelection,
    allowedApps: Set<String>
  ) -> (@Sendable () -> Bool)? {
    publishGuardState()
    let expectedConsentGen = consentGeneration
    let expectedStateGen = stateGeneration
    let expectedRev = consentStore.revision()
    let store = consentStore
    let guardState = liveImageGuard
    let expectedAccount = selection.account
    let expectedModelID = selection.modelID
    let nowProvider = testHooks.now
    return {
      guard !Task.isCancelled else { return false }
      let snap = guardState.read()
      guard snap.allowed,
        snap.consentGeneration == expectedConsentGen,
        snap.stateGeneration == expectedStateGen,
        snap.activeTaskID == taskID,
        snap.activeAccount == expectedAccount,
        snap.modelID == expectedModelID,
        ImageInputSupport.isUsable(for: expectedModelID)
      else { return false }
      if let capturedAt = snap.capturedAt {
        let currentTime = nowProvider?() ?? Date()
        guard capturedAt <= currentTime.addingTimeInterval(5),
          currentTime.timeIntervalSince(capturedAt) <= snap.maxFrameAgeSeconds
        else { return false }
      }
      if let appName = snap.frameAppName,
        snap.exclusions.isExcludedWindow(
          windowID: snap.frameWindowID,
          ownerName: appName,
          ownerBundleID: snap.frameBundleID
        )
      {
        return false
      }
      guard store.revision() == expectedRev, store.current()?.isActive == true else {
        return false
      }
      return true
    }
  }

  func endTask(taskID: UUID, reason: String) async {
    await stopCapture(taskID: taskID, reason: reason)
  }

  private func resolveRunningApp(named appName: String) -> (bundleID: String?, pid: pid_t?) {
    if let injected = testHooks.resolveRunningApp {
      return injected(appName)
    }
    #if canImport(AppKit)
      let targetKey = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let front = NSWorkspace.shared.frontmostApplication,
        let expectedBundle = Desktop.apps[appName]
      {
        if front.bundleIdentifier?.caseInsensitiveCompare(expectedBundle) == .orderedSame {
          return (front.bundleIdentifier, front.processIdentifier)
        }
      } else if let front = NSWorkspace.shared.frontmostApplication,
        let localized = front.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        localized == targetKey
      {
        return (front.bundleIdentifier, front.processIdentifier)
      }
      if let app = Desktop.running(appName) {
        return (app.bundleIdentifier, app.processIdentifier)
      }
      return (Desktop.apps[appName], nil)
    #else
      return (nil, nil)
    #endif
  }

  #if canImport(ScreenCaptureKit)
    private func acquireFrame(
      preferredSource: CaptureFrameSource,
      taskID: UUID,
      expectedGeneration: UInt64,
      expectedTarget: ActiveCaptureTarget,
      allowedApps: Set<String>,
      policySnapshot: CapturePolicy
    ) async -> (frame: CapturedFrame?, fallbackReason: String?) {
      guard activeTaskID == taskID,
        stateGeneration == expectedGeneration,
        !Task.isCancelled
      else {
        return (nil, "Task or target changed; skipping visual capture.")
      }

      let isSensitiveNow = ScreenCaptureService.isSecureInputActive()
      let isExcludedNow = CaptureTargetTracker.isTargetExcluded(
        policy: policySnapshot,
        screenApp: expectedTarget.appName,
        screenBundleID: expectedTarget.bundleID,
        resolvedWindowID: expectedTarget.windowID
      )

      let activeSession = liveSession.flatMap { $0.taskID == taskID ? $0 : nil }
      let bufferedFrame = policySnapshot.mode.allowsLiveStream
        ? activeSession?.takeLatestFreshFrame(maxAge: policySnapshot.maxFrameAgeSeconds)
        : nil

      let acquisition = LiveObservationRouter.decideAcquisition(
        policy: policySnapshot,
        preferredSource: preferredSource,
        liveStreamState: liveStreamState,
        bufferedLiveFrame: bufferedFrame,
        currentTarget: expectedTarget,
        sessionPID: activeSession?.meta.targetPID,
        taskID: taskID,
        allowedApps: allowedApps,
        isSensitiveContext: isSensitiveNow,
        isTargetExcluded: isExcludedNow
      )

      switch acquisition {
      case .useLiveFrame(let frame, _):
        return (frame, nil)

      case .fallbackToAccessibility(let reason):
        return (nil, reason)

      case .captureStill:
        // Defense in depth: Live mode can never reach `captureStill`.
        guard policySnapshot.mode.allowsStillCapture else {
          return (nil, "Live mode never falls back to still capture; continuing with Accessibility only.")
        }
        status = .capturingStill(target: policySnapshot.target.displayLabel)
        onStatusMessage?(status.label)
        do {
          let result = try await ScreenCaptureService.captureStill(
            policy: policySnapshot,
            frontTaskAppName: expectedTarget.appName,
            frontTaskBundleID: expectedTarget.bundleID,
            frontTaskPID: expectedTarget.pid,
            frontTaskWindowTitle: expectedTarget.windowTitle,
            allowedTaskApps: allowedApps,
            taskID: taskID
          )
          guard activeTaskID == taskID,
            stateGeneration == expectedGeneration,
            !Task.isCancelled,
            policy == policySnapshot,
            !ScreenCaptureService.isSecureInputActive(),
            LiveObservationRouter.isFrameEligible(
              result.frame,
              expectedSource: .still,
              policy: policySnapshot,
              currentTarget: expectedTarget,
              sessionPID: result.meta.targetPID,
              taskID: taskID,
              allowedApps: allowedApps
            )
          else {
            refreshStatus()
            return (nil, "Captured still frame became stale or mismatched; continuing with Accessibility only.")
          }
          refreshStatus()
          return (result.frame, nil)
        } catch is CancellationError {
          refreshStatus()
          return (nil, "Visual capture cancelled; continuing with Accessibility only.")
        } catch {
          guard activeTaskID == taskID, stateGeneration == expectedGeneration else {
            return (nil, "Task or target changed; skipping visual capture.")
          }
          lastError = error.localizedDescription
          status = .failed(error.localizedDescription)
          return (nil, "Still capture failed (\(error.localizedDescription)); continuing with Accessibility only.")
        }
      }
    }
  #endif

  // MARK: Replay Storage

  func reloadReplays() {
    replays = replayStore.list()
  }

  func deleteReplay(_ record: ScreenReplayRecord) {
    replayStore.delete(record)
    if lastReplay?.id == record.id { lastReplay = nil }
    replays = replayStore.list()
  }

  func deleteAllReplays() {
    replayStore.deleteAll()
    lastReplay = nil
    replays = []
  }

  private func refreshStatus() {
    if policy.mode == .accessibility {
      status = .accessibilityOnly
      return
    }
    if !permissionGranted {
      status = .permissionDenied("Screen Recording access off · Using Accessibility fallback")
      return
    }
    #if canImport(ScreenCaptureKit)
      if liveSession != nil && liveStreamState.isActive { return }
    #endif
    if policy.mode == .live || (policy.mode == .adaptive && policy.effectiveLocalReplayRecordingEnabled) {
      switch liveStreamState {
      case .idle:
        break
      case .warming, .active, .suspended, .unavailable, .pausedSensitive:
        let targetLabel = activeTarget?.appName ?? policy.target.displayLabel
        status = LiveObservationRouter.captureStatus(
          for: liveStreamState,
          mode: policy.mode,
          targetLabel: targetLabel,
          isRecording: policy.effectiveLocalReplayRecordingEnabled,
          recordingSeconds: 0
        )
        return
      }
    }
    status = .armed(mode: policy.mode, target: policy.target.displayLabel)
  }

  // MARK: Policy Persistence (only explicit revalidated persistent consent restores across launches)

  private static func loadPersistedPersistentConsent(
    policy: CapturePolicy,
    defaults: UserDefaults
  ) -> VisualConsentRecord? {
    guard let data = defaults.data(forKey: persistentConsentKey),
      let decoded = try? JSONDecoder().decode(VisualConsentRecord.self, from: data)
    else { return nil }
    return decoded.validatedForPersistedRestore(policy: policy)
  }

  private static func loadVisualPermissionState(defaults: UserDefaults) -> VisualPermissionState {
    let raw = defaults.dictionary(forKey: visualPermissionsKey) as? [String: String] ?? [:]
    return VisualPermissionState(stored: raw)
  }

  private static func loadPolicy(defaults: UserDefaults) -> CapturePolicy {
    guard let data = defaults.data(forKey: policyKey),
      let decoded = try? JSONDecoder().decode(CapturePolicy.self, from: data)
    else {
      return .accessibilityDefault
    }
    return decoded
  }

  private func persistPolicy() {
    guard let data = try? JSONEncoder().encode(policy) else { return }
    defaults.set(data, forKey: Self.policyKey)
  }
}
