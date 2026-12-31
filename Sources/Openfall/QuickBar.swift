import AppKit
import AVFoundation
import Carbon.HIToolbox
import OpenfallCore
import SwiftUI

/// The compact Windwake Airflow overlay that ⌥Space opens over any app, and the ear for the wake phrase.
/// Non-activating so it never steals frontmost focus merely to display progress; stays in sync with
/// `AgentLoop` so there is one state source and no duplicate bars.
@MainActor @Observable final class QuickBar {
  private(set) var text = ""
  private(set) var message = ""
  private(set) var isListening = false
  /// Off after the user silenced the microphone; on again for each opening.
  @ObservationIgnored private var wantsVoice = true
  /// A spoken request is shown for a moment before it starts, so that a mishearing can be stopped.
  private(set) var isStarting = false
  /// How long that grace moment is.
  private(set) var startDelay = Duration.zero
  private(set) var hotKeyWorks = false
  private(set) var lastRequest = ""
  let mic: MicListener

  var usesHotKey: Bool { didSet { save("quickBarHotKey", usesHotKey); updateHotKey() } }
  var listensForName: Bool { didSet { save("listenForName", listensForName); updateMic() } }
  /// Prepare locally before the final transcript.
  var localPredictionEnabled: Bool {
    didSet {
      forgetPrediction()
      save("localPredictionEnabled", localPredictionEnabled)
    }
  }
  /// Plain steps and the thinking of a task begin before the last word. When it is off, nothing but
  /// one clear app is opened, and no provider hears of a request, before its final text.
  var startsWhileSpeaking = true { didSet { save("startsWhileSpeaking", startsWhileSpeaking) } }
  private var waitsForFinalWords: Bool { localPredictionEnabled && !startsWhileSpeaking }
  /// The task that is being started was begun at a pause that may not be the end, so it may think
  /// but do nothing until the whole request is there.
  private(set) var earlyIsGuess = false
  @ObservationIgnored private var earlyGuess: (id: UUID, words: String)?
  var isPatient: Bool { didSet { save("waitsLonger", isPatient); updateMic() } }

  /// The task on show, if any.
  @ObservationIgnored var task: AgentLoop?
  /// Live observation status reported by `DesktopWorld.onStatus`.
  var observationStatus = ""
  /// Temporary status note from `AgentLoop` (for example while waiting out a short HTTP 429).
  var statusNote = ""
  /// Latest coherent session snapshot stored observably so overlay provider/paused phases render.
  private(set) var observedSessionSnapshot: AgentSessionSnapshot?

  /// Starts the agent for a request made over an app; returns why it cannot.
  /// What the running or last request consists of, when that is several things.
  @ObservationIgnored var jobs: () -> [JobLedgerEntry] = { [] }
  @ObservationIgnored var startAgent: ((_ goal: String, _ front: String?) -> String?)?
  @ObservationIgnored var stopAgent: (() -> Void)?
  @ObservationIgnored var isAgentActive: (() -> Bool)?
  /// Starts a task on the part of a request that is certain while the user is still speaking.
  /// `already` is what the bar did for it by itself. Without it, tasks start after the last word.
  @ObservationIgnored var startEarlyAgent:
    ((_ goal: String, _ front: String?, _ already: [String]) -> String?)?
  /// Gives that task all the words so far, and tells it when they are the last.
  @ObservationIgnored var hearMore: ((_ goal: String, _ isComplete: Bool, _ isCorrected: Bool) -> Bool)?
  /// Integration hook (v0.0.5 steering): accepts a live redirect instruction while a task runs.
  /// Returns `nil` when accepted, or a user-facing error message if rejected (instruction stays queued).
  @ObservationIgnored var steerAgent: ((_ instruction: String) -> String?)?
  @ObservationIgnored var agentSessionSnapshot: (() -> AgentSessionSnapshot?)?
  /// Preferred steering hook carrying the pending instruction ID and typed/voice source for
  /// deduplication and complete-clause validation. Falls back to `steerAgent` when nil.
  @ObservationIgnored var steerAgentWithSource:
    ((_ instruction: String, _ id: UUID, _ source: PendingBusyInstruction.Source) -> String?)?
  /// Optional override advertising live steering availability; defaults to a wired steering hook.
  @ObservationIgnored var isSteeringSupported: (() -> Bool)?
  /// Integration hook (v0.0.5 voice): optional handlers for local pause/resume controls.
  @ObservationIgnored var pauseAgent: ((_ id: UUID) -> String?)?
  @ObservationIgnored var resumeAgent: ((_ id: UUID) -> String?)?
  /// Integration hook (v0.0.5 voice): optional handler for explicitly verified safe clauses.
  /// Returns `true` when executed. Partial drafts never invoke this handler.
  @ObservationIgnored var safeClauseHandler: ((_ text: String, _ id: UUID) -> Bool)?
  /// Integration hook (v0.0.5 transport/cancellation): cancels in-flight remote requests on Stop.
  /// Never called by `dismiss()`.
  @ObservationIgnored var cancelInFlightRequests: ((_ reason: String) -> Void)?
  /// Integration hook (v0.0.5 capture): halts active screen capture on Stop. Never called by `dismiss()`.
  @ObservationIgnored var stopCapture: ((_ reason: String) -> Void)?
  /// Integration hook (v0.0.5 consent): ends the real visual session on stop/close/terminal paths.
  @ObservationIgnored var endVisualSession: ((_ reason: String) -> Void)?
  /// Integration hook (v0.0.5 voice): forwards measured speech-to-text duration in milliseconds.
  @ObservationIgnored var onSpeechLatency: ((_ milliseconds: Int) -> Void)?
  /// Receives measured lifecycle performance snapshots on completion/stop.
  @ObservationIgnored var onPerformance: ((PerformanceFeedback) -> Void)?
  /// Integration hook (v0.0.5 consent): optional concise summary of pending visual/permission consent.
  @ObservationIgnored var pendingConsentSummary: () -> String? = { nil }
  /// Non-blocking offer asking whether the active provider may receive sampled still frames.
  var visualPermissionOfferText: String?
  /// Answers the non-blocking screen-permission offer without stopping the running task.
  @ObservationIgnored var answerVisualPermission: ((Bool) -> Void)?
  /// Hides the non-blocking offer for this app run without changing `.undecided`.
  @ObservationIgnored var dismissVisualPermissionOffer: (() -> Void)?
  /// The user's own sites, for requests such as "open my CI dashboard".
  @ObservationIgnored var sites: () -> SiteBook = { [empty = SiteBook()] in empty }
  /// A request that needed no task, and what came of it.
  @ObservationIgnored var onInstant: ((_ request: String, _ result: String) -> Void)?
  /// Called when the bar opens.
  @ObservationIgnored var onOpen: (() -> Void)?
  /// Optional integration hooks for Workstreams 3 & 5 (wired by `AppModel`).
  @ObservationIgnored var aiSummary: () -> String = { "AI · Remote text" }
  /// Optional override for the footer speech label; defaults to `speechStatusSummary.footerLabel`.
  @ObservationIgnored var speechSummary: (() -> String)?
  /// Supplies app-level microphone permission state (kept in sync with `AppModel.checkPermissions()`).
  @ObservationIgnored var microphonePermissionOverride: (() -> MicrophonePermissionState)?
  #if DEBUG
    /// Test-only readiness/capture hooks used by `BarSmoke` and `HomeSmoke`.
    @ObservationIgnored var speechReadinessOverride: (() -> SpeechReadinessSnapshot)?
    @ObservationIgnored var isSpeechRefreshingOverride: (() -> Bool)?
    @ObservationIgnored var micIsCapturingOverride: (() -> Bool)?
    @ObservationIgnored var micIsStartingOverride: (() -> Bool)?
  #endif
  /// Origin of the current or most recent agent run (captured before `AgentController` clears selection).
  @ObservationIgnored var agentOrigin: () -> TaskOrigin = { .unknown }
  @ObservationIgnored var openAISettings: (() -> Void)?
  @ObservationIgnored var openSpeechSettings: (() -> Void)?
  @ObservationIgnored var openAccessibilitySettings: (() -> Void)?
  @ObservationIgnored var openMicrophoneSettings: (() -> Void)?
  @ObservationIgnored var onRetry: ((String) -> Void)?
  /// Origin of the most recent local instant command completed directly in the bar.
  private(set) var lastLocalOutcomeOrigin: TaskOrigin = .localCommand
  /// True after the user explicitly tried voice while local speech or microphone access was unavailable.
  private(set) var voiceUnavailableNotice = false
  @ObservationIgnored private var lastUnavailableMessage = ""
  /// True when `message` is a provider start blocker that should offer Settings → AI.
  private(set) var messageNeedsAISettings = false
  /// Opens an app or address at once. Replaced in checks.
  @ObservationIgnored var perform: (BarRoute, NSRunningApplication?) async throws -> Void = QuickBar.run

  @ObservationIgnored private(set) var panel: NSPanel?
  @ObservationIgnored private var intake = CommandIntake()
  @ObservationIgnored private var countdown: Task<Void, Never>?
  @ObservationIgnored private var hotKey: EventHotKeyRef?
  @ObservationIgnored private var handler: EventHandlerRef?
  @ObservationIgnored private let isCheck: Bool
  /// The last request that opened something by voice. "And …" right after it belongs to it.
  @ObservationIgnored private var opened: (request: String, at: ContinuousClock.Instant)?
  /// True after the user dismissed the overlay while a task keeps running.
  private(set) var isDismissedWhileActive = false
  /// Interim transcript preview kept separate from committed typed text.
  private(set) var partialTranscript: PartialTranscriptState?
  /// Queued or failed-redirect instructions retained so busy submissions are never silently dropped.
  private(set) var pendingBusyInstructions: [PendingBusyInstruction] = []
  /// Active live redirect instruction sent via `steerAgent`.
  private(set) var activeRedirect: PendingBusyInstruction?
  /// Explicit feedback shown when an instruction is queued, blocked, or redirected.
  private(set) var busyNotice = ""
  /// Measured lifecycle performance for the current or most recent run.
  private(set) var performance: PerformanceFeedback?
  @ObservationIgnored private var runStartedAt: ContinuousClock.Instant?
  @ObservationIgnored private var pendingSTTMs: Int?
  @ObservationIgnored private var lastStartDelayMs: Int?
  @ObservationIgnored private var stopHooksHandledByCaller = false
  private struct HandledSafeClause {
    let id: UUID
    let text: String
    let appendedToAgent: Bool
  }
  private enum FinalTextDecision {
    case suppress(message: String?)
    case review(words: String, note: String)
    case replace(String)
  }
  /// Words held for confirmation in the drawer ("Do it" / "Cancel", or say "yes" / "do it").
  struct PendingReview: Equatable {
    let words: String
    let note: String
    /// Loud phrases that did not sound like a request auto-dismiss after ~4 s.
    let isChatter: Bool
    /// Loudness of the held utterance itself (nil if unknown).
    var loudnessDB: Float? = nil
    /// True when an early-started task is waiting on this review (times out visibly after ~12 s).
    var hasEarlyTask = false
  }
  /// Typed notice state for the rail/drawer so UI never compares localized message strings.
  enum BarNotice: Equatable, Sendable {
    case none
    case transcribing
    case finishing
    case audioProblem
  }
  private(set) var barNotice: BarNotice = .none
  private(set) var pendingReview: PendingReview?
  @ObservationIgnored private var reviewTimer: Task<Void, Never>?
  @ObservationIgnored private var handsFree = HandsFreeGate()
  @ObservationIgnored private var hasAcceptedFirstRequest = false
  @ObservationIgnored private var openedAt: ContinuousClock.Instant?
  @ObservationIgnored private var statusUtteranceID: UUID?
  @ObservationIgnored private var handoverGeneration = 0
  @ObservationIgnored private var stepWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  /// Timeout for a held review that is keeping an early-started task waiting (default 12 s).
  @ObservationIgnored var earlyReviewTimeout: Duration = .seconds(12)
  @ObservationIgnored private var handledSafeClauseIDs: Set<UUID> = []
  @ObservationIgnored private var handledSafeClauses: [HandledSafeClause] = []
  /// The request whose task began before its last word, until that word is known.
  private(set) var early: EarlyRequest?
  @ObservationIgnored private var earlyNotice: String?
  @ObservationIgnored private var earlyFinal: (isRetracted: Bool, isCorrection: Bool, isUncertain: Bool)?
  /// Its task was stopped mid-sentence, so what is left of the sentence starts nothing.
  @ObservationIgnored private var droppedUtteranceID: UUID?
  @ObservationIgnored private var utteranceClauses: [String] = []
  @ObservationIgnored private var activePartialUtteranceID: UUID?
  @ObservationIgnored private var pendingFinalTextDecision: FinalTextDecision?
  /// Finalized fragments from busy and idle speech accumulate in one bounded, deduplicated turn.
  @ObservationIgnored private var voiceTurnBuffer = VoiceTurnBuffer()
  /// Reconciles spoken names with spelled confirmations before a turn is routed.
  @ObservationIgnored private var spokenNameReconciler = SpokenNameReconciler()
  @ObservationIgnored private var pendingVoiceTurnID: UUID?
  @ObservationIgnored private var voiceDraftText: String?
  @ObservationIgnored private var pendingSpellingTurnText: String?
  @ObservationIgnored private var pendingSpellingTurnID: UUID?
  @ObservationIgnored private var pendingSpellingIsUncertain = false
  @ObservationIgnored private var pendingFinalEmittedClauseIDs: [UUID] = []
  /// Stable IDs of recent stable clauses and final turns (bounded) prevent duplicate deliveries
  /// from minting fresh IDs or re-running local controls.
  @ObservationIgnored private var stableClauseTextByID: [UUID: String] = [:]
  @ObservationIgnored private var stableClauseIDOrder: [UUID] = []
  @ObservationIgnored private var recentFinalTurnIDs: [String: (id: UUID, at: ContinuousClock.Instant)] = [:]
  @ObservationIgnored private var recentFinalTurnOrder: [String] = []
  @ObservationIgnored private var executedLocalVoiceIDs: Set<UUID> = []
  @ObservationIgnored private var executedLocalVoiceOrder: [UUID] = []
  /// Stable clause IDs already offered to the display/execution path (bounded).
  @ObservationIgnored private var seenStableClauseIDs: Set<UUID> = []
  @ObservationIgnored private var seenStableClauseOrder: [UUID] = []
  /// Safe clause IDs already claimed for handler execution (bounded, survives utterance resets).
  @ObservationIgnored private var claimedSafeClauseIDs: Set<UUID> = []
  @ObservationIgnored private var claimedSafeClauseOrder: [UUID] = []
  /// Early local-action dedup across complete safe clauses in the current utterance.
  @ObservationIgnored private var earlyDispatchedClauseIDs: Set<UUID> = []
  @ObservationIgnored private var earlyDispatchedClauseOrder: [UUID] = []
  @ObservationIgnored private var earlyDispatchedActionKeys: Set<String> = []
  /// Plan produced by the most recent early dispatch, used for handled-clause tracking.
  @ObservationIgnored private var lastEarlyLocalActionPlan: VoiceLocalActionPlan?
  /// Serial queue so multi-clause local actions execute in spoken order without waiting on AI.
  private struct QueuedLocalAction {
    let route: BarRoute
    let request: String
    /// The step of a phrase that is still being said, to note how it went.
    var step: UUID?
  }
  /// One phrase and what was already done for it while it was being said.
  private struct LiveTurn {
    struct Step {
      enum Status { case waiting, done, failed }
      let id = UUID()
      let step: SpokenStep
      var status = Status.waiting
    }
    /// Where the phrase began, so that reading it again gives the same steps.
    let scene: SpokenScene
    var steps: [Step] = []
    /// Steps explicitly replaced by a correction ("actually") in this phrase, so a late live
    /// revision that drops the correction word cannot resurrect and run them.
    var retractedSteps: [SpokenStep] = []
    /// Everything heard so far is such a step.
    var isClear = false
    /// Its last words were heard.
    var isWhole = false
    /// The latest attempt to hand the phrase to a task; an earlier one gives way to it.
    var handover: UUID?
    var kept: [SpokenStep] { steps.filter { $0.status != .failed }.map(\.step) }
    var executed: [SpokenStep] { steps.filter { $0.status == .done }.map(\.step) }
    var isWorking: Bool { steps.contains { $0.status == .waiting } }
  }
  @ObservationIgnored private var turns: [UUID: LiveTurn] = [:]
  /// Phrases whose final text was dealt with; late live words of them do nothing.
  @ObservationIgnored private var settledTurns: [UUID] = []
  @ObservationIgnored private var scene: (value: SpokenScene, app: String?, at: ContinuousClock.Instant)?
  @ObservationIgnored private var knownNames: (names: SpokenNames, sites: UUID)?
  /// Counts how often `knownNames` was made, so that nothing read with older names is used.
  @ObservationIgnored private var namesRevision = 0
  /// What the phrase being said will probably ask for. It is read ahead, and never acted on.
  @ObservationIgnored private(set) var localPredictor = LocalPredictor()
  @ObservationIgnored private var localActionQueue: [QueuedLocalAction] = []
  @ObservationIgnored private var localActionWorker: Task<Void, Never>?
  @ObservationIgnored private var localActionGeneration = 0
  /// Set when the remaining tail is a local continuation of already-executed local clauses.
  @ObservationIgnored private var pendingFinalAllowsBareLocalContinuation = false
  @ObservationIgnored private var earlyActionNoticeToken: UUID?
  /// Hide/reposition hook for captured-image preview sheets so the floating panel never covers them.
  @ObservationIgnored private var imagePreviewOverrideVisible = false
  @ObservationIgnored private var sheetObserverTokens: [NSObjectProtocol] = []
  @ObservationIgnored private var isPanelHiddenForImagePreview = false
  @ObservationIgnored private var panelWasKeyBeforeImagePreview = false
  /// Waiting for a spoken answer to the agent's question.
  var isAnswering: Bool {
    hasQuestion && isVoiceReady
      && (isOpen ? isActivelyListening : wasSpoken && listensForName && isEffectivelyCapturing)
  }
  private var hasQuestion = false
  @ObservationIgnored var answerAgent: ((String) -> Void)?
  @ObservationIgnored private var wasSpoken = false
  /// Opened by the wake phrase: that phrase is the start of the request and must be kept.
  @ObservationIgnored private var wasSummoned = false

  var currentSpeechReadiness: SpeechReadinessSnapshot {
    #if DEBUG
      if let speechReadinessOverride { return speechReadinessOverride() }
    #endif
    return mic.speechReadinessSnapshot
  }

  var currentMicPermission: MicrophonePermissionState {
    if let microphonePermissionOverride { return microphonePermissionOverride() }
    if isCheck { return .authorized }
    return .from(AVCaptureDevice.authorizationStatus(for: .audio))
  }

  var speechStatusSummary: SpeechStatusSummary {
    #if DEBUG
      let refreshing = isSpeechRefreshingOverride?() ?? mic.isSpeechRefreshing
    #else
      let refreshing = mic.isSpeechRefreshing
    #endif
    return SpeechStatusSummary.from(
      readiness: currentSpeechReadiness,
      isRefreshing: refreshing,
      micStatus: currentMicPermission
    )
  }

  var isVoiceReady: Bool { speechStatusSummary.isReady }

  private var isEffectivelyCapturing: Bool {
    #if DEBUG
      if let micIsCapturingOverride { return micIsCapturingOverride() }
    #endif
    return isCheck || mic.isCapturing
  }

  /// True only while permission request or `AVAudioEngine` startup is in progress (never live yet).
  var isStartingMicrophone: Bool {
    guard isOpen, isListening, isVoiceReady else { return false }
    #if DEBUG
      if let micIsStartingOverride { return micIsStartingOverride() && !isEffectivelyCapturing }
    #endif
    guard !isCheck else { return false }
    return mic.isStartingAudio && !mic.isCapturing
  }

  /// True only when speech is ready, microphone access isn't blocked, and audio is genuinely capturing
  /// (or in synthetic `--check-bar` mode with ready speech).
  var isActivelyListening: Bool {
    guard isOpen, isListening, isVoiceReady else { return false }
    return isEffectivelyCapturing
  }

  /// Foreground, intentionally opened voice input. Ambient wake-name listening and a dismissed
  /// overlay are deliberately excluded so stable clauses never execute in the background.
  var isIntentionalVoiceInput: Bool {
    isOpen && isListening && wantsVoice && isActivelyListening && !isDismissedWhileActive
  }

  /// Verified safe clauses may route only to an intentional foreground request, never while a
  /// countdown, confirmation, question, or visual-consent prompt owns the interaction.
  var acceptsVoiceSafeClauses: Bool {
    isIntentionalVoiceInput && !isStarting && !isConfirming && !isAsking
      && !isVisualConsentPending && !hasQuestion
  }

  /// A buffered final turn or pending spelled name must finish before stable clauses execute;
  /// otherwise a mid-turn stable fragment like "Devansh." would steer a task before the final turn.
  private var hasPendingVoiceTurnOrSpelling: Bool {
    !voiceTurnBuffer.isEmpty || pendingVoiceTurnID != nil
      || pendingSpellingTurnText != nil || pendingSpellingTurnID != nil
  }
  /// The user is saying something, or it is still being worked out.
  var isTakingWords: Bool { mic.isSpeaking || mic.isTranscribing || hasPendingVoiceTurnOrSpelling }

  #if DEBUG
    /// Injects deterministic speech readiness and simulated microphone capture state in smoke tests.
    func setVoiceTestState(
      readiness: SpeechReadinessSnapshot? = nil,
      isRefreshing: Bool = false,
      micPermission: MicrophonePermissionState = .authorized,
      isCapturing: Bool = true,
      isStarting: Bool = false
    ) {
      speechReadinessOverride = readiness.map { snapshot in { snapshot } }
      isSpeechRefreshingOverride = { isRefreshing }
      microphonePermissionOverride = { micPermission }
      micIsCapturingOverride = { isCapturing }
      micIsStartingOverride = { isStarting }
      syncVoiceReadiness()
    }
  #endif

  var voiceAvailability: VoiceAvailability {
    let summary = speechStatusSummary
    if summary.effectiveReadiness == .checking { return .checking }
    if currentMicPermission.isBlocked { return .microphoneBlocked(currentMicPermission) }
    if !summary.isReady { return .speechUnavailable(summary.effectiveReadiness) }
    if isStartingMicrophone { return .startingMicrophone }
    return .ready
  }

  var currentAgentOrigin: TaskOrigin {
    guard let task, task.state != .idle else { return .unknown }
    return agentOrigin()
  }

  /// The answer to a request by voice may be read aloud; no other.
  @ObservationIgnored private var isSpokenTask = false

  var isTaskActive: Bool {
    isAgentActive?() == true || task?.state.isActive == true
  }

  var isConfirming: Bool {
    if case .confirming = task?.state { return true }
    return false
  }

  var isAsking: Bool {
    if case .asking = task?.state { return true }
    return false
  }

  var isVisualConsentPending: Bool { false }

  /// Live host/prompt state used to gate spoken directives on both stable and final paths.
  private var voiceDirectiveHostState: VoiceDirectiveHostState {
    let snapshot = agentSessionSnapshot?()
    let visual = isVisualConsentPending
    let confirming = isConfirming || snapshot?.pendingConfirmationID != nil
    let asking =
      snapshot?.pendingQuestionID != nil || (isAsking && !visual) || hasQuestion
    return VoiceDirectiveHostState(
      isTaskActive: isTaskActive || snapshot?.phase.isActive == true,
      isPaused: snapshot?.isPaused == true,
      isConfirming: confirming,
      isAsking: asking,
      isVisualConsentPending: visual
    )
  }

  var canSteer: Bool {
    guard steerAgent != nil || steerAgentWithSource != nil else { return false }
    return (isSteeringSupported?() ?? true) && isTaskActive && !isConfirming && !isAsking
  }

  var interaction: InteractionPresentation {
    let failedCategory: FailureCategory?
    let taskCompleted: Bool
    let taskCancelled: Bool
    switch phase {
    case .failed(let reason, let origin):
      failedCategory = FailureDiagnostics.classify(reason: reason, origin: origin).category
      taskCompleted = false
      taskCancelled = false
    case .completed:
      failedCategory = nil
      taskCompleted = true
      taskCancelled = false
    case .cancelled:
      failedCategory = nil
      taskCompleted = false
      taskCancelled = true
    default:
      failedCategory = nil
      taskCompleted = false
      taskCancelled = false
    }
    return InteractionPresentation.resolve(
      InteractionInput(
        hasActiveTask: isTaskActive,
        isConfirming: isConfirming,
        isAsking: isAsking,
        isVisualConsent: isVisualConsentPending,
        isActivelyListening: isActivelyListening,
        isStartingMicrophone: isStartingMicrophone,
        micPermission: currentMicPermission,
        isTranscribing: mic.isTranscribing,
        isStartingCountdown: isStarting,
        startDelayMs: lastStartDelayMs,
        isPatient: isPatient,
        hasDraft: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        canSteer: canSteer,
        activeRedirectText: activeRedirect?.text,
        pendingBusyCount: pendingBusyInstructions.count,
        origin: currentAgentOrigin,
        taskCompleted: taskCompleted,
        taskCancelled: taskCancelled,
        failedCategory: failedCategory,
        detail: statusNote.isEmpty ? observationStatus : statusNote
      )
    )
  }

  /// Unified UI phase mapped from this bar and its attached `AgentLoop`.
  var phase: TaskPhase {
    TaskPhase.from(bar: self, loop: task, sessionSnapshot: observedSessionSnapshot)
  }

  init(isCheck: Bool = false, speech: LocalSpeechService? = nil) {
    self.isCheck = isCheck
    self.mic = MicListener(speech: speech)
    railPlace = (isCheck ? nil : UserDefaults.standard.string(forKey: "railPlace").flatMap(RailPlace.init(saved:))) ?? RailPlace()
    let defaults = UserDefaults.standard
    if !isCheck { _ = MyWords.shared }
    usesHotKey = isCheck ? false : defaults.object(forKey: "quickBarHotKey") as? Bool ?? true
    listensForName = isCheck ? false : defaults.bool(forKey: "listenForName")
    localPredictionEnabled = isCheck ? false : (defaults.object(forKey: "localPredictionEnabled") as? Bool ?? true)
    startsWhileSpeaking = isCheck ? true : (defaults.object(forKey: "startsWhileSpeaking") as? Bool ?? true)
    isPatient = isCheck ? false : defaults.bool(forKey: "waitsLonger")
    mic.onLiveStop = { [weak self] id, text in self?.handleLiveStop(id: id, text: text) }
    mic.onEarlyText = { [weak self] id, text in self?.thinkAhead(text, of: id) }
    mic.onPartialOutcome = { [weak self] outcome in self?.applyPartialOutcome(outcome) }
    mic.onFinalDelivery = { [weak self] outcome, record, text in
      guard let self else { return }
      self.applyFinalOutcome(outcome)
      self.applyStableClauses(outcome.stableClauses)
      self.heard(
        text,
        utterance: record,
        originClauseID: outcome.final.flatMap {
          self.originClauseID(
            for: $0.text, emitted: $0.emittedClauseIDs, finalClauses: outcome.stableClauses)
        },
        isUncertain: outcome.final?.isUncertain ?? record.isUncertain
      )
    }
    mic.hasCommittedClause = { [weak self] id in
      guard let self else { return false }
      return self.early == nil
        && (!self.handledSafeClauses.isEmpty || self.turns[id]?.steps.isEmpty == false)
    }
    mic.onLive = { [weak self] in self?.followLive($0) }
    mic.standsAlone = { [weak self] text in
      guard let self else { return false }
      let steps = self.readSteps(text, scene: self.sceneNow)
      if steps.rest == nil, !steps.items.isEmpty, !steps.isRevised, !steps.isOpenEnded { return true }
      return self.route(text) != .agent && SpokenRequest.judge(text) == .complete
    }
    mic.decideQueuedJoin = { [weak self] record, text in
      guard let self else { return true }
      let isKnown =
        self.route(text) != .agent
        || !SpokenSteps(text, names: self.spokenNames, scene: self.sceneNow).items.isEmpty
      let context: HandsFreeGate.Context =
        self.hasQuestion ? .answeringQuestion
        : (!self.hasAcceptedFirstRequest
          && self.openedAt.map { $0.duration(to: .now) < .seconds(10) } == true
          ? .firstAfterOpening : .followUp)
      let wordCount = Self.normalizedVoiceWords(text).count
      if context != .answeringQuestion,
        self.mic.usesLiveWords, !record.hadLiveWords, wordCount <= 3, !isKnown
      {
        if !record.soundsSpoken || record.isUncertain { return false }
      }
      if context == .firstAfterOpening, let knownDB = record.loudnessDB,
        self.handsFree.isQuietComparedToSpeaker(knownDB)
      {
        return false
      }
      let decision = self.handsFree.decide(
        text, loudnessDB: record.loudnessDB ?? -90, context: context,
        language: self.mic.language, isKnownCommand: isKnown)
      guard decision == .accept else { return false }
      self.acceptUtterance(record.id)
      self.turns[record.id] = nil
      self.resumeWaiters(for: record.id)
      return true
    }
    mic.live.vocabulary = { [weak self] in
      let controls = ["Stop", "Cancel", "Never mind", "Do it", "Yes", "No", "Show numbers", "Hide numbers"]
      return controls + OwnWords.shared.vocabulary + (self?.spokenNames.vocabulary ?? [])
    }
    mic.onPartialDisplayCleared = { [weak self] _ in self?.clearPartialTranscript() }
    mic.onTranscript = { [weak self] transcript in
      guard let ms = transcript.totalElapsedMs ?? transcript.workerElapsedMs, ms > 0,
        ms <= UInt64(Int.max)
      else { return }
      self?.recordSpeechLatency(milliseconds: Int(ms))
    }
    mic.onOver = { [weak self] in self?.phraseIsOver($0) }
    mic.onNothing = { [weak self] in self?.heardNothing() }
    mic.onPhraseEnded = { [weak self] id in
      guard let self, self.isOpen, !self.isTaskActive, !self.showsNotice,
        self.turns[id]?.steps.isEmpty ?? true,
        self.pendingReview == nil || self.pendingReview?.isChatter == true
      else { return }
      // Never blink "Thinking…" for room noise/clicks, but DO show it for real speech even when
      // the English live recognizer emitted no words (e.g. Spanish).
      if self.mic.usesLiveWords, let record = self.mic.utterance(id: id) {
        guard record.hadLiveWords || record.soundsSpoken else { return }
      } else if self.mic.usesLiveWords {
        return
      }
      self.statusUtteranceID = id
      self.barNotice = .transcribing
      self.message = "Thinking…"
    }
    mic.onPhraseStalled = { [weak self] id in
      guard let self, self.isOpen, !self.isTaskActive else { return }
      if self.mic.isTranscribing {
        self.statusUtteranceID = id
        self.barNotice = .transcribing
        self.message = "Transcribing what you said…"
      } else if self.message.isEmpty || self.message == "Opening…" {
        self.statusUtteranceID = id
        self.barNotice = .finishing
        self.message = "Finishing the last phrase…"
      }
    }
    mic.onAudioRecovered = { [weak self] in
      guard let self, self.barNotice == .audioProblem else { return }
      self.barNotice = .none
      if self.message == "No audio is arriving from the microphone." { self.message = "" }
    }
    mic.onProblem = { [weak self] in
      guard let self else { return }
      self.clearSearchingMessage()
      if $0 == "No audio is arriving from the microphone." { self.barNotice = .audioProblem }
      self.message = FailureDiagnostics.sanitize($0)
      if self.early != nil, self.text.isEmpty { self.reviewEarly() }
      // One failed phrase is no reason to stop; a missing microphone or speech runtime is.
      if (!self.mic.isOn || !self.isVoiceReady), !self.isCheck {
        self.isListening = false
        self.wantsVoice = false
      }
      if !self.isVoiceReady {
        self.voiceUnavailableNotice = true
        self.lastUnavailableMessage = self.message
        self.isListening = false
        self.wantsVoice = false
      }
    }
  }

  private func save(_ key: String, _ value: Bool) {
    if !isCheck { UserDefaults.standard.set(value, forKey: key) }
  }

  /// Call once the window is there.
  func activate() {
    updateHotKey()
    updateMic()
    observeImagePreviewSheets()
  }

  // MARK: Shortcut

  private func updateHotKey() {
    if let hotKey { UnregisterEventHotKey(hotKey) }
    hotKey = nil
    hotKeyWorks = false
    guard usesHotKey else { return }
    if handler == nil {
      var kind = EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      InstallEventHandler(
        GetApplicationEventTarget(),
        { _, _, context in
          guard let context else { return noErr }
          let bar = Unmanaged<QuickBar>.fromOpaque(context).takeUnretainedValue()
          MainActor.assumeIsolated { bar.toggle() }
          return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    let id = EventHotKeyID(signature: 0x4F50_464C, id: 1)
    hotKeyWorks =
      RegisterEventHotKey(
        UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &hotKey) == noErr
  }

  // MARK: Opening

  /// Open as the floating bar, or inside the main window.
  private(set) var isOpen = false
  private(set) var isDocked = false
  /// The page of the main window that has the microphone and the field is on screen.
  @ObservationIgnored var isHomeShown = false

  func toggle() {
    // While a task works, the first press opens the drawer with the keyboard; the next one hides it.
    if isOpen, !isDocked, !isPanelKey, isTaskActive, let panel, !isPanelHiddenForImagePreview {
      panel.makeKeyAndOrderFront(nil)
      return
    }
    if isOpen { return dismiss() }
    open(docked: isHomeShown && NSApp.isActive && AppDelegate.window?.isKeyWindow == true)
  }

  private func resetVoiceTurnState() {
    voiceTurnBuffer.reset()
    spokenNameReconciler.reset()
    pendingVoiceTurnID = nil
    pendingSpellingTurnText = nil
    pendingSpellingTurnID = nil
    pendingSpellingIsUncertain = false
    pendingFinalEmittedClauseIDs.removeAll()
    pendingFinalAllowsBareLocalContinuation = false
    voiceDraftText = nil
  }

  private func clearActiveVoiceTurn() {
    voiceTurnBuffer.stop()
    spokenNameReconciler.reset()
    pendingVoiceTurnID = nil
    pendingSpellingTurnText = nil
    pendingSpellingTurnID = nil
    pendingSpellingIsUncertain = false
    pendingFinalEmittedClauseIDs.removeAll()
    pendingFinalAllowsBareLocalContinuation = false
    clearVoiceDraft()
  }

  private func clearVoiceDraft() {
    if let draft = voiceDraftText, text == draft {
      text = ""
    }
    voiceDraftText = nil
  }

  private func setVoiceDraft(_ value: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if !text.isEmpty, text != voiceDraftText { return }
    text = trimmed
    voiceDraftText = trimmed
    wasSpoken = false
  }

  private func resetVoiceUtteranceTracking() {
    forgetPrediction()
    handledSafeClauseIDs.removeAll()
    handledSafeClauses.removeAll()
    activePartialUtteranceID = nil
    pendingFinalTextDecision = nil
    earlyDispatchedActionKeys.removeAll()
    earlyActionNoticeToken = nil
    lastEarlyLocalActionPlan = nil
    stableClauseTextByID.removeAll()
    stableClauseIDOrder.removeAll()
    resetVoiceTurnState()
  }

  #if DEBUG
    /// Advances `openedAt` backward for deterministic 10-second opening window smoke tests.
    func ageOpenedAt(by duration: Duration) {
      openedAt = openedAt.map { $0.advanced(by: Duration.zero - duration) }
    }
  #endif

  /// `docked` uses the main window instead of the floating bar, for as long as it is in front.
  func open(docked: Bool = false, listens: Bool = true, takesKeyboard: Bool = true) {
    guard !isOpen else { return }
    onWake?()
    let busy = isTaskActive
    isOpen = true
    isDocked = docked
    isDismissedWhileActive = false
    resetVoiceUtteranceTracking()
    clearPendingReview()
    hasAcceptedFirstRequest = false
    openedAt = .now
    statusUtteranceID = nil
    barNotice = .none
    text = ""
    message = busy ? workingMessage : ""
    voiceUnavailableNotice = false
    lastUnavailableMessage = ""
    messageNeedsAISettings = false
    partialTranscript = nil
    if !busy { busyNotice = "" }
    wasSpoken = false
    instantResult = nil
    isLookedAt = false
    // What an earlier task found was read by now.
    isResultFolded = !busy
    wantsVoice = listens && isVoiceReady
    onOpen?()
    if docked {
      // Never allow a stale floating bar while docked in the main window.
      hidePanel()
    } else {
      show(takesKeyboard: takesKeyboard)
    }
    if listens, isVoiceReady { listen() }
  }

  /// Hears the words so far, spoken or typed.
  @ObservationIgnored var onWords: (String) -> Void = { _ in }

  /// Names the user gave to requests of their own.
  @ObservationIgnored var savedRequest: (String) -> String? = { _ in nil }
  /// What is kept for later, to show what is being watched.
  @ObservationIgnored weak var kept: KeptRequests?

  @ObservationIgnored weak var background: BackgroundTasks?
  @ObservationIgnored weak var recorder: Recorder?
  /// The name of something the user has shown.
  @ObservationIgnored var isTaught: (String) -> Bool = { _ in false }
  private var isWatching: Bool { recorder?.isOn == true }
  @ObservationIgnored var openMiniApp: (String) -> Bool = { _ in false }

  /// What needs neither the task nor the Mac: something for the background, or a mini app.
  private func runsBeside(_ request: String) -> Bool {
    if !isTaskActive, openMiniApp(request) { return true }
    guard let background, let goal = BackgroundTasks.goal(in: request) else { return false }
    do {
      message = try background.start(goal)
    } catch {
      message = error.localizedDescription
      hasFailedAtOnce = !isTaskActive
    }
    return true
  }

  /// The strip and its drawer stay for as long as the user is watched.
  func watchingChanged() {
    guard isWatching else { return isOpen ? foldWhenRead() : () }
    if !isOpen { open(takesKeyboard: false) } else if isDocked { undock() }
    updatePanelForImagePreview()
  }

  /// Another program begins to use the Mac: the strip shows it, without the microphone or the keyboard.
  func showForeign() {
    if !isOpen { open(listens: false, takesKeyboard: false) }
  }

  func showBackground() {
    if !isOpen { open(listens: false, takesKeyboard: false) }
  }
  func backgroundIsEmpty() {
    guard isOpen, !isTaskActive, text.isEmpty, !isListening, isResultFolded, !isPanelKey else { return }
    dismiss()
  }

  /// Says something the user did not just ask for, without taking the keyboard.
  func tell(_ text: String) {
    guard !isTaskActive, self.text.isEmpty else { return busyNotice = text }
    if !isOpen { open(listens: false, takesKeyboard: false) }
    message = text
    instantResult = text
    isResultFolded = false
    foldWhenRead()
  }

  /// Starts a request that was kept for now.
  func runKept(_ request: String) {
    if !isOpen { open(listens: false, takesKeyboard: false) }
    typed(request)
    submit()
  }

  /// Hides the overlay and stops foreground listening WITHOUT stopping an active task
  /// or discarding queued instructions.
  func dismiss() {
    ReadAloud.shared.stop()
    if isWatching { return releaseKeyboard() }
    if early != nil { stopActiveTask(reason: "Stopped before the end of your request.") }
    pauseStart()
    cancelPendingLocalActions()
    clearPendingReview()
    turns.removeAll()
    scene = nil
    isListening = false
    isOpen = false
    isDocked = false
    isDismissedWhileActive = isTaskActive
    partialTranscript = nil
    clearVoiceDraft()
    activeRedirect = nil
    busyNotice = ""
    resetVoiceUtteranceTracking()
    mic.forget()
    updateMic()
    if !isTaskActive {
      message = ""
      text = ""
      voiceUnavailableNotice = false
      lastUnavailableMessage = ""
      messageNeedsAISettings = false
      opened = nil
      endVisualSession?("Overlay dismissed.")
    }
    hidePanel()
  }

  /// Explicitly stops the active task and wired cancellation/capture hooks.
  /// Never hides the bar if it is currently open so the cancelled outcome stays visible.
  func stopActiveTask(reason: String = "Stopped by user.") {
    if early != nil {
      droppedUtteranceID = activePartialUtteranceID
      forgetEarly()
    }
    let previousNotice = busyNotice
    pauseStart()
    cancelPendingLocalActions()
    isDismissedWhileActive = false
    activeRedirect = nil
    partialTranscript = nil
    clearVoiceDraft()
    pendingFinalTextDecision = nil
    resetVoiceUtteranceTracking()
    busyNotice = ""
    if !previousNotice.isEmpty, message == previousNotice {
      message = ""
    }
    ReadAloud.shared.stop()
    stopHooksHandledByCaller = true
    defer { stopHooksHandledByCaller = false }
    if let task, task.state.isActive {
      task.stop(reason)
    } else if isAgentActive?() == true {
      stopAgent?()
    }
    cancelInFlightRequests?(reason)
    endVisualSession?(reason)
    stopCapture?(reason)
    finalizePerformance(outcomeLabel: "cancelled", active: false)
  }

  /// Pauses the running task. False when a prompt is open, because nothing runs then anyway.
  private func pauseForReview() -> Bool {
    let host = voiceDirectiveHostState
    guard !host.isPaused, !host.isConfirming, !host.isAsking, !host.isVisualConsentPending else {
      return false
    }
    let id = UUID()
    if let pauseAgent { return pauseAgent(id) == nil }
    return steerAgentWithSource?(VoiceLocalCommand.pause.rawValue, id, .voice) == nil
  }

  func resumeTask() {
    if let resumeAgent { _ = resumeAgent(UUID()) } else { task?.resume() }
  }

  /// Stops active listening, countdown, or clears draft text without dismissing the overlay.
  func stopListeningOrDraft() {
    if isStarting {
      drop("Start cancelled. Type or speak a request.")
      return
    }
    if isActivelyListening || isStartingMicrophone || mic.isTranscribing {
      silence()
      partialTranscript = nil
      message = "Stopped listening. Typing still works."
      return
    }
    if !text.isEmpty {
      drop("Draft cleared.")
    }
  }

  /// Ends listening too. When a task is running, dismisses the overlay while letting it continue.
  func close() {
    ReadAloud.shared.stop()
    // Nobody is watched out of sight.
    if isWatching { return releaseKeyboard() }
    if isTaskActive {
      dismiss()
      return
    }
    pauseStart()
    cancelPendingLocalActions()
    clearPendingReview()
    turns.removeAll()
    scene = nil
    isListening = false
    isOpen = false
    isDocked = false
    isDismissedWhileActive = false
    message = ""
    text = ""
    lastRequest = ""
    partialTranscript = nil
    clearVoiceDraft()
    resetVoiceUtteranceTracking()
    busyNotice = ""
    activeRedirect = nil
    pendingBusyInstructions.removeAll()
    performance = nil
    runStartedAt = nil
    voiceUnavailableNotice = false
    lastUnavailableMessage = ""
    messageNeedsAISettings = false
    opened = nil
    mic.forget()
    updateMic()
    endVisualSession?("Session closed.")
    task?.clear()
    hidePanel()
  }

  private func hidePanel() {
    for observer in panelObservers { NotificationCenter.default.removeObserver(observer) }
    panelObservers = []
    looking?.cancel()
    shrinking?.cancel()
    folding?.cancel()
    isPanelKey = false
    isLookedAt = false
    aside = nil
    isPanelHiddenForImagePreview = false
    panelWasKeyBeforeImagePreview = false
    let old = panel
    panel = nil
    old?.close()
  }

  /// Esc stops a running task. Without one it cancels a review/countdown/draft, then dismisses the bar.
  func escape() {
    if pendingReview != nil {
      cancelPendingReview()
      return
    }
    if isTaskActive {
      stopActiveTask(reason: "Stopped with Esc.")
      return
    }
    guard isStarting || !text.isEmpty else { return dismiss() }
    drop("Cancelled. What next?")
  }

  private func drop(_ message: String) {
    pauseStart()
    cancelPendingLocalActions()
    clearPendingReview()
    clearActiveVoiceTurn()
    text = ""
    partialTranscript = nil
    lastStartDelayMs = nil
    self.message = message
    listenAgain()
  }

  /// Gives the keyboard back to the user's app while the bar stays in sight.
  private func releaseKeyboard() {
    if isDocked { return undock() }
    guard let panel, panel.isKeyWindow, !isPanelHiddenForImagePreview else { return }
    panel.orderOut(nil)
    panel.orderFrontRegardless()
  }

  /// The page with the request is out of reach: the floating bar takes over, so that listening is
  /// never out of sight. With nothing begun, the request just ends.
  func leaveWindow() {
    guard isDocked else { return }
    isActivelyListening || isStartingMicrophone || !text.isEmpty || isTaskActive
      || !pendingBusyInstructions.isEmpty
      ? undock() : dismiss()
  }

  func undock() {
    guard isDocked else { return }
    isDocked = false
    show(takesKeyboard: false)
  }

  /// What a program asked for is its own to repeat, with what the user has allowed it.
  var canRetry: Bool { task?.isForeign != true }

  func retryLast() {
    guard canRetry else { return }
    let req = task?.goal.isEmpty == false ? task!.goal : lastRequest
    guard !req.isEmpty else { return }
    if let onRetry {
      onRetry(req)
      return
    }
    if !isOpen { open(docked: false, listens: false) }
    typed(req)
    submit()
  }

  private var workingMessage: String {
    if !statusNote.isEmpty { return statusNote }
    if let note = task?.statusNote, !note.isEmpty { return note }
    if early != nil { return earlyNotice ?? "Working… I’m still listening." }
    return canSteer
      ? "Working… Type or speak to redirect, or Stop to halt."
      : "Working… Stop halts it; new requests stay queued."
  }

  // MARK: Place on screen

  /// Where the strip hangs; the user drags it.
  private(set) var railPlace: RailPlace
  private(set) var railGrowsDown = true
  /// Where it hung before it made room for something the task presses.
  @ObservationIgnored private var aside: RailPlace?
  @ObservationIgnored private var panelObservers: [any NSObjectProtocol] = []
  @ObservationIgnored private var shrinking: Task<Void, Never>?

  /// The window of the strip has the keyboard.
  private(set) var isPanelKey = false
  /// The pointer rests on the strip or its drawer.
  private(set) var isLookedAt = false
  /// The result was read or put away.
  private(set) var isResultFolded = false
  /// The answer of a request that needed no task, such as a sum.
  private(set) var instantResult: String?
  /// The words of the last spoken request, for a moment after it began.
  private(set) var recentWords = ""
  @ObservationIgnored private var looking: Task<Void, Never>?
  @ObservationIgnored private var folding: Task<Void, Never>?
  @ObservationIgnored private var forgetting: Task<Void, Never>?

  var railSignal: RailSignal {
    if isConfirming || isAsking || isVisualConsentPending || isWatching || task?.isShowing == true { return .needsYou }
    if isTaskActive {
      guard let task, task.isPaused else { return .working }
      return task.isUserInControl && !task.asksToGoOn ? .muted : .needsYou
    }
    if showsNotice { return .stopped }
    if mic.isTranscribing || isStarting || message == "Opening…" { return .working }
    if !isResultFolded {
      if instantResult != nil { return .done }
      switch task?.state {
      case .finished: return .done
      case .stopped: return .stopped
      default: break
      }
    }
    if isActivelyListening { return mic.isSpeaking ? .listening : .ready }
    return isStartingMicrophone ? .ready : .muted
  }

  var drawer: RailDrawer {
    let isWorking = isTaskActive
    var facts = RailDrawer.Facts()
    facts.asksUser = isConfirming || isAsking || isVisualConsentPending
    facts.isPaused = isWorking && task?.isPaused == true
      && (task?.isUserInControl == false || task?.asksToGoOn == true)
    facts.hasKeyboard = isPanelKey
    // What was just said is only shown; the task starts by itself.
    // A plain statement held as chatter opens nothing on its own (shows dimmed only if already open).
    let isOnlyShown = isStarting && !isPanelKey && text == voiceDraftText
    let showsReviewDrawer = pendingReview.map { !$0.isChatter } ?? false
    facts.hasDraft = showsReviewDrawer || (!text.isEmpty && !isOnlyShown)
    facts.hasNotice = showsNotice || barNotice != .none
    facts.isWorking = isWorking
    if !isWorking {
      if case .finished(let answer) = task?.state, !answer.isEmpty { facts.isFinished = true }
      if case .stopped = task?.state { facts.isStopped = true }
      if instantResult != nil { (facts.isFinished, facts.isStopped) = (true, false) }
    }
    facts.isResultFolded = isResultFolded
    facts.isLookedAt = isLookedAt || !busyNotice.isEmpty || !pendingBusyInstructions.isEmpty
    facts.hearsWords = !heardWords.isEmpty
    facts.hasBackgroundNews = background?.hasNews == true
    facts.isShown = isWorking && task?.isShowing == true
    facts.isWatching = isWatching
    return .resolve(facts)
  }

  /// Something keeps requests from working, and the user can do something about it.
  var showsNotice: Bool {
    !isTaskActive && (voiceUnavailableNotice || messageNeedsAISettings || hasFailedAtOnce)
  }
  /// A request that needed no task failed; its message says why.
  private(set) var hasFailedAtOnce = false

  var heardWords: String {
    if let words = partialTranscript?.text, !words.isEmpty { return words }
    if isStarting, !text.isEmpty { return text }
    return recentWords
  }
  var resultText: String {
    if let instantResult { return instantResult }
    if case .finished(let answer) = task?.state { return answer }
    return message
  }
  var finishedSteps: Int {
    guard showsTask, isTaskActive || !isResultFolded else { return 0 }
    return task?.log.count { $0.outcome == .done } ?? 0
  }

  func recovery(for action: RecoveryAction) -> (() -> Void)? {
    switch action {
    case .retry: { [weak self] in self?.retryLast() }
    case .openAISettings: openAISettings
    case .openAccessibilitySettings: openAccessibilitySettings
    case .openVoiceSettings: openSpeechSettings
    case .openMicrophoneSettings: openMicrophoneSettings
    }
  }

  /// Opens the drawer for a pointer that stays, and closes it when it has gone.
  func lookAtRail(_ isOver: Bool) {
    looking?.cancel()
    looking = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(isOver ? 160 : 380))
      guard !Task.isCancelled, let self, self.isLookedAt != isOver else { return }
      self.isLookedAt = isOver
      if !isOver, !self.isResultFolded { self.foldWhenRead() }
    }
  }

  func railClicked() {
    if isPanelKey { return releaseKeyboard() }
    if !isOpen { return open() }
    panel?.makeKeyAndOrderFront(nil)
  }

  /// The words that began a task stay a moment, so that a mishearing is noticed.
  private func showWords(_ words: String) {
    recentWords = words
    forgetting?.cancel()
    forgetting = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(2400))
      if !Task.isCancelled { self?.recentWords = "" }
    }
  }

  /// A short result goes away by itself once it could be read. Long ones and errors wait.
  private func foldWhenRead() {
    folding?.cancel()
    guard !isCheck, !isTaskActive, let seconds = readingSeconds else { return }
    folding = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled, let self, !self.isTaskActive, !self.isLookedAt, !self.isPanelKey else { return }
      self.foldResult()
    }
  }
  private var readingSeconds: Double? {
    if instantResult != nil { return RailDrawer.readingSeconds(resultText) }
    switch task?.state {
    case .finished(let answer): return RailDrawer.readingSeconds(answer)
    case .stopped:
      if case .failed = phase { return nil }
      return 2.5
    default: return nil
    }
  }

  func foldResult() {
    folding?.cancel()
    isResultFolded = true
    instantResult = nil
    hasFailedAtOnce = false
    if isPanelKey { releaseKeyboard() }
    // Nothing is left to show, and nobody is listening.
    guard !isTaskActive, text.isEmpty else { return }
    // Then what waits in the background has its turn.
    if background?.hasNews == true { return showBackground() }
    if !isOpen { hidePanel() } else if !isListening { dismiss() }
  }

  /// Something runs or was found, so the bar shows that.
  var showsTask: Bool { task.map { $0.state != .idle } ?? false }
  /// Typed input stays available while a task works (for steering or queueing), except when `AgentCard`
  /// already shows its own answer field.
  var takesRequest: Bool { isOpen && !isAsking }
  private func show(takesKeyboard: Bool = true) {
    #if DEBUG
      if HomeSmoke.isUnseen { return }
    #endif
    if let panel {
      if isImagePreviewOrSheetPresented() {
        if !isPanelHiddenForImagePreview {
          isPanelHiddenForImagePreview = true
          panelWasKeyBeforeImagePreview = panel.isKeyWindow
          panel.orderOut(nil)
        }
        return
      }
      isPanelHiddenForImagePreview = false
      panelWasKeyBeforeImagePreview = false
      if takesKeyboard { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
      return
    }
    guard let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
    railGrowsDown = railPlace.growsDown(in: area)
    let panel = KeyPanel(
      contentRect: railPlace.strip(in: area),
      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    panel.title = "Request"
    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovable = false
    panel.onCancel = { [weak self] in self?.escape() }
    panel.onClose = { [weak self] in self?.dismiss() }
    let host = NSHostingView(rootView: SideRailView(bar: self))
    host.sizingOptions = []
    panel.contentView = host
    let center = NotificationCenter.default
    for observer in panelObservers { center.removeObserver(observer) }
    panelObservers = [
      center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) {
        [weak self] _ in MainActor.assumeIsolated { self?.isPanelKey = true }
      },
      center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) {
        [weak self] _ in
        MainActor.assumeIsolated {
          self?.isPanelKey = false
          if self?.isResultFolded == false { self?.foldWhenRead() }
        }
      },
      center.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.refit() } },
    ]
    self.panel = panel
    if isImagePreviewOrSheetPresented() {
      isPanelHiddenForImagePreview = true
      panelWasKeyBeforeImagePreview = takesKeyboard
      panel.orderOut(nil)
    } else if takesKeyboard {
      panel.makeKeyAndOrderFront(nil)
    } else {
      panel.orderFrontRegardless()
    }
  }

  /// Explicit override for callers that show a captured-image preview without a sheet.
  func setImagePreviewPresented(_ presented: Bool) {
    imagePreviewOverrideVisible = presented
    updatePanelForImagePreview()
  }

  /// Hide/reposition the floating panel while an image preview (visual consent sheet or explicit
  /// preview flag) is on screen, then restore and re-fit it when the preview closes.
  private func observeImagePreviewSheets() {
    guard sheetObserverTokens.isEmpty else { return }
    let center = NotificationCenter.default
    let begin = center.addObserver(
      forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.hidePanelForImagePreview() }
    }
    let end = center.addObserver(
      forName: NSWindow.didEndSheetNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.updatePanelForImagePreview()
        self?.scheduleImagePreviewRestoreCheck()
      }
    }
    sheetObserverTokens = [begin, end]
  }

  /// AppKit can clear the sheet relationship just after `didEndSheetNotification`; re-check on the
  /// next main-actor turn so the floating panel is always restored after the preview closes.
  private func scheduleImagePreviewRestoreCheck() {
    Task { @MainActor [weak self] in
      await Task.yield()
      guard let self else { return }
      self.updatePanelForImagePreview()
    }
  }

  private func isImagePreviewOrSheetPresented() -> Bool {
    if imagePreviewOverrideVisible { return true }
    return NSApp.windows.contains { window in
      if let panel, window === panel { return false }
      return window.attachedSheet != nil || window.sheetParent != nil
    }
  }

  private func hidePanelForImagePreview() {
    guard let panel, !isPanelHiddenForImagePreview, !isWatching else { return }
    isPanelHiddenForImagePreview = true
    panelWasKeyBeforeImagePreview = panel.isKeyWindow
    panel.orderOut(nil)
  }

  private func updatePanelForImagePreview() {
    guard let panel else { return }
    if !isWatching, isImagePreviewOrSheetPresented() {
      hidePanelForImagePreview()
      return
    }
    guard isPanelHiddenForImagePreview else { return }
    isPanelHiddenForImagePreview = false
    let restoreKey = panelWasKeyBeforeImagePreview
    panelWasKeyBeforeImagePreview = false
    guard isOpen, !isDocked else { return }
    if restoreKey {
      panel.makeKeyAndOrderFront(nil)
    } else {
      panel.orderFrontRegardless()
    }
    fit(panel.frame.size)
  }

  private var railArea: CGRect? {
    let screen = panel?.isVisible == true ? panel?.screen : nil
    return (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
  }

  /// A display came, went or changed.
  private func refit() {
    if let panel { fit(panel.frame.size) }
  }

  /// Fits the window to what it shows, so that clicks pass around it. It grows at once and shrinks
  /// after the drawer has gone; what moves in between is drawn by Core Animation alone.
  func fit(_ size: CGSize) {
    guard let panel, let area = railArea, size.height > 1, size.width > 1 else { return }
    let down = railPlace.growsDown(in: area)
    if railGrowsDown != down { railGrowsDown = down }
    let frame = railPlace.window(size, in: area)
    shrinking?.cancel()
    guard frame != panel.frame else { return }
    let isSmaller = panel.isVisible && panel.frame.contains(frame)
      && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !isCheck
    guard isSmaller else {
      panel.setFrame(frame, display: true)
      return panel.invalidateShadow()
    }
    shrinking = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(190))
      guard !Task.isCancelled, let self, let panel = self.panel else { return }
      panel.setFrame(frame, display: true)
      panel.invalidateShadow()
    }
  }

  /// The strip follows the pointer, and stays at the nearest edge once it is let go.
  func dragRail(by way: CGSize, isOver: Bool) {
    guard let panel, let area = railArea else { return }
    guard isOver else {
      let now = panel.frame.origin
      return panel.setFrameOrigin(NSPoint(x: now.x + way.width, y: now.y + way.height))
    }
    var strip = CGRect(origin: panel.frame.origin, size: RailPlace.strip)
    if railPlace.edge == .right { strip.origin.x = panel.frame.maxX - strip.width }
    if railGrowsDown { strip.origin.y = panel.frame.maxY - strip.height }
    railPlace = RailPlace(nearest: strip, in: area)
    aside = nil
    if !isCheck { UserDefaults.standard.set(railPlace.saved, forKey: "railPlace") }
    fit(panel.frame.size)
  }

  /// The task is about to press something: the strip never lies over it.
  func makeRoom(for spot: CGPoint) {
    guard let panel, panel.isVisible, let area = railArea, panel.frame.insetBy(dx: -6, dy: -6).contains(spot)
    else { return }
    let place = railPlace.away(from: spot, in: area)
    if place != railPlace {
      aside = aside ?? railPlace
      railPlace = place
      railGrowsDown = place.growsDown(in: area)
    }
    isLookedAt = false
    shrinking?.cancel()
    panel.setFrame(place.strip(in: area), display: true)
  }

  private func returnFromAside() {
    guard let place = aside else { return }
    aside = nil
    railPlace = place
    refit()
  }

  // MARK: Voice

  /// Reconciles live listening state immediately after speech refresh or permission changes.
  func syncVoiceReadiness() {
    let summary = speechStatusSummary
    if !summary.isReady {
      if isListening {
        isListening = false
        wantsVoice = false
        mic.forget()
      }
      if voiceUnavailableNotice, !lastUnavailableMessage.isEmpty, message == lastUnavailableMessage {
        message = summary.unavailableMessage
        lastUnavailableMessage = summary.unavailableMessage
      }
    } else if voiceUnavailableNotice {
      voiceUnavailableNotice = false
      if !lastUnavailableMessage.isEmpty, message == lastUnavailableMessage {
        message = ""
      }
      lastUnavailableMessage = ""
    }
    updateMic()
  }

  private func updateMic() {
    let voiceReady = isVoiceReady
    if !voiceReady, isListening {
      isListening = false
    }
    let needed = voiceReady && (listensForName || isListening)
    // During a task every phrase stands alone, so that "stop" or redirects stay distinct.
    let isBusy = isTaskActive && early == nil
    mic.joinsPhrases = isAnswering || (isListening && !isBusy)
    mic.isSensitiveStopMode = isTaskActive
    mic.isAskingQuestion = hasQuestion
    mic.configurePauses(
      profile: isPatient ? .patient : .balanced,
      isPatient: isPatient,
      pause: VoiceDispatchTiming.micPauseSeconds(
        isPatient: isPatient,
        isAnswering: isAnswering,
        isBusy: isBusy,
        isListening: isListening
      )
    )
    // Only while the user means to talk to Windwake; waiting for the name needs no live words.
    mic.usesLiveWords = needed && isListening && !isPatient
    if needed, !mic.isOn, !isCheck { mic.start() }
    if !needed, mic.isOn { mic.stop() }
  }

  /// Listens until the bar closes, the microphone is switched off, or the user types.
  /// Refuses to claim listening or open the microphone when local speech or mic access isn't ready.
  /// The user is about to ask something.
  @ObservationIgnored var onWake: (() -> Void)?

  func listen() {
    onWake?()
    let summary = speechStatusSummary
    guard summary.isReady else {
      isListening = false
      wantsVoice = false
      voiceUnavailableNotice = true
      lastUnavailableMessage = summary.unavailableMessage
      messageNeedsAISettings = false
      message = summary.unavailableMessage
      updateMic()
      return
    }
    voiceUnavailableNotice = false
    lastUnavailableMessage = ""
    messageNeedsAISettings = false
    isListening = true
    wantsVoice = true
    if !wasSummoned { mic.forget() }
    updateMic()
  }

  /// Stops at once when the live recognizer hears "stop"/"cancel" (even on a quiet or sensitive
  /// burst while a task runs). Runs at most once per utterance ID (guarded in `MicListener`).
  private func handleLiveStop(id: UUID, text: String) {
    ReadAloud.shared.stop()
    clearSearchingMessage()
    clearPendingReview()
    cancelPendingLocalActions()
    if isTaskActive {
      clearVoiceDraft()
      stopActiveTask(reason: "Stopped by voice.")
    } else if isOpen {
      clearActiveVoiceTurn()
      drop("Cancelled. What next?")
    }
    closeUtterance(id)
  }

  /// Clears `"Searching…"` / utterance-owned transcribing status on terminal paths.
  private func clearSearchingMessage(for id: UUID? = nil) {
    if let id, let owner = statusUtteranceID, owner != id { return }
    if message == "Searching…" || message == "Thinking…" || message == "Transcribing what you said…"
      || message == "Finishing the last phrase…"
    {
      message = ""
    }
    if barNotice == .transcribing || barNotice == .finishing { barNotice = .none }
    if id == nil || statusUtteranceID == id { statusUtteranceID = nil }
  }

  /// Keeps listening without resetting active capture, live recognizer, tracker, or queued finals.
  private func keepListening() {
    if isOpen, wantsVoice, isVoiceReady { isListening = true } else if !isVoiceReady { isListening = false }
    updateMic()
  }

  /// Single acceptance hook: marks the bar as having an accepted request, commits joined audio,
  /// and learns speaker loudness at most once per utterance.
  private func acceptUtterance(_ utteranceID: UUID?) {
    hasAcceptedFirstRequest = true
    guard let id = utteranceID else { return }
    mic.commitJoined(for: id)
    guard var record = mic.utterance(id: id), !record.loudnessLearned,
      let db = record.loudnessDB, db > -70
    else { return }
    record.loudnessLearned = true
    mic.updateUtterance(id) { $0.loudnessLearned = true }
    handsFree.accept(loudnessDB: db)
  }

  /// Single close hook: releases the turn, wakes any waiting handover, clears its status, and
  /// closes the utterance record (watchdog entry + uncommitted joined audio).
  private func closeUtterance(_ id: UUID) {
    clearSearchingMessage(for: id)
    forgetPrediction(id)
    turns[id] = nil
    resumeWaiters(for: id)
    mic.closeUtterance(id)
  }

  private func resumeWaiters(for id: UUID) {
    guard let waiters = stepWaiters.removeValue(forKey: id) else { return }
    for waiter in waiters { waiter.resume() }
  }

  /// Suspends until all local steps for `id` have finished (zero polling).
  private func awaitTurnIdle(_ id: UUID) async {
    guard turns[id]?.isWorking == true else { return }
    await withCheckedContinuation { continuation in
      stepWaiters[id, default: []].append(continuation)
    }
  }

  /// Single decision per utterance before any final execution, early start, or spoken confirmation.
  /// Stop/cancel always passes. Short non-commands with no live words drop silently in every
  /// language. Confirming a held request with "yes"/"do it" requires the known loudness of THIS
  /// very utterance (never nil/borrowed).
  private func decideUtterance(
    _ text: String,
    utteranceID: UUID?,
    isKnownCommand: Bool,
    isApprovalPhrase: Bool = false,
    checkGrammarOnFirst: Bool = false
  ) -> HandsFreeGate.Decision {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if SpokenRequest.isStopCommand(trimmed) || SpokenRequest.isTakenBack(trimmed)
      || SpokenRequest.closesBar(trimmed)
    {
      return .accept
    }
    let record = mic.utterance(id: utteranceID)
    let db = record?.loudnessDB
    if isApprovalPhrase {
      guard let db else { return .dropQuiet }
      return handsFree.isQuietComparedToSpeaker(db) ? .dropQuiet : .accept
    }
    // No live words + short + not a command drops in every language ONLY when there is also no
    // strong evidence of a real person speaking (so non-English commands like Spanish still pass,
    // while key clicks/noise stay dropped).
    let wordCount = Self.normalizedVoiceWords(trimmed).count
    if mic.usesLiveWords, let record, !record.hadLiveWords, wordCount <= 3, !isKnownCommand {
      if !record.soundsSpoken || record.isUncertain { return .dropQuiet }
    }
    // First phrase within 10 s of opening skips English grammar, but still respects learned
    // loudness whenever a baseline exists.
    let inOpeningWindow =
      !hasAcceptedFirstRequest
      && openedAt.map { $0.duration(to: .now) < .seconds(10) } == true
    if inOpeningWindow && !hasQuestion && !isTaskActive {
      if let db, handsFree.isQuietComparedToSpeaker(db) { return .dropQuiet }
      if checkGrammarOnFirst, !isKnownCommand,
        HandsFreeGate.shouldFilterGrammar(language: mic.language, text: trimmed),
        !HandsFreeGate.looksLikeRequest(trimmed)
      {
        return .holdAsChatter
      }
      return .accept
    }
    let context: HandsFreeGate.Context =
      hasQuestion ? .answeringQuestion
      : (isTaskActive ? .runningTask : .followUp)
    let resolvedDB = db ?? -90
    return handsFree.decide(
      trimmed, loudnessDB: resolvedDB, context: context,
      language: mic.language, isKnownCommand: isKnownCommand)
  }

  /// Holds spoken words in the drawer with "Do it" and "Cancel" so no state waits silently.
  /// Stored separately from the editable draft so clearing voice draft state never hides them,
  /// and never calls `mic.forget()` so newer speech stays intact.
  /// When `isChatter` is true, opens nothing, shows no buttons and no message; if the drawer is
  /// already open its words show dimmed for 4 s, and "do it" still runs it.
  private func holdForReview(
    _ words: String,
    note: String,
    isChatter: Bool = false,
    loudnessDB: Float? = nil
  ) {
    reviewTimer?.cancel()
    reviewTimer = nil
    let cleaned = words.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    pauseStart()
    clearSearchingMessage()
    if !isChatter { message = note }
    let hasEarly = !isChatter && early != nil
    pendingReview = PendingReview(
      words: cleaned, note: isChatter ? "" : note, isChatter: isChatter,
      loudnessDB: loudnessDB, hasEarlyTask: hasEarly)
    if isChatter {
      reviewTimer = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, let self,
          self.pendingReview?.isChatter == true,
          self.pendingReview?.words == cleaned
        else { return }
        self.clearPendingReview()
      }
    } else if hasEarly {
      let timeout = earlyReviewTimeout
      reviewTimer = Task { @MainActor [weak self] in
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled, let self,
          self.pendingReview?.hasEarlyTask == true,
          self.pendingReview?.words == cleaned
        else { return }
        self.clearPendingReview()
        self.takeBackEarly()
        self.message = "Cancelled — nothing ran because I didn’t get confirmation."
        self.keepListening()
      }
    }
    keepListening()
  }

  private func clearPendingReview() {
    reviewTimer?.cancel()
    reviewTimer = nil
    pendingReview = nil
  }

  /// Runs the words currently held for review.
  func confirmPendingReview() {
    guard let review = pendingReview else { return }
    clearPendingReview()
    if early != nil && isTaskActive {
      finishEarly(review.words)
      return
    }
    if review.isChatter, let db = review.loudnessDB, db > -70 {
      handsFree.accept(loudnessDB: db)
    }
    hasAcceptedFirstRequest = true
    text = review.words
    voiceDraftText = nil
    wasSpoken = true
    submit()
  }

  /// Dismisses the words currently held for review and keeps listening.
  /// If an early task was started for the reviewed phrase, takes it back cleanly.
  func cancelPendingReview() {
    clearPendingReview()
    if early != nil {
      takeBackEarly()
      keepListening()
      return
    }
    message = ""
    keepListening()
  }

  private static func isReviewConfirmation(_ raw: String) -> Bool {
    let words = normalizedVoiceWords(raw)
    let phrase = words.joined(separator: " ")
    return [
      "yes", "yeah", "yep", "yup", "do it", "please do it", "yes do it",
      "go ahead", "run it", "sure", "ok do it", "okay do it",
    ].contains(phrase)
  }

  private static func isReviewCancellation(_ raw: String) -> Bool {
    let words = normalizedVoiceWords(raw)
    let phrase = words.joined(separator: " ")
    return ["no", "nope", "nah", "cancel", "cancel it", "never mind", "nevermind", "forget it"]
      .contains(phrase) || SpokenRequest.isStopCommand(raw)
  }

  /// The microphone button.
  func silence() {
    wantsVoice = false
    clearPendingReview()
    if early != nil, text.isEmpty {
      stopActiveTask(reason: "Stopped before the end of your request.")
    }
    voiceUnavailableNotice = false
    pauseStart()
    endListening()
  }

  private func endListening() {
    isListening = false
    clearActiveVoiceTurn()
    mic.forget()
    updateMic()
  }

  /// Ready for the next request.
  private func listenAgain() {
    clearActiveVoiceTurn()
    mic.forget()
    if isOpen, wantsVoice, isVoiceReady { isListening = true } else if !isVoiceReady { isListening = false }
    updateMic()
  }

  /// Shows how the task goes. Its question may be answered by voice.
  func agentChanged(_ state: AgentLoop.State) {
    let hadQuestion = hasQuestion
    hasQuestion = false
    switch state {
    case .idle:
      activeRedirect = nil
      busyNotice = ""
      isDismissedWhileActive = false
    case .thinking:
      ReadAloud.shared.stop()
      if ScreenNumbers.shared.count > 0 { ScreenNumbers.shared.hide() }
      isResultFolded = false
      instantResult = nil
      hasFailedAtOnce = false
      folding?.cancel()
      message = workingMessage
    case .acting:
      recordFirstFeedbackIfNeeded()
      message = workingMessage
    case .confirming:
      recordFirstFeedbackIfNeeded()
      busyNotice = ""
      message = "Needs your approval"
      if isDismissedWhileActive {
        isOpen = true
        isDismissedWhileActive = false
        show(takesKeyboard: false)
      }
    case .asking(let question):
      recordFirstFeedbackIfNeeded()
      busyNotice = ""
      hasQuestion = true
      message = question
      if isDismissedWhileActive {
        isOpen = true
        isDismissedWhileActive = false
        show(takesKeyboard: false)
      }
    case .finished(let answer):
      if isSpokenTask { ReadAloud.shared.read(answer) }
      isSpokenTask = false
      activeRedirect = nil
      busyNotice = ""
      isDismissedWhileActive = false
      if !isOpen { endVisualSession?("Task finished.") }
      finalizePerformance(outcomeLabel: "done", active: false)
      message = "Done. What next?"
    case .stopped(let reason):
      activeRedirect = nil
      busyNotice = ""
      isDismissedWhileActive = false
      let safe = FailureDiagnostics.sanitize(reason, maxLength: 260)
      endVisualSession?(safe)
      message = safe
      let classified = TaskPhase.classifyStopped(safe, origin: currentAgentOrigin)
      if case .failed = classified {
        finalizePerformance(outcomeLabel: "failed", active: false)
        // Never keep claiming "Listening on this Mac" immediately under a failed task.
        endListening()
      } else {
        if !stopHooksHandledByCaller {
          cancelInFlightRequests?(safe)
          stopCapture?(safe)
        }
        finalizePerformance(outcomeLabel: "cancelled", active: false)
      }
    }
    if !state.isActive { forgetEarly() }
    // Words said for one thing never count for the next.
    if !state.isActive {
      observationStatus = ""
      statusNote = ""
    }
    if hasQuestion != hadQuestion || !state.isActive { mic.forget() }
    let ownsPrompt: Bool = {
      switch state {
      case .confirming, .asking: return true
      default: return false
      }
    }()
    if !state.isActive || ownsPrompt || hasQuestion != hadQuestion {
      clearActiveVoiceTurn()
    }
    updateMic()
    if state == .idle, !isOpen { hidePanel() }
    guard !state.isActive else { return }
    returnFromAside()
    if panel != nil { foldWhenRead() }
  }

  private func heardNothing() {
    clearSearchingMessage()
    if early != nil, text.isEmpty { return reviewEarly() }
    if isActivelyListening, !isStarting { message = "Didn’t catch that. Still listening, say it again" }
  }

  /// Displays interim speech separately from committed typed drafts.
  /// Never executes commands unless `safety == .safeClause` and `safeClauseHandler` is wired.
  func updatePartialTranscript(
    _ raw: String,
    id: UUID = UUID(),
    safety: VoiceClauseSafety = .partialOnly,
    allowExecution: Bool = true
  ) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      clearPartialTranscript(id: id)
      return
    }
    if isConfirming && BusyInstructionRouter.isApprovalPhrase(trimmed) {
      partialTranscript = PartialTranscriptState(
        id: id,
        text: FailureDiagnostics.sanitize(trimmed, maxLength: 160),
        isFinal: false,
        safety: .blockedApproval
      )
      busyNotice = "Use Allow once or Don’t allow above. Voice cannot approve actions."
      message = busyNotice
      return
    }
    // Never overwrite a user's manually typed draft.
    if !text.isEmpty && !wasSpoken { return }
    onWords(trimmed)
    let resolvedSafety = safety == .safeClause && (isConfirming || isAsking || safeClauseHandler == nil)
      ? .partialOnly
      : safety
    // When it waits for the final words, a clause is only shown: its final text steers the task.
    let safeExecutionAllowed = !waitsForFinalWords && resolvedSafety == .safeClause
      && allowExecution
      && !VoiceStableClausePolicy.shouldDefer(
        trimmed, stage: .earlyPartial,
        isTaskActive: isTaskActive,
        hasPendingVoiceTurnOrSpelling: hasPendingVoiceTurnOrSpelling)
      && acceptsVoiceSafeClauses
      && !isVisualConsentPending
      && !hasQuestion
      && Self.isCompleteExplicitlySafeClause(trimmed)
    partialTranscript = PartialTranscriptState(
      id: id,
      text: FailureDiagnostics.sanitize(trimmed, maxLength: 240),
      isFinal: resolvedSafety == .finalTranscript,
      safety: resolvedSafety
    )
    if resolvedSafety == .safeClause, safeExecutionAllowed,
      claimSafeClauseExecution(id), let safeClauseHandler
    {
      if safeClauseHandler(trimmed, id) {
        handledSafeClauseIDs.insert(id)
        if !handledSafeClauses.contains(where: { $0.id == id }) {
          handledSafeClauses.append(HandledSafeClause(
            id: id, text: trimmed, appendedToAgent: !earlyDispatchedClauseIDs.contains(id)))
        }
        if message.isEmpty || message == "Running safe step…" {
          message = "Running safe step…"
        }
      }
    }
  }

  func clearPartialTranscript(id: UUID? = nil) {
    guard let current = partialTranscript else { return }
    if let id, current.id != id { return }
    partialTranscript = nil
  }

  /// Displays a bounded live partial transcript from `SpeechIncrementalTracker` as display-only.
  func applyPartialDisplay(_ display: SpeechPartialDisplay?) {
    guard let display else {
      clearPartialTranscript()
      return
    }
    updatePartialTranscript(display.text, id: display.utteranceID, safety: .partialOnly)
  }

  /// Routes stabilized safe clauses through the optional handler; other clauses stay display-only.
  /// Inactive foreground input may dispatch complete safe local actions mid-speech in spoken order.
  func applyStableClauses(_ clauses: [SpeechStableClause]) {
    for clause in clauses {
      rememberStableClause(clause)
      guard !handledSafeClauseIDs.contains(clause.id) else { continue }
      guard markStableClauseSeen(clause.id) else { continue }
      guard !clause.isRetracted, !clause.isCorrection else { continue }
      guard clause.isSafeToAct, case .safe = clause.safety else { continue }

      if clause.isFinal {
        // Final clauses stay display-only; the authoritative final transcript routes through heard.
        updatePartialTranscript(
          clause.text, id: clause.id, safety: .finalTranscript, allowExecution: false)
        continue
      }

      let decision = VoiceDirectiveIntent.resolve(
        clause.text,
        id: clause.id,
        source: .voice,
        pathway: .stableClause,
        host: voiceDirectiveHostState
      )
      // Drop clearly quieter background clauses (except stop commands) before they can start
      // early work or append to an in-flight request.
      let isStopClause: Bool = {
        if case .local(.stop) = decision.intent { return true }
        return SpokenRequest.isStopCommand(clause.text)
      }()
      if !isStopClause, hasAcceptedFirstRequest,
        let clauseDB = mic.utterance(id: clause.utteranceID)?.loudnessDB,
        handsFree.isQuietComparedToSpeaker(clauseDB)
      {
        continue
      }
      let allowsBareLocalContinuation = !isTaskActive && !hasPendingVoiceTurnOrSpelling
        && !earlyDispatchedActionKeys.isEmpty
        && voiceLocalActionPlan(for: clause.text, allowsBareContinuation: true) != nil
      let deferStableClause = VoiceStableClausePolicy.shouldDefer(
        clause.text, stage: .earlyPartial,
        isTaskActive: isTaskActive,
        hasPendingVoiceTurnOrSpelling: hasPendingVoiceTurnOrSpelling,
        isSafeLocalContinuation: allowsBareLocalContinuation)

      switch decision.intent {
      case .local(let command):
        guard isIntentionalVoiceInput else { continue }
        if waitsForFinalWords && command == .resume { continue }
        if executeLocalVoiceControl(command, id: clause.id, text: clause.text) {
          handledSafeClauseIDs.insert(clause.id)
          if !handledSafeClauses.contains(where: { $0.id == clause.id }) {
            handledSafeClauses.append(HandledSafeClause(
              id: clause.id, text: clause.text, appendedToAgent: false))
          }
        }
      case .hold(let reason):
        updatePartialTranscript(
          clause.text, id: clause.id, safety: .partialOnly, allowExecution: false)
        message = reason.message
      case .blocked(let reason):
        updatePartialTranscript(
          clause.text, id: clause.id, safety: .partialOnly, allowExecution: false)
        message = reason.message
      case .appendClause where early != nil && isTaskActive:
        guard acceptsVoiceSafeClauses, Self.isCompleteExplicitlySafeClause(clause.text),
          !VoiceStableClausePolicy.isLoneWordOrSpellingFragment(clause.text)
        else { continue }
        // The next pause or the final text brings the rest, better heard.
        if earlyGuess != nil { continue }
        early?.add(clause.text)
        if let request = early?.text { _ = hearMore?(request, false, false) }
      case .correction where early != nil && isTaskActive:
        // The finished sentence says what it corrects.
        continue
      case .appendClause:
        let displayOnly = deferStableClause
        if isTaskActive {
          updatePartialTranscript(
            clause.text, id: clause.id,
            safety: displayOnly ? .partialOnly : .safeClause,
            allowExecution: !displayOnly && acceptsVoiceSafeClauses)
        } else {
          let eligible = acceptsVoiceSafeClauses && !displayOnly
            && Self.isCompleteExplicitlySafeClause(clause.text)
          updatePartialTranscript(
            clause.text, id: clause.id,
            safety: displayOnly ? .partialOnly : .safeClause,
            allowExecution: false)
          // `followLive` already did what this phrase asks for, or left it to a task.
          if eligible, turns[clause.utteranceID] == nil,
            earlyDispatchSafeLocalAction(text: clause.text, id: clause.id)
          {
            let plan = lastEarlyLocalActionPlan
            handledSafeClauseIDs.insert(clause.id)
            let stepTexts = plan?.steps.map(\.sourceText) ?? [clause.text]
            for stepText in stepTexts where !stepText.isEmpty {
              if !handledSafeClauses.contains(where: {
                $0.id == clause.id && $0.text == stepText
              }) {
                handledSafeClauses.append(HandledSafeClause(
                  id: clause.id, text: stepText, appendedToAgent: false))
              }
            }
            if message.isEmpty || message == "Running safe step…" {
              message = "Opening…"
            }
          }
        }
      case .correction:
        let displayOnly = deferStableClause
        if isTaskActive {
          updatePartialTranscript(
            clause.text, id: clause.id,
            safety: displayOnly ? .partialOnly : .safeClause,
            allowExecution: !displayOnly && acceptsVoiceSafeClauses)
        } else {
          cancelPendingLocalActions()
          updatePartialTranscript(
            clause.text, id: clause.id, safety: .partialOnly, allowExecution: false)
          holdForReview(
            clause.text,
            note: "Review the correction before running. Earlier actions may have completed.")
        }
      }
    }
  }

  /// Applies one ordering-safe partial outcome from `SpeechIncrementalTracker`.
  /// Provisional text is display-only; only explicitly safe, finalized stable clauses may execute.
  func applyPartialOutcome(_ outcome: SpeechPartialOutcome) {
    guard !outcome.ignoredStale else { return }
    if let dropped = droppedUtteranceID {
      guard let id = outcome.display?.utteranceID ?? outcome.stableClauses.last?.utteranceID,
        id != dropped
      else { return }
      droppedUtteranceID = nil
    }
    if let utteranceID = outcome.display?.utteranceID
      ?? outcome.stableClauses.last?.utteranceID,
      utteranceID != activePartialUtteranceID
    {
      activePartialUtteranceID = utteranceID
      handledSafeClauseIDs.removeAll()
      handledSafeClauses.removeAll()
      utteranceClauses.removeAll()
      pendingFinalTextDecision = nil
      pendingFinalAllowsBareLocalContinuation = false
      lastEarlyLocalActionPlan = nil
      earlyDispatchedActionKeys.removeAll()
    }
    if let display = outcome.display { applyPartialDisplay(display) }
    applyStableClauses(outcome.stableClauses)
    for clause in outcome.stableClauses where !clause.isFinal { utteranceClauses.append(clause.text) }
    startEarlyIfClear(heard: outcome.display?.text)
  }

  // MARK: Steps while the user speaks

  /// The names a spoken step may hold. Made again when the user's sites were read anew.
  private var spokenNames: SpokenNames {
    let book = sites()
    if let knownNames, knownNames.sites == book.revision { return knownNames.names }
    let browsers = Desktop.apps.filter { ScreenReader.isBrowser($0.value) }.keys
    let names = SpokenNames(
      apps: Array(Desktop.apps.keys), browsers: Set(browsers), sites: book,
      region: Locale.current.region?.identifier)
    knownNames = (names, book.revision)
    namesRevision += 1
    return names
  }

  /// Brings the names up to date first, because they decide whether a prediction still holds.
  private var predictionContext: LocalPrediction.Context {
    _ = spokenNames
    return LocalPrediction.Context(apps: Desktop.apps, namesRevision: namesRevision)
  }

  /// What was read ahead while the words were said, if reading them now would give the same.
  private func prediction(for words: String, scene: SpokenScene) -> LocalPrediction? {
    guard localPredictionEnabled, localPredictor.prepared != nil else { return nil }
    return localPredictor.reading(of: words, scene: scene, context: predictionContext)
  }

  private func readSteps(_ words: String, scene: SpokenScene) -> SpokenSteps {
    prediction(for: words, scene: scene)?.steps
      ?? SpokenSteps(words, names: spokenNames, scene: scene)
  }

  private func forgetPrediction(_ id: UUID? = nil) {
    if localPredictor.prepared != nil { localPredictor.invalidate(id) }
  }

  /// What the last phrase opened counts for the next one, as long as it is still in front.
  /// What is left of a request after the opening that the bar does by itself.
  func wordsLeft(of request: String) -> String? {
    SpokenSteps(request, names: spokenNames, scene: SpokenScene(browser: scene?.value.browser)).rest
  }

  private var sceneNow: SpokenScene {
    let front = isCheck ? nil : NSWorkspace.shared.frontmostApplication
    let name = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
      ? nil : installedName(of: front)
    if let scene, scene.at.duration(to: .now) < .seconds(90), name == nil || name == scene.app {
      return scene.value
    }
    return SpokenScene(browser: ScreenReader.isBrowser(front?.bundleIdentifier) ? name : nil)
  }

  /// Nothing else is going on that the words could be meant for.
  /// A held chatter review never blocks the next live command.
  private var followsSpeech: Bool {
    let blocksDraft = pendingReview == nil && ( !text.isEmpty || voiceDraftText != nil )
    return !isPatient && early == nil && !isTaskActive && !isWatching && acceptsVoiceSafeClauses
      && !blocksDraft && !hasPendingVoiceTurnOrSpelling && pendingBusyInstructions.isEmpty
  }

  /// Does each plain step of a request as soon as it is said: "open Brave" opens it while the user
  /// goes on with "and then go to Wikipedia". No model is asked. A certain command waits until
  /// the speaker pauses briefly (or words stay unchanged ~0.7 s, or another non-correction step
  /// begins), so corrections like "Open Notes, actually open Calculator" do not misfire.
  func followLive(_ live: MicListener.LiveHearing) {
    if isListening { onWake?() }
    let id = live.utteranceID
    guard followsSpeech, id != droppedUtteranceID, !settledTurns.contains(id),
      mic.utterance(id: id)?.isClosed != true,
      // An earlier phrase that still waits for its meaning may go on in this one.
      turns.allSatisfy({ $0.key == id || $0.value.isClear })
    else { return }
    let words = WakePhrase.command(in: live.text) ?? live.text
    // Stop commands and close words are handled separately (never acted on as local steps).
    if SpeechSegmenter.isExactStopOrCancel(words) || SpeechSegmenter.isExplicitEndStop(words) {
      forgetPrediction()
      return
    }
    // Drop live speech clearly quieter than the learned speaker (even on first phrase if learned).
    if let db = live.loudnessDB, handsFree.isQuietComparedToSpeaker(db) {
      return
    }
    var turn = turns[id] ?? LiveTurn(scene: sceneNow)
    let hearing = LocalPrediction.Hearing(
      utteranceID: id, words: words, steadySeconds: live.steadySeconds,
      quietSeconds: live.quietSeconds, isLast: live.isLast)
    // A later silence update can make an already prepared app ready to dispatch.
    // Reuse its parse, but always evaluate the new timing and speaker evidence.
    let cached = localPredictionEnabled && turns[id] != nil
      && localPredictor.isPrepared(for: hearing, scene: turn.scene, context: predictionContext)
    var steps = (cached ? localPredictor.prepared?.steps : nil)
      ?? SpokenSteps(words, names: spokenNames, scene: turn.scene)
    let spokenSteps = steps
    if steps.isRevised {
      // Immediately remember any step before a correction word as withdrawn — even while the
      // replacement is still incomplete ("Open Notes actually open") — so a later live rewrite or
      // final that drops "actually" can never resurrect it.
      let priorSteps = SpokenSteps.beforeRevision(words, names: spokenNames, scene: turn.scene)
      for old in priorSteps
      where !turn.retractedSteps.contains(where: { $0.isSame(as: old) }) {
        turn.retractedSteps.append(old)
      }
      if let better = SpokenSteps.corrected(words, names: spokenNames, scene: turn.scene) {
        let wanted = better.items.map(\.step)
        turn.retractedSteps.removeAll { r in wanted.contains { $0.isSame(as: r) } }
        let hasStale = turn.steps.contains { old in
          old.status != .failed && !wanted.contains { $0.isSame(as: old.step) }
        }
        if hasStale { cancelPendingLocalActions() }
        steps = better
      } else {
        if turn.steps.contains(where: { $0.status == .waiting }) { cancelPendingLocalActions() }
        turn.isClear = false
        turn.isWhole = live.isLast
        turns[id] = turn
        forgetPrediction()
        return
      }
    }
    turn.isClear = steps.rest == nil && !steps.items.isEmpty
    turn.isWhole = live.isLast
    turns[id] = turn
    if localPredictionEnabled {
      // Preparation never sends partial text to a provider or opens a network destination.
      localPredictor.follow(
        hearing, steps: spokenSteps, corrected: spokenSteps.isRevised ? steps : nil,
        scene: turn.scene, context: predictionContext, sites: sites())
    }
    if waitsForFinalWords {
      guard turn.isClear, !steps.isOpenEnded, steps.items.count == 1,
        let item = steps.items.first, case .open = item.step,
        !item.mayGrow, !Self.requiresVoiceReview(words),
        decideUtterance(words, utteranceID: id, isKnownCommand: true) == .accept
      else { return }
    }
    let ready = steps.items.filter { item in
      // Free text (search words) waits for final text unless EVERY word reported high confidence.
      // Check confidence BEFORE `isLast` so unconfident live searches never fire at phrase end.
      if case .search = item.step {
        if !live.isConfident {
          if message.isEmpty || message == "Done. What next?" {
            statusUtteranceID = id
            message = "Searching…"
          }
          return false
        }
        return live.isLast || live.quietSeconds >= MicListener.sureSeconds
          || (live.steadySeconds >= MicListener.steadyLongSeconds && !live.soundsLikeSpeaker)
      }
      if localPredictionEnabled, case .open(let app) = item.step,
        !steps.isRevised, !live.soundsLikeSpeaker,
        live.quietSeconds >= 0.15, live.speakerQuietSeconds >= 0.15,
        live.steadySeconds >= max(live.quietSeconds, MicListener.certainSteadySeconds),
        words.lowercased() == "open " + app.lowercased(),
        localPredictor.prepared?.route == .open(app)
      {
        // A whole, exact app name already present before this pause. An ASR rewrite
        // during silence (e.g. "note" becoming "Notes") keeps the usual grace period.
        return true
      }
      if live.isLast { return true }
      if item.isClosed && !steps.isRevised { return true }
      // A certain multi-word .open step runs when:
      // - speaker quiet >=200 ms with words steady >=150 ms, OR
      // - the speaker has already been silent >=300 ms and words held >=80 ms, OR
      // - nobody sounds like the speaker with words steady >=700 ms.
      if item.isCertain {
        return (live.steadySeconds >= MicListener.certainSteadySeconds
          && live.speakerQuietSeconds >= MicListener.speakerQuietForCertainSeconds)
          || (live.quietSeconds >= 0.30 && live.steadySeconds >= 0.08)
          || (!live.soundsLikeSpeaker && live.steadySeconds >= MicListener.certainFallbackSteadySeconds)
      }
      // Single-word or growing names wait for a real pause so comma corrections ("Open Notes, actually…")
      // do not fire prematurely even in noisy rooms where "actually" arrives late.
      if item.mayGrow {
        return live.quietSeconds >= MicListener.sureSeconds
          || (!live.soundsLikeSpeaker && live.steadySeconds >= MicListener.steadyLongSeconds)
      }
      return (live.steadySeconds >= MicListener.steadySeconds
        && live.speakerQuietSeconds >= 0.30)
        || live.quietSeconds >= MicListener.sureSeconds
        || (!live.soundsLikeSpeaker && live.steadySeconds >= MicListener.certainFallbackSteadySeconds)
    }
    let toRun = SpokenSteps.remaining(
      ready, done: turn.steps.map(\.step) + turn.retractedSteps)
    let canStartEarly = !waitsForFinalWords && live.isLast && !turn.isClear && !steps.isRevised && !steps.isOpenEnded
      && startEarlyAgent != nil && savedRequest(words) == nil
      && BackgroundTasks.goal(in: words) == nil
      && EarlyRequest.ending(of: words, isUncertain: false) == .complete
      && !Self.requiresVoiceReview(words)
    // Compute route/grammar gate ONLY when an early task is actually possible, and BEFORE state updates.
    let shouldStartEarly: Bool
    if canStartEarly {
      let isKnownRoute = BarRoute.route(
        words, installedApps: Array(Desktop.apps.keys), sites: sites()) != .agent
        || screenOrder(for: words) != nil
      shouldStartEarly = !isKnownRoute
        && decideUtterance(
          words, utteranceID: id, isKnownCommand: false, checkGrammarOnFirst: true) == .accept
    } else {
      shouldStartEarly = false
    }
    if !toRun.isEmpty {
      if pendingReview != nil { clearPendingReview() }
      mic.markPhraseHandled(id: id)
      barNotice = .none
      clearSearchingMessage()
      acceptUtterance(id)
    }
    runSteps(toRun, of: id)
    if turn.isClear { remember(steps.scene) }
    if shouldStartEarly {
      // The final text takes a second or two. The task thinks meanwhile, and still types, sends
      // and answers nothing before that text is there.
      startTask(words, turn: id, isWhole: false)
    }
  }

  /// Lets a task think about what was said up to a pause, while it is still open whether more
  /// follows. It does nothing on the screen before the final text; other words begin it anew.
  func thinkAhead(_ text: String, of id: UUID) {
    guard localPredictionEnabled, startsWhileSpeaking, startEarlyAgent != nil,
      id != droppedUtteranceID, !settledTurns.contains(id), mic.utterance(id: id)?.isClosed != true
    else { return }
    let words = WakePhrase.command(in: text) ?? text
    guard !SpeechSegmenter.isExactStopOrCancel(words), !SpeechSegmenter.isExplicitEndStop(words),
      savedRequest(words) == nil, BackgroundTasks.goal(in: words) == nil,
      EarlyRequest.ending(of: words, isUncertain: false) == .complete, !Self.requiresVoiceReview(words)
    else { return }
    if let guess = earlyGuess, guess.id == id, early != nil {
      guard Self.normalizedVoiceWords(guess.words) != Self.normalizedVoiceWords(words) else { return }
      earlyGuess = (id, words)
      _ = hearMore?(words, false, false)
      return
    }
    guard followsSpeech, turns.allSatisfy({ $0.key == id || $0.value.isClear }) else { return }
    var turn = turns[id] ?? LiveTurn(scene: sceneNow)
    let steps = SpokenSteps(words, names: spokenNames, scene: turn.scene)
    guard turn.handover == nil, !steps.isRevised, !steps.isOpenEnded, steps.rest != nil,
      // What the bar opens by itself is faster than any model, and comes first.
      SpokenSteps.remaining(steps.items, done: turn.steps.map(\.step) + turn.retractedSteps).isEmpty,
      BarRoute.route(words, installedApps: Array(Desktop.apps.keys), sites: sites()) == .agent,
      screenOrder(for: words) == nil,
      decideUtterance(words, utteranceID: id, isKnownCommand: false, checkGrammarOnFirst: true) == .accept
    else { return }
    turn.isClear = false
    turns[id] = turn
    earlyGuess = (id, words)
    startTask(words, turn: id, isWhole: false, isGuess: true)
  }

  /// The phrase has no final text of its own. What it began is done; what was unclear in it must not
  /// keep the next phrase waiting.
  private func phraseIsOver(_ id: UUID) {
    clearSearchingMessage(for: id)
    guard let turn = turns[id] else { return }
    if turn.handover != nil, turn.isWorking { return }
    if turn.isClear { forgetTurnWhenDone(id) } else { turns[id] = nil; resumeWaiters(for: id) }
  }

  private func remember(_ value: SpokenScene) {
    let app = value.isInApp ? nil : value.browser
    scene = value.isInApp ? nil : (value, app, .now)
  }

  private func runSteps(_ steps: [SpokenStep], of id: UUID) {
    guard !steps.isEmpty, var turn = turns[id], turn.steps.count < 12 else { return }
    for step in steps {
      let next = LiveTurn.Step(step: step)
      turn.steps.append(next)
      turns[id] = turn
      enqueueLocalAction(route: route(for: step), request: Self.title(of: step), step: next.id)
    }
    lastRequest = steps.map(Self.title).joined(separator: ", ")
    opened = nil
    message = "Opening…"
  }

  private func note(_ step: UUID?, _ status: LiveTurn.Step.Status) {
    guard let step else { return }
    for id in Array(turns.keys) {
      if let index = turns[id]!.steps.firstIndex(where: { $0.id == step }) {
        turns[id]!.steps[index].status = status
        if turns[id]?.isWorking == false { resumeWaiters(for: id) }
      }
    }
  }

  static func title(of step: SpokenStep) -> String {
    switch step {
    case .open(let app): return "Open \(app)"
    case .visit(let name, _, _): return "Go to \(name)"
    case .search(let query, let place, _, _):
      return "Search \(place ?? "the web") for \(query)"
    }
  }

  private func route(for step: SpokenStep) -> BarRoute {
    func bundle(_ browser: String?, _ name: String) -> String? {
      browser.flatMap { Desktop.apps[$0] } ?? sites().match("open " + name).best?.browser
    }
    switch step {
    case .open(let app): return .open(app)
    case .visit(let name, let url, let browser):
      return .site(KnownSite(url: url, title: name, visits: 0, browser: bundle(browser, name)))
    case .search(let query, let place, let url, let browser):
      if place == nil, browser == nil { return .search(query) }
      return .site(
        KnownSite(
          url: url, title: "\(place ?? "Web") search", visits: 0,
          browser: bundle(browser, place ?? "")))
    }
  }

  /// A request of nothing but plain steps, such as "open Notes and then go to Wikipedia", needs no
  /// model, however it was given. Anything else in it, and all of it goes to a task.
  private func runPlainSteps(of request: String) -> Bool {
    let start = sceneNow
    let steps = readSteps(request, scene: start)
    guard steps.rest == nil, !steps.items.isEmpty, !steps.isRevised, !steps.isOpenEnded,
      steps.items.count <= 8,
      // "Search for Paris and say the population" is no search for all of that.
      !steps.items.contains(where: { item in
        guard case .search(let query, _, _, _) = item.step else { return false }
        return query.lowercased().split { !$0.isLetter }.contains { $0 == "and" || $0 == "then" }
      })
    else { return false }
    let id = UUID()
    turns[id] = LiveTurn(scene: start, isClear: true, isWhole: true)
    text = ""
    voiceDraftText = nil
    wasSpoken = false
    releaseKeyboard()
    runSteps(steps.items.map(\.step), of: id)
    remember(steps.scene)
    forgetTurnWhenDone(id)
    listenAgain()
    return true
  }

  private func settleTurn(_ id: UUID) -> LiveTurn? {
    settledTurns.append(id)
    if settledTurns.count > 32 { settledTurns.removeFirst() }
    let removed = turns.removeValue(forKey: id)
    if removed != nil { resumeWaiters(for: id) }
    return removed
  }

  /// Compares the final text with what was done while it was said. Only what is really new is left
  /// to do. Returns false when the request is none of these steps' business.
  private func finishLive(_ final: SpeechFinalUpdate, turn: LiveTurn?) -> Bool {
    guard mic.utterance(id: final.utteranceID)?.isClosed != true else { return suppressFinal() }
    let done = turn?.kept ?? []
    let executed = turn?.executed ?? []
    guard !isTaskActive else { return !done.isEmpty && suppressFinal() }
    guard turn?.steps.isEmpty == false || followsSpeech else { return false }
    if final.isRetracted {
      guard !done.isEmpty else { return false }
      cancelPendingLocalActions()
      return suppressFinal("Cancelled. Earlier actions may have completed.")
    }
    let words = WakePhrase.command(in: final.text) ?? final.text
    let start = turn?.scene ?? sceneNow
    let ready = prediction(for: words, scene: start)
    var steps = ready?.steps ?? SpokenSteps(words, names: spokenNames, scene: start)
    let isKnown = !steps.items.isEmpty || route(words) != .agent
    // Single decision BEFORE any final execution from `finishLive`.
    let gate = decideUtterance(words, utteranceID: final.utteranceID, isKnownCommand: isKnown)
    if done.isEmpty && gate == .dropQuiet {
      mic.discardUtterance(final.utteranceID)
      return suppressFinal()
    }
    if done.isEmpty && gate == .holdAsChatter {
      // Hand off to processFinalSpoken so hallucination drop vs chatter hold uses one rule.
      return false
    }
    if steps.isRevised {
      if let better = ready?.corrected
        ?? SpokenSteps.corrected(words, names: spokenNames, scene: start)
      {
        steps = better
      } else {
        guard !done.isEmpty else { return false }
        cancelPendingLocalActions()
        return suppressReview(
          words: words,
          note: "Check what I heard before running. Earlier actions may have completed.")
      }
    }
    guard !done.isEmpty || !steps.items.isEmpty else { return false }
    // Compare late final against what already ran (and never resurrect steps retracted by an
    // earlier correction word in this same utterance).
    let retracted = turn?.retractedSteps ?? []
    let compareDone = done.isEmpty ? executed : done
    let outcome = SpokenSteps.compareLateFinal(
      turnWasClear: turn?.isClear == true, turnIsWhole: turn?.isWhole == true,
      done: compareDone, finalSteps: steps, finalText: words)
    let left: [SpokenStep]
    switch outcome {
    case .ignore:
      acceptUtterance(final.utteranceID)
      return suppressFinal()
    case .confirmConflict(let newText, let prompt):
      // Restore the removed turn so in-flight workers can still settle cleanly without losing it.
      if let turn, turns[final.utteranceID] == nil {
        turns[final.utteranceID] = turn
      }
      acceptUtterance(final.utteranceID)
      return suppressReview(words: newText, note: prompt)
    case .continueWith(let remainingSteps, _):
      left = remainingSteps.filter { step in !retracted.contains { $0.isSame(as: step) } }
    }
    let isNew = !left.isEmpty || steps.rest != nil
    if isNew, final.isUncertain {
      guard !done.isEmpty else { return false }
      return suppressReview(words: words, note: "Check what I heard before running.")
    }
    if let rest = steps.rest {
      // Without a head start this is an ordinary request, which is shown for a moment first.
      guard !done.isEmpty else { return false }
      if steps.isOpenEnded {
        pendingFinalTextDecision = .replace(Self.strippingLeadingContinuationConnectors(rest))
        return true
      }
      guard !Self.requiresVoiceReview(rest) else {
        return suppressReview(words: words, note: "Review the remaining words before running.")
      }
    }
    if !done.isEmpty || !left.isEmpty {
      acceptUtterance(final.utteranceID)
    }
    // A correction may have been held while it was said. Its final text settles it.
    if !left.isEmpty, pendingReview != nil { clearPendingReview() }
    if !left.isEmpty || steps.rest != nil {
      turns[final.utteranceID] = LiveTurn(
        scene: start, steps: turn?.steps ?? [], isClear: steps.rest == nil, isWhole: true)
      runSteps(left, of: final.utteranceID)
    }
    if steps.rest == nil {
      remember(steps.scene)
      forgetTurnWhenDone(final.utteranceID)
    } else {
      startTask(words, turn: final.utteranceID, isWhole: true)
    }
    return suppressFinal()
  }

  private func suppressFinal(_ message: String? = nil) -> Bool {
    pendingFinalTextDecision = .suppress(message: message)
    return true
  }

  private func suppressReview(words: String, note: String) -> Bool {
    pendingFinalTextDecision = .review(words: words, note: note)
    return true
  }

  private func forgetTurnWhenDone(_ id: UUID) {
    guard turns[id] != nil else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.awaitTurnIdle(id)
      self.closeUtterance(id)
    }
  }

  /// Hands the request to a task that knows what was done, once that is known (no polling).
  /// Checks `handoverGeneration` right before `begin()` so Stop invalidates delayed handovers.
  private func startTask(_ request: String, turn id: UUID, isWhole: Bool, isGuess: Bool = false) {
    acceptUtterance(id)
    let handover = UUID()
    let gen = handoverGeneration
    turns[id]?.handover = handover
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.awaitTurnIdle(id)
      guard self.handoverGeneration == gen,
        let turn = self.turns[id], turn.handover == handover
      else {
        // Stale or superseded handover returns without closing the newer owner's turn.
        return
      }
      // Retire the bar's turn so later live commands are never blocked. Keep the mic utterance
      // record open for `!isWhole` so Whisper's final text can reach `endEarlyPhrase` (instead of
      // being dropped as closed and forcing the agent to wait 60 s).
      self.turns[id]?.handover = nil
      self.turns[id] = nil
      self.resumeWaiters(for: id)
      if isWhole { self.closeUtterance(id) }
      guard self.followsSpeech else { return }
      let front = NSWorkspace.shared.frontmostApplication
      let isOwn = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
      guard isWhole || !self.waitsForFinalWords else { return }
      self.earlyIsGuess = isGuess && !isWhole
      defer { self.earlyIsGuess = false }
      let problem = self.begin(
        EarlyRequest(clauses: [request]), front: isOwn ? nil : front, done: turn.kept.map(\.done))
      if isWhole, problem == nil { return self.finishEarly(request) }
      if isWhole, let problem {
        self.text = request
        self.message = problem
      }
    }
  }

  /// Begins the task as soon as one clause of the request is certain. The task does what is easily
  /// undone and waits for the last word before it types, sends or answers anything.
  private func startEarlyIfClear(heard: String?) {
    guard !waitsForFinalWords, early == nil, startEarlyAgent != nil, let heard, savedRequest(heard) == nil,
      BackgroundTasks.goal(in: heard) == nil, let latest = utteranceClauses.last,
      !isTaskActive, !isPatient, acceptsVoiceSafeClauses, text.isEmpty, voiceDraftText == nil,
      !hasPendingVoiceTurnOrSpelling, pendingBusyInstructions.isEmpty,
      utteranceClauses.allSatisfy(Self.isCompleteExplicitlySafeClause),
      EarlyRequest.covers(heard, utteranceClauses)
    else { return }
    var done = handledSafeClauses.map(\.text)
    if let id = activePartialUtteranceID, let turn = turns[id] {
      // A task has to know what worked, and must not begin with what the bar does by itself.
      let rest = SpokenSteps(heard, names: spokenNames, scene: turn.scene).rest ?? ""
      guard !turn.isWorking, !turn.isClear,
        (" " + Self.normalizedVoiceWords(rest).joined(separator: " ") + " ")
          .contains(" " + Self.normalizedVoiceWords(latest).joined(separator: " ") + " "),
        SpokenSteps(latest, names: spokenNames, scene: turn.scene).rest != nil
      else { return }
      done = turn.kept.map(\.done)
    }
    // The bar does what it can by itself; a task is for the rest.
    guard !handledSafeClauses.contains(where: { $0.text == latest }),
      !VoiceStableClausePolicy.isLoneWordOrSpellingFragment(latest), route(latest) == .agent
    else { return }
    // Apply the exact same request/speaker gate as final speech before starting an early task.
    let earlyGate = decideUtterance(
      latest, utteranceID: activePartialUtteranceID, isKnownCommand: false,
      checkGrammarOnFirst: true)
    guard earlyGate == .accept else { return }
    let app = NSWorkspace.shared.frontmostApplication
    let front = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : app
    if begin(EarlyRequest(clauses: utteranceClauses), front: front, done: done) == nil {
      acceptUtterance(activePartialUtteranceID)
    }
  }

  /// Starts a task that goes on listening. Returns why it cannot.
  private func begin(_ request: EarlyRequest, front: NSRunningApplication?, done: [String]) -> String? {
    guard let startEarlyAgent else { return "Windwake is closing." }
    early = request
    earlyNotice = nil
    if let problem = startEarlyAgent(request.text, installedName(of: front), done) {
      // Whatever is missing is told after the last word, as for any other request.
      early = nil
      return problem
    }
    handledSafeClauses.removeAll()
    handledSafeClauseIDs.removeAll()
    lastRequest = request.text
    let started = ContinuousClock.now
    runStartedAt = started
    performance = PerformanceFeedback(
      routeLabel: agentOrigin().shortLabel
        ?? Self.routeLabel(for: .agent, origin: currentAgentOrigin),
      isActive: true, dispatchDelayMs: 0)
    message = workingMessage
    showWords(request.text)
    releaseKeyboard()
    updateMic()
    return nil
  }

  private func forgetEarly() {
    earlyGuess = nil
    early = nil
    earlyNotice = nil
    earlyFinal = nil
  }

  /// A phrase ended while its task was already at work.
  private func endEarlyPhrase(_ spoken: String) {
    guard var request = early else { return }
    let flags = earlyFinal
    earlyFinal = nil
    pauseStart()
    let names = reconcileVoiceNames(spoken)
    let whole = request.end(
      names.text, isUncertain: flags?.isUncertain == true || names.requiresReview)
    early = request
    clearActiveVoiceTurn()
    if flags?.isRetracted == true { return takeBackEarly() }
    var ending = EarlyRequest.ending(of: whole, isUncertain: request.isUncertain)
    if case .incomplete = names.status { ending = .unfinished }
    switch ending {
    case .takenBack: takeBackEarly()
    case .complete: finishEarly(whole, isCorrected: flags?.isCorrection == true)
    case .perhapsComplete:
      _ = hearMore?(whole, false, flags?.isCorrection == true)
      setVoiceDraft(whole)
      beginStart(
        after: .milliseconds(
          VoiceDispatchTiming.startDelayMs(
            routeDelayMs: 0, isComplete: false, isPatient: isPatient)))
    case .unfinished:
      setVoiceDraft(whole)
      earlyNotice = "Go on, I’m listening…"
      message = workingMessage
    case .review: reviewEarly()
    }
  }

  private func takeBackEarly() {
    stopActiveTask(reason: "Cancelled.")
    droppedUtteranceID = nil
    message = "Cancelled. Earlier actions may have completed."
  }

  /// The task keeps waiting until the user confirms or cancels what was heard (bounded timeout).
  private func reviewEarly() {
    guard let early else { return }
    holdForReview(early.text, note: "Check what I heard before running.")
    earlyNotice = "Check what I heard before running."
    message = workingMessage
  }

  private func finishEarly(_ request: String, isCorrected: Bool = false) {
    let taken = hearMore?(request, true, isCorrected) == true
    forgetEarly()
    clearVoiceDraft()
    text = ""
    lastRequest = request
    guard taken else {
      // The task ended meanwhile, so the request is like any other.
      text = request
      voiceDraftText = request
      beginStart(after: .zero)
      return
    }
    message = workingMessage
    updateMic()
  }

  private func installedName(of app: NSRunningApplication?) -> String? {
    guard let app else { return nil }
    return Desktop.apps.first {
      $0.value.caseInsensitiveCompare(app.bundleIdentifier ?? "") == .orderedSame
    }?.key
  }

  /// Clears provisional display after a finalized utterance and prepares safe-clause dedup for the
  /// final transcript that `MicListener` emits immediately after this callback.
  func applyFinalOutcome(_ outcome: SpeechFinalOutcome) {
    clearPartialTranscript()
    utteranceClauses.removeAll()
    if let dropped = droppedUtteranceID {
      droppedUtteranceID = nil
      if outcome.final.map({ $0.utteranceID == dropped }) ?? true {
        activePartialUtteranceID = nil
        pendingFinalTextDecision = .suppress(message: nil)
        return
      }
    }
    let turn = outcome.final.flatMap { settleTurn($0.utteranceID) }
    if early != nil {
      // `heard` gets the words with those of the phrases before, and decides on all of them.
      activePartialUtteranceID = nil
      pendingFinalTextDecision = nil
      if let final = outcome.final {
        earlyFinal = (
          final.isRetracted, earlyFinal?.isCorrection == true || final.isCorrection,
          earlyFinal?.isUncertain == true || final.isUncertain
        )
      }
      return
    }
    pendingFinalTextDecision = nil
    pendingFinalAllowsBareLocalContinuation = false
    let handled = handledSafeClauses
    let handledAny = !handled.isEmpty || !handledSafeClauseIDs.isEmpty
    handledSafeClauseIDs.removeAll()
    handledSafeClauses.removeAll()
    activePartialUtteranceID = nil
    lastEarlyLocalActionPlan = nil
    earlyDispatchedActionKeys.removeAll()
    guard let final = outcome.final else {
      if handledAny, message == "Running safe step…" {
        message = handled.contains(where: { $0.appendedToAgent }) ? workingMessage : "Opening…"
      }
      return
    }
    if finishLive(final, turn: turn) { return }
    pendingFinalEmittedClauseIDs = final.emittedClauseIDs
    if !handledAny {
      if final.isRetracted {
        pendingFinalTextDecision = .suppress(message: "Cancelled. What next?")
        return
      }
      if final.duplicateSuppressed, final.emittedClauseIDs.isEmpty,
        final.safety == .safe, !final.isCorrection, !final.isUncertain
      {
        pendingFinalTextDecision = .suppress(message: "That was already handled.")
        return
      }
      return
    }
    if final.isRetracted || final.isCorrection {
      // An appended directive can still be queued. Invalidate the plan before showing a revision.
      cancelPendingLocalActions()
      if isTaskActive && handled.contains(where: { $0.appendedToAgent }) {
        stopActiveTask(reason: "Voice instruction revised.")
      }
      pauseStart()
      if final.isRetracted {
        text = ""
        pendingFinalTextDecision = .suppress(message: "Cancelled. Earlier actions may have completed.")
      } else {
        pendingFinalTextDecision = .review(
          words: final.text,
          note: "Review the correction before running. Earlier actions may have completed.")
      }
      return
    }
    if final.isUncertain || final.safety != .safe {
      cancelPendingLocalActions()
      pauseStart()
      let draft = final.uncommittedTail.isEmpty ? final.text : final.uncommittedTail
      pendingFinalTextDecision = .review(words: draft, note: "Check what I heard before running.")
      return
    }
    guard
      let remaining = Self.remainingTextAfterHandledClauses(
        final.text, fallbackTail: final.uncommittedTail, handled: handled)
    else {
      cancelPendingLocalActions()
      pauseStart()
      pendingFinalTextDecision = .review(
        words: final.text,
        note: "Heard a revision. Check what I heard before running.")
      return
    }
    let tail = Self.strippingLeadingContinuationConnectors(remaining)
    if tail.isEmpty {
      pendingFinalTextDecision = .suppress(message: nil)
    } else if Self.requiresVoiceReview(tail) {
      cancelPendingLocalActions()
      pauseStart()
      pendingFinalTextDecision = .review(
        words: tail, note: "Review the remaining words before running.")
    } else if VoiceTail.isIndependent(tail) {
      pendingFinalTextDecision = .replace(tail)
    } else if !isTaskActive, !isConfirming, !isAsking, !isVisualConsentPending,
      handled.contains(where: { !$0.appendedToAgent }),
      voiceLocalActionPlan(for: tail, allowsBareContinuation: true) != nil
    {
      // A remaining local continuation ("Notes then Safari") after already-executed safe local
      // clauses keeps the local pathway and executes the tail immediately without duplicating it.
      pendingFinalAllowsBareLocalContinuation = true
      pendingFinalTextDecision = .replace(tail)
    } else if !isTaskActive, !isConfirming, !isAsking, !isVisualConsentPending {
      // Harmless, complete, safe remaining work runs without stopping at a dead-end prompt.
      pendingFinalTextDecision = .replace(tail)
    } else {
      pauseStart()
      pendingFinalTextDecision = .review(
        words: tail, note: "Review the remaining words before running.")
    }
  }

  private func markStableClauseSeen(_ id: UUID) -> Bool {
    guard !seenStableClauseIDs.contains(id) else { return false }
    seenStableClauseIDs.insert(id)
    seenStableClauseOrder.append(id)
    if seenStableClauseOrder.count > 512 {
      seenStableClauseIDs.remove(seenStableClauseOrder.removeFirst())
    }
    return true
  }

  private func rememberStableClause(_ clause: SpeechStableClause) {
    guard stableClauseTextByID[clause.id] == nil else { return }
    stableClauseTextByID[clause.id] = clause.text
    stableClauseIDOrder.append(clause.id)
    if stableClauseIDOrder.count > 64 {
      stableClauseTextByID.removeValue(forKey: stableClauseIDOrder.removeFirst())
    }
  }

  private func originClauseID(
    for finalText: String,
    emitted: [UUID],
    finalClauses: [SpeechStableClause]
  ) -> UUID? {
    let words = Self.normalizedVoiceWords(finalText)
    guard !words.isEmpty else { return nil }
    func matches(_ text: String) -> Bool {
      let clauseWords = Self.normalizedVoiceWords(text)
      guard !clauseWords.isEmpty, words.count >= clauseWords.count else { return false }
      return Array(words.prefix(clauseWords.count)) == clauseWords
    }
    for clause in finalClauses where matches(clause.text) {
      return clause.id
    }
    for id in emitted {
      if let text = stableClauseTextByID[id], matches(text) { return id }
    }
    for id in stableClauseIDOrder where emitted.contains(id) {
      if let text = stableClauseTextByID[id], matches(text) { return id }
    }
    return nil
  }

  private func claimSafeClauseExecution(_ id: UUID) -> Bool {
    guard !claimedSafeClauseIDs.contains(id) else { return false }
    claimedSafeClauseIDs.insert(id)
    claimedSafeClauseOrder.append(id)
    if claimedSafeClauseOrder.count > 512 {
      claimedSafeClauseIDs.remove(claimedSafeClauseOrder.removeFirst())
    }
    return true
  }

  private func claimEarlyDispatchedClause(_ id: UUID) -> Bool {
    guard !earlyDispatchedClauseIDs.contains(id) else { return false }
    earlyDispatchedClauseIDs.insert(id)
    earlyDispatchedClauseOrder.append(id)
    if earlyDispatchedClauseOrder.count > 512 {
      earlyDispatchedClauseIDs.remove(earlyDispatchedClauseOrder.removeFirst())
    }
    return true
  }

  private static let voiceBidiControls: Set<UInt32> = [
    0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
  ]

  private static func requiresVoiceReview(_ text: String) -> Bool {
    switch SpeechClauseSafetyClassifier.classify(text, isUncertain: false, isFinal: true) {
    case .risky, .uncertain, .incomplete: return true
    default: return false
    }
  }

  /// Complete, explicitly safe text with no control characters, stop command, approval phrase,
  /// or correction/retraction marker.
  private static func isCompleteExplicitlySafeClause(_ trimmed: String) -> Bool {
    guard !trimmed.isEmpty, trimmed.count <= 1000, !trimmed.contains(where: { $0.isNewline }),
      !BusyInstructionRouter.isStopPhrase(trimmed),
      !SpokenRequest.closesBar(trimmed),
      !BusyInstructionRouter.isApprovalPhrase(trimmed),
      !VoiceLocalActionPlanner.containsCorrectionOrRetractionMarker(trimmed),
      SpokenRequest.judge(trimmed) == .complete
    else { return false }
    for scalar in trimmed.unicodeScalars {
      if CharacterSet.controlCharacters.contains(scalar)
        || voiceBidiControls.contains(scalar.value)
      {
        return false
      }
    }
    guard case .safe = SpeechClauseSafetyClassifier.classify(
      trimmed, isUncertain: false, isFinal: false)
    else { return false }
    return true
  }

  private static func normalizedVoiceWords(_ text: String) -> [String] {
    VoiceTranscriptDedup.normalizedWords(text)
  }

  private static func dropLeadingVoiceWords(_ count: Int, from text: String) -> String {
    VoiceTranscriptDedup.droppingLeadingWords(count, from: text)
  }

  /// Removes clauses already handled from the final transcript so a later tail can route once.
  /// Returns nil when the final text no longer starts with the handled clause, which is safer to
  /// review than risk repeating a side effect.
  private static func stripHandledClausePrefix(
    _ text: String, handled: [HandledSafeClause]
  ) -> String? {
    VoiceTranscriptDedup.stripHandledClausePrefix(text, handled: handled.map(\.text))
  }

  /// Removes clauses already handled from the final transcript so a later tail can route once.
  /// Returns nil when a revised final cannot be aligned with what already ran (safer to review).
  private static func remainingTextAfterHandledClauses(
    _ text: String, fallbackTail: String, handled: [HandledSafeClause]
  ) -> String? {
    VoiceTranscriptDedup.remainingTextAfterHandledClauses(
      text, fallbackTail: fallbackTail, handled: handled.map(\.text))
  }

  private static func strippingLeadingContinuationConnectors(_ text: String) -> String {
    VoiceTranscriptDedup.strippingLeadingContinuationConnectors(text)
  }

  private static func earlyActionKey(for route: BarRoute) -> String {
    switch route {
    case .open(let app): "open:\(app.lowercased())"
    case .result(let answer): "result:\(answer.lowercased())"
    case .search(let query): "search:\(query.lowercased())"
    case .site(let site): "site:\(site.url.absoluteString.lowercased())"
    case .quick(let command): "quick:\(command.rawValue)"
    case .agent: "agent"
    }
  }

  /// Complete explicitly safe text that routes to a reversible local action (never `.agent`).
  /// Free-text `.search` routes wait for the authoritative final transcript instead of live clauses.
  private func earlyLocalActionRoute(for trimmed: String) -> BarRoute? {
    guard Self.isCompleteExplicitlySafeClause(trimmed) else { return nil }
    let routed = route(trimmed)
    switch routed {
    case .open, .result, .site: return routed
    case .search, .agent, .quick: return nil
    }
  }

  /// Production local-action plan for a spoken clause; never returns `.agent` routes.
  private func voiceLocalActionPlan(
    for raw: String,
    allowsBareContinuation: Bool = false
  ) -> VoiceLocalActionPlan? {
    VoiceLocalActionPlanner.plan(
      raw,
      allowsBareContinuation: allowsBareContinuation,
      isSafeComplete: { Self.isCompleteExplicitlySafeClause($0) },
      localKey: { candidate in
        guard let route = self.earlyLocalActionRoute(for: candidate) else { return nil }
        return Self.earlyActionKey(for: route)
      })
  }

  /// Early dispatch for stable, complete, explicitly safe reversible local actions, including
  /// ordered sequences such as "Open Calculator then Notes then Safari". Only intentional
  /// foreground input qualifies; the utterance, microphone, draft, and partial transcript stay
  /// untouched so remaining clauses and the final transcript still route once.
  @discardableResult
  func earlyDispatchSafeLocalAction(text raw: String, id: UUID) -> Bool {
    lastEarlyLocalActionPlan = nil
    // The final text brings these words again, and acts then.
    guard !waitsForFinalWords else { return false }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard acceptsVoiceSafeClauses, !isTaskActive, !isConfirming, !isAsking,
      !isVisualConsentPending, !hasQuestion
    else { return false }
    guard self.text.isEmpty || wasSpoken else { return false }
    guard claimEarlyDispatchedClause(id) else { return false }
    let allowsBareContinuation = !hasPendingVoiceTurnOrSpelling
      && !earlyDispatchedActionKeys.isEmpty
    guard let plan = voiceLocalActionPlan(
      for: trimmed, allowsBareContinuation: allowsBareContinuation), !plan.isEmpty
    else { return false }
    lastEarlyLocalActionPlan = plan
    for step in plan.steps {
      guard let route = earlyLocalActionRoute(for: step.actionText) else { continue }
      let key = Self.earlyActionKey(for: route)
      guard !earlyDispatchedActionKeys.contains(key) else { continue }
      earlyDispatchedActionKeys.insert(key)
      enqueueLocalAction(route: route, request: step.actionText)
    }
    if message.isEmpty || message == "Running safe step…" || message == "Done. What next?" {
      message = "Opening…"
    }
    return true
  }

  /// Serializes local actions so multi-clause or multi-step turns open apps in spoken order.
  private func enqueueLocalAction(route: BarRoute, request: String, step: UUID? = nil) {
    localActionQueue.append(QueuedLocalAction(route: route, request: request, step: step))
    startLocalActionWorkerIfNeeded()
  }

  private func startLocalActionWorkerIfNeeded() {
    guard localActionWorker == nil, !localActionQueue.isEmpty else { return }
    let generation = localActionGeneration
    localActionWorker = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self, self.localActionGeneration == generation,
          !self.localActionQueue.isEmpty
        else { break }
        let item = self.localActionQueue.removeFirst()
        await self.performQueuedLocalAction(item, generation: generation)
      }
      guard let self, self.localActionGeneration == generation else { return }
      self.localActionWorker = nil
      if !self.localActionQueue.isEmpty { self.startLocalActionWorkerIfNeeded() }
    }
  }

  private func cancelPendingLocalActions() {
    forgetPrediction()
    handoverGeneration &+= 1
    Desktop.cancelOpenCheck()
    for id in Array(turns.keys) {
      turns[id]!.handover = nil
      for index in turns[id]!.steps.indices where turns[id]!.steps[index].status == .waiting {
        turns[id]!.steps[index].status = .failed
      }
      resumeWaiters(for: id)
    }
    localActionGeneration &+= 1
    localActionQueue.removeAll()
    localActionWorker?.cancel()
    localActionWorker = nil
  }

  private func performQueuedLocalAction(_ item: QueuedLocalAction, generation: Int) async {
    guard localActionGeneration == generation else { return }
    lastLocalOutcomeOrigin = .localCommand
    let started = ContinuousClock.now
    let routeLabel = Self.routeLabel(for: item.route, origin: currentAgentOrigin)
    let perf = PerformanceFeedback(
      routeLabel: routeLabel,
      isPatient: false,
      isActive: true,
      sttMs: pendingSTTMs,
      dispatchDelayMs: 0
    )
    let perfID = perf.requestID
    performance = perf
    runStartedAt = started
    switch item.route {
    case .result(let answer):
      let elapsed = Self.elapsedMilliseconds(since: started)
      performance?.firstFeedbackMs = elapsed
      finalizePerformance(outcomeLabel: "done", active: false, requestID: perfID)
      onInstant?(item.request, answer)
      if isOpen {
        message = answer
        instantResult = answer
        isResultFolded = false
        foldWhenRead()
      }
    case .open, .search, .site, .quick:
      let openAppName: String? = {
        if case .open(let name) = item.route { return name }
        return nil
      }()
      message = openAppName.map { "Opening \($0)…" } ?? "Opening…"
      let frontApp = NSWorkspace.shared.frontmostApplication
      let front = frontApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        ? nil : frontApp
      let previousStatusHandler = Self.activeOpenStatus
      if let openAppName {
        Self.activeOpenStatus = { [weak self] status in
          guard let self, self.isOpen, !self.isTaskActive else { return }
          if !status.isEmpty { self.message = status }
          else if self.message == "Opening \(openAppName)…" { self.message = "" }
        }
      }
      do {
        try await perform(item.route, front)
        Self.activeOpenStatus = previousStatusHandler
        note(item.step, .done)
        guard localActionGeneration == generation else { return }
        let elapsed = Self.elapsedMilliseconds(since: started)
        if performance?.requestID == perfID {
          performance?.firstFeedbackMs = elapsed
          finalizePerformance(outcomeLabel: "done", active: false, requestID: perfID)
        }
        onInstant?(item.request, "Opened")
        // Non-blocking `.open` keeps "Opening X…" until `Desktop.openApp`'s `onStatus` confirms
        // frontmost (or fails); checks with stubbed `perform` report done right away.
        if isOpen, localActionQueue.isEmpty,
          openAppName == nil || isCheck || message == "Opening…"
        {
          if message == "Opening…" || message == openAppName.map({ "Opening \($0)…" }) {
            message = "Done. What next?"
          }
        }
      } catch {
        Self.activeOpenStatus = previousStatusHandler
        note(item.step, .failed)
        guard localActionGeneration == generation else { return }
        if performance?.requestID == perfID {
          finalizePerformance(outcomeLabel: "failed", active: false, requestID: perfID)
        }
        let safe = FailureDiagnostics.sanitize(error.localizedDescription)
        onInstant?(item.request, safe)
        if isOpen, message == "Opening…" || message == openAppName.map({ "Opening \($0)…" }) {
          message = safe
          hasFailedAtOnce = true
        }
      }
    case .agent:
      break
    }
  }

  /// Records measured speech-to-text latency for the upcoming or active request.
  func recordSpeechLatency(milliseconds: Int) {
    let clamped = max(0, milliseconds)
    pendingSTTMs = clamped
    onSpeechLatency?(clamped)
    if var perf = performance, perf.isActive {
      perf.sttMs = clamped
      performance = perf
    }
  }

  /// Updates live elapsed milliseconds on the active performance readout.
  func refreshPerformanceElapsed() {
    guard let started = runStartedAt, var perf = performance, perf.isActive else { return }
    perf.elapsedMs = Self.elapsedMilliseconds(since: started)
    perf.stepCount = task?.log.count ?? perf.stepCount
    perf.tokenCount = task?.tokens ?? perf.tokenCount
    performance = perf
  }

  /// Everything said since the request began, as text.
  func heard(
    _ rawSpoken: String,
    utterance: MicListener.Utterance? = nil,
    originClauseID initialOriginClauseID: UUID? = nil,
    isUncertain finalIsUncertain: Bool = false
  ) {
    let finalUtteranceID = utterance?.id
    if let finalUtteranceID {
      guard mic.utterance(id: finalUtteranceID)?.isClosed != true else {
        clearSearchingMessage(for: finalUtteranceID)
        return
      }
      mic.markPhraseHandled(id: finalUtteranceID)
    }
    clearSearchingMessage(for: finalUtteranceID)
    var originClauseID = initialOriginClauseID
    var spoken = rawSpoken
    if let decision = pendingFinalTextDecision {
      pendingFinalTextDecision = nil
      switch decision {
      case .review(let words, let note):
        clearActiveVoiceTurn()
        if let finalUtteranceID { mic.closeUtterance(finalUtteranceID) }
        holdForReview(
          words, note: note, loudnessDB: mic.utterance(id: finalUtteranceID)?.loudnessDB)
        return
      case .suppress(let notice):
        // Keep the turn alive while a scheduled handover owns it; `startTask` closes it when done.
        if let finalUtteranceID, turns[finalUtteranceID]?.handover == nil {
          closeUtterance(finalUtteranceID)
        }
        if let notice, !notice.isEmpty {
          message = notice
          if notice.hasPrefix("Cancelled") || notice.hasPrefix("Check what I heard")
            || notice.hasPrefix("Review") || notice.hasPrefix("Heard a revision")
          {
            clearActiveVoiceTurn()
          }
        } else if message == "Running safe step…" {
          message = workingMessage
        }
        return
      case .replace(let replacement):
        earlyActionNoticeToken = nil
        if replacement != spoken { originClauseID = nil }
        spoken = replacement
      }
    }
    let command = WakePhrase.command(in: spoken)
    let checkText = command ?? spoken
    // Stop always runs BEFORE review handling and takes back any early-started task.
    if pendingReview != nil, Self.isReviewCancellation(checkText) {
      cancelPendingReview()
      if let finalUtteranceID { closeUtterance(finalUtteranceID) }
      return
    }
    if pendingReview != nil, !isConfirming, !isAsking, !isVisualConsentPending {
      if Self.isReviewConfirmation(checkText) {
        // Confirming a held request with "yes"/"do it" requires the known loudness of THIS utterance.
        if decideUtterance(checkText, utteranceID: finalUtteranceID, isKnownCommand: false, isApprovalPhrase: true) == .accept {
          confirmPendingReview()
        } else if let finalUtteranceID {
          closeUtterance(finalUtteranceID)
        }
        return
      }
      // Unrelated quiet speech OR chatter must NOT clear a held request or its timer.
      let reviewCheckDB = mic.utterance(id: finalUtteranceID)?.loudnessDB ?? -90
      let isKnownFollowUp =
        route(checkText) != .agent
        || !SpokenSteps(checkText, names: spokenNames, scene: sceneNow).items.isEmpty
      let reviewGate = handsFree.decide(
        checkText, loudnessDB: reviewCheckDB, context: .followUp,
        language: mic.language, isKnownCommand: isKnownFollowUp)
      if reviewGate == .dropQuiet || reviewGate == .holdAsChatter {
        if let finalUtteranceID { closeUtterance(finalUtteranceID) }
        return
      }
      clearPendingReview()
    }
    clearPartialTranscript()
    onWords(spoken)
    if let recorder, recorder.isOn {
      // Whoever shows something may talk while they do. Only its end is meant for Windwake.
      clearActiveVoiceTurn()
      if SpokenRequest.isTakenBack(command ?? spoken) { return recorder.cancel() }
      if SpokenRequest.isDone(command ?? spoken) || SpokenRequest.isStopCommand(command ?? spoken) { recorder.finish() }
      return
    }
    if isTaskActive, let task, task.isShowing, SpokenRequest.isDone(command ?? spoken) {
      clearActiveVoiceTurn()
      return task.showNext()
    }
    if isOpen,
      SpokenRequest.closesBar(spoken, isAnswer: hasQuestion)
        || SpokenRequest.closesBar(command ?? "", isAnswer: hasQuestion)
    {
      let db = mic.utterance(id: finalUtteranceID)?.loudnessDB
      let quietClose = db.map { handsFree.isQuietComparedToSpeaker($0) } ?? false
      if !quietClose {
        if let finalUtteranceID { closeUtterance(finalUtteranceID) }
        return close()
      }
      if let finalUtteranceID { closeUtterance(finalUtteranceID) }
      return
    }
    if isTaskActive, task?.isForeign == true, !isConfirming, !isAsking, isListening || command != nil,
      SpokenRequest.judge(command ?? spoken) != .nothing
    {
      // The user goes before any program. "Stop" and "pause" are for the task itself.
      if case .local = VoiceDirectiveIntent.classify(command ?? spoken, isFinal: true) {} else {
        stopActiveTask(reason: "Stopped for a request of yours.")
      }
    }
    if early != nil {
      let ended = VoiceDirectiveIntent.classify(command ?? spoken, isFinal: true)
      if isTaskActive {
        if case .local(let control) = ended {
          _ = executeLocalVoiceControl(control, id: finalUtteranceID ?? UUID(), text: spoken)
          return
        }
        // Drop clearly quieter background chatter instead of appending it to the running early request.
        if !SpokenRequest.isStopCommand(command ?? spoken),
          let db = mic.utterance(id: finalUtteranceID)?.loudnessDB,
          handsFree.isQuietComparedToSpeaker(db)
        {
          if let finalUtteranceID { closeUtterance(finalUtteranceID) }
          return
        }
        return endEarlyPhrase(spoken)
      }
      forgetEarly()
    }
    if isTaskActive {
      let candidate = command ?? spoken
      let immediateIntent = VoiceDirectiveIntent.classify(candidate, isFinal: true)
      if case .local(.stop) = immediateIntent {
        let stopID: UUID
        if let pending = pendingVoiceTurnID ?? pendingSpellingTurnID {
          stopID = pending
        } else {
          stopID =
            originClauseID ?? finalUtteranceID ?? recentFinalTurnID(for: candidate) ?? UUID()
          rememberFinalTurnID(stopID, for: candidate)
        }
        let hadPending = !voiceTurnBuffer.isEmpty || pendingSpellingTurnText != nil
        clearVoiceDraft()
        _ = executeLocalVoiceControl(
          .stop, id: stopID, text: candidate, hadPendingTurn: hadPending)
        return
      }
      // Ordinary answers to a question the app asked come FIRST, even when spoken quietly.
      var routesLocalControl = false
      if case .local = immediateIntent { routesLocalControl = true }
      if isAnswering, !routesLocalControl, isAnswer(spoken) {
        clearActiveVoiceTurn()
        answerAgent?(spoken)
        return
      }
      // Drop clearly quieter background voices while a task runs (stop & question answers passed above).
      if !SpokenRequest.isStopCommand(candidate),
        let db = mic.utterance(id: finalUtteranceID)?.loudnessDB,
        handsFree.isQuietComparedToSpeaker(db)
      {
        if let finalUtteranceID { closeUtterance(finalUtteranceID) }
        return
      }
      processFinalSpoken(
        candidate,
        utteranceID: finalUtteranceID,
        originClauseID: originClauseID,
        isUncertain: finalIsUncertain,
        busy: true
      )
      return
    }
    var words = spoken
    if isOpen {
      guard isListening else { return }
      if let command { words = command }
    } else {
      guard listensForName, let command else { return }
      words = command
      wasSummoned = !command.isEmpty
      open()
      wasSummoned = false
    }
    guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    processFinalSpoken(
      words,
      utteranceID: finalUtteranceID,
      originClauseID: originClauseID,
      isUncertain: finalIsUncertain,
      busy: false
    )
  }

  private static let recentFinalIDWindowSeconds: Double = 12

  private static func normalizedFinalKey(_ text: String) -> String {
    normalizedVoiceWords(text).joined(separator: " ")
  }

  private func recentFinalTurnID(for text: String) -> UUID? {
    let key = Self.normalizedFinalKey(text)
    guard !key.isEmpty, let entry = recentFinalTurnIDs[key] else { return nil }
    let elapsed = (ContinuousClock.now - entry.at) / .seconds(1)
    guard elapsed >= 0, elapsed <= Self.recentFinalIDWindowSeconds else { return nil }
    return entry.id
  }

  private func rememberFinalTurnID(_ id: UUID, for text: String) {
    let key = Self.normalizedFinalKey(text)
    guard !key.isEmpty else { return }
    recentFinalTurnIDs[key] = (id: id, at: ContinuousClock.now)
    if let index = recentFinalTurnOrder.firstIndex(of: key) {
      recentFinalTurnOrder.remove(at: index)
    }
    recentFinalTurnOrder.append(key)
    while recentFinalTurnOrder.count > 64 {
      let removed = recentFinalTurnOrder.removeFirst()
      recentFinalTurnIDs.removeValue(forKey: removed)
    }
  }

  private func reconcileVoiceNames(_ rawText: String) -> SpokenNameOutcome {
    spokenNameReconciler.reset()
    return spokenNameReconciler.ingest(rawText)
  }

  private func executeLocalVoiceControl(
    _ command: VoiceLocalCommand,
    id: UUID,
    text: String,
    hadPendingTurn: Bool = false
  ) -> Bool {
    guard !executedLocalVoiceIDs.contains(id) else { return true }
    switch command {
    case .stop:
      cancelPendingLocalActions()
      if isTaskActive {
        clearVoiceDraft()
        stopActiveTask(reason: "Stopped by voice.")
      } else {
        clearActiveVoiceTurn()
        let notice =
          hadPendingTurn && SpokenRequest.isTakenBack(text)
          ? "Cancelled. What next?"
          : "Nothing is running. Press Esc or Dismiss to hide the bar."
        drop(notice)
      }
    case .dismiss:
      cancelPendingLocalActions()
      clearVoiceDraft()
      dismiss()
    case .pause, .resume:
      guard isTaskActive else {
        message = "Nothing is running."
        rememberExecutedLocalVoice(id)
        return true
      }
      let hook = command == .pause ? pauseAgent : resumeAgent
      let failure: String?
      if let hook {
        failure = hook(id)
      } else if let steerAgentWithSource {
        failure = steerAgentWithSource(command.rawValue, id, .voice)
      } else if let safeClauseHandler {
        failure = safeClauseHandler(command.rawValue, id)
          ? nil : "Local voice control is unavailable."
      } else {
        failure = "Local voice control is unavailable."
      }
      if let failure {
        message = FailureDiagnostics.sanitize(failure, maxLength: 180)
        return false
      }
      clearVoiceDraft()
      message = command == .pause ? "Paused." : "Resumed."
    }
    rememberExecutedLocalVoice(id)
    return true
  }

  private func rememberExecutedLocalVoice(_ id: UUID) {
    guard executedLocalVoiceIDs.insert(id).inserted else { return }
    executedLocalVoiceOrder.append(id)
    if executedLocalVoiceOrder.count > 256 {
      executedLocalVoiceIDs.remove(executedLocalVoiceOrder.removeFirst())
    }
  }

  private func processFinalSpoken(
    _ rawText: String,
    utteranceID: UUID?,
    originClauseID: UUID?,
    isUncertain: Bool,
    busy: Bool
  ) {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      if !busy { heardNothing() }
      return
    }
    if !busy {
      pauseStart()
      wasSpoken = false
    }

    // A standalone exact local command or take-back interrupts any pending draft/turn immediately.
    let directIntent = VoiceDirectiveIntent.classify(trimmed, isFinal: true)
    var directCommand: VoiceLocalCommand?
    if case .local(let command) = directIntent {
      directCommand = command
    } else if SpokenRequest.isTakenBack(trimmed) {
      directCommand = .stop
    }
    if let command = directCommand {
      let hadPending =
        !voiceTurnBuffer.isEmpty || pendingSpellingTurnText != nil || voiceDraftText != nil
      let localID: UUID
      if let pending = pendingVoiceTurnID ?? pendingSpellingTurnID {
        localID = pending
      } else {
        localID =
          originClauseID ?? utteranceID ?? recentFinalTurnID(for: trimmed) ?? UUID()
        rememberFinalTurnID(localID, for: trimmed)
      }
      clearActiveVoiceTurn()
      _ = executeLocalVoiceControl(
        command, id: localID, text: trimmed, hadPendingTurn: hadPending)
      return
    }

    // "Don't send that" is reviewed before it is used. The task must not go on and send it meanwhile.
    let isHeldForReview = busy && VoiceDirectiveIntent.forbids(trimmed) && pauseForReview()
    defer {
      if isHeldForReview, task?.isPaused == true, let draft = voiceDraftText {
        holdForReview(draft, note: "Paused. Check what I heard before running.")
      }
    }

    let hadActiveBefore = !voiceTurnBuffer.isEmpty || pendingSpellingTurnText != nil
    var ingestText = trimmed
    var ingestUncertain = isUncertain
    let turnID: UUID
    if let pending = pendingSpellingTurnID ?? pendingVoiceTurnID {
      turnID = pending
    } else {
      turnID = originClauseID ?? utteranceID ?? recentFinalTurnID(for: trimmed) ?? UUID()
      rememberFinalTurnID(turnID, for: trimmed)
      pendingVoiceTurnID = turnID
    }

    if let pendingRaw = pendingSpellingTurnText {
      let combined = VoiceSpellingFragmentMerge.merge(previous: pendingRaw, next: trimmed)
      let nameCheck = reconcileVoiceNames(combined)
      if case .incomplete = nameCheck.status {
        let promptDecision = VoiceDirectiveIntent.resolve(
          nameCheck.text,
          id: turnID,
          source: .voice,
          pathway: .finalTranscript,
          host: voiceDirectiveHostState
        )
        if case .hold(let reason) = promptDecision.intent,
          reason == .confirmationPending || reason == .questionPending
            || reason == .visualConsentPending
        {
          pendingSpellingTurnText = nil
          pendingSpellingTurnID = nil
          pendingSpellingIsUncertain = false
          pendingVoiceTurnID = nil
          clearVoiceDraft()
          message = reason.message
          return
        }
        pendingSpellingTurnText = combined
        pendingSpellingTurnID = turnID
        pendingSpellingIsUncertain = pendingSpellingIsUncertain || isUncertain
        pendingVoiceTurnID = nil
        setVoiceDraft(nameCheck.text)
        message = VoiceDirectiveHoldReason.incomplete.message
        return
      }
      ingestText = combined
      ingestUncertain = pendingSpellingIsUncertain || isUncertain
      pendingSpellingTurnText = nil
      pendingSpellingTurnID = nil
      pendingSpellingIsUncertain = false
      pendingVoiceTurnID = turnID
      voiceTurnBuffer = VoiceTurnBuffer()
    }

    let outcome = voiceTurnBuffer.ingestFinal(
      ingestText, isUncertain: ingestUncertain, busy: busy)

    switch outcome.action {
    case .none:
      pendingVoiceTurnID = nil
      if outcome.duplicateSuppressed {
        if !busy, isOpen { message = "That was already handled." }
      } else if !busy {
        heardNothing()
      }
    case .stopped:
      pendingVoiceTurnID = nil
      clearVoiceDraft()
      _ = executeLocalVoiceControl(
        .stop, id: turnID, text: trimmed, hadPendingTurn: hadActiveBefore)
    case .wait:
      guard let turn = outcome.turn else { return }
      let nameOutcome = reconcileVoiceNames(turn.text)
      let decision = VoiceDirectiveIntent.resolve(
        nameOutcome.text,
        id: turnID,
        source: .voice,
        pathway: .finalTranscript,
        host: voiceDirectiveHostState
      )
      switch decision.intent {
      case .local(let command):
        clearActiveVoiceTurn()
        _ = executeLocalVoiceControl(
          command, id: decision.id, text: nameOutcome.text, hadPendingTurn: true)
      case .blocked(let reason):
        clearActiveVoiceTurn()
        message = reason.message
      case .hold(let reason):
        let promptPending =
          reason == .confirmationPending || reason == .questionPending
          || reason == .visualConsentPending
        if promptPending {
          clearActiveVoiceTurn()
          setVoiceDraft(nameOutcome.text)
          message = reason.message
        } else {
          setVoiceDraft(nameOutcome.text)
          if outcome.requiresReview || nameOutcome.requiresReview {
            holdForReview(nameOutcome.text, note: "Check what I heard before running.")
          } else {
            message = reason.message
          }
        }
      case .appendClause, .correction:
        if outcome.requiresReview || nameOutcome.requiresReview {
          holdForReview(nameOutcome.text, note: "Check what I heard before running.")
        } else {
          setVoiceDraft(nameOutcome.text)
          message = "Go on, I’m listening…"
        }
      }
    case .dispatch, .review:
      let rawTurn = outcome.turn?.text ?? ingestText
      let nameOutcome = reconcileVoiceNames(rawTurn)
      if case .incomplete = nameOutcome.status {
        let promptDecision = VoiceDirectiveIntent.resolve(
          nameOutcome.text,
          id: turnID,
          source: .voice,
          pathway: .finalTranscript,
          host: voiceDirectiveHostState
        )
        if case .hold(let reason) = promptDecision.intent,
          reason == .confirmationPending || reason == .questionPending
            || reason == .visualConsentPending
        {
          pendingVoiceTurnID = nil
          pendingSpellingTurnID = nil
          pendingSpellingTurnText = nil
          pendingSpellingIsUncertain = false
          clearVoiceDraft()
          message = reason.message
          return
        }
        let spellingUncertain: Bool
        if case .uncertain = outcome.safety {
          spellingUncertain = true
        } else {
          spellingUncertain = false
        }
        pendingSpellingTurnText = rawTurn
        pendingSpellingTurnID = turnID
        pendingSpellingIsUncertain = ingestUncertain || spellingUncertain
        pendingVoiceTurnID = nil
        setVoiceDraft(nameOutcome.text)
        message = VoiceDirectiveHoldReason.incomplete.message
        return
      }
      let resolved = nameOutcome.text
      let reviewRequired =
        outcome.action == .review || outcome.requiresReview || nameOutcome.requiresReview
      let decision = VoiceDirectiveIntent.resolve(
        resolved,
        id: turnID,
        source: .voice,
        pathway: .finalTranscript,
        host: voiceDirectiveHostState
      )
      pendingVoiceTurnID = nil
      pendingSpellingTurnID = nil
      pendingSpellingTurnText = nil
      pendingSpellingIsUncertain = false

      switch decision.intent {
      case .local(let command):
        let hadPending = hadActiveBefore || voiceDraftText != nil
        clearVoiceDraft()
        _ = executeLocalVoiceControl(
          command, id: decision.id, text: resolved, hadPendingTurn: hadPending)
      case .blocked(let reason):
        clearVoiceDraft()
        message = reason.message
        if !busy { mic.forget() }
      case .hold(let reason):
        let promptPending =
          reason == .confirmationPending || reason == .questionPending
          || reason == .visualConsentPending
        if reason == .empty {
          clearVoiceDraft()
          message = reason.message
        } else if promptPending {
          clearVoiceDraft()
          message = reason.message
        } else {
          if reviewRequired {
            holdForReview(nameOutcome.text, note: "Check what I heard before running.")
          } else {
            setVoiceDraft(nameOutcome.text)
            message = reason.message
          }
        }
      case .appendClause, .correction:
        if !busy {
          let isKnown =
            route(resolved) != .agent
            || !SpokenSteps(resolved, names: spokenNames, scene: sceneNow).items.isEmpty
          let gate = decideUtterance(
            resolved, utteranceID: utteranceID, isKnownCommand: isKnown)
          if gate == .dropQuiet {
            if let utteranceID { closeUtterance(utteranceID) }
            return
          }
          if gate == .holdAsChatter {
            holdForReview(
              resolved, note: "Not sure you meant me.", isChatter: true,
              loudnessDB: mic.utterance(id: utteranceID)?.loudnessDB)
            return
          }
          if reviewRequired {
            holdForReview(
              nameOutcome.text, note: "Check what I heard before running.",
              loudnessDB: mic.utterance(id: utteranceID)?.loudnessDB)
            return
          }
          if !SpokenRequest.isStopCommand(resolved), !SpokenRequest.closesBar(resolved) {
            acceptUtterance(utteranceID)
          }
          routeIdleFinalSpeech(
            resolved,
            id: decision.id,
            isContinuation: outcome.fragmentCount > 1 || voiceDraftText != nil
          )
          return
        }
        if reviewRequired {
          holdForReview(nameOutcome.text, note: "Check what I heard before running.")
          return
        }
        let disposition = submitBusyInstruction(
          resolved, source: .voice, id: decision.id)
        switch disposition {
        case .steered, .queued, .stopRequested:
          clearVoiceDraft()
        case .approvalBlocked(let reason):
          if Self.isHeldOrBlockedVoiceMessage(reason) {
            setVoiceDraft(resolved)
          }
        case .queueFull, .ignoredEmpty:
          break
        }
      }
    }
  }

  private func routeIdleFinalSpeech(
    _ resolved: String,
    id: UUID,
    isContinuation: Bool
  ) {
    let allowBareContinuation = pendingFinalAllowsBareLocalContinuation
    pendingFinalAllowsBareLocalContinuation = false
    var words = resolved
    pauseStart()
    if !isContinuation, let last = opened, last.at.duration(to: .now) < .seconds(8),
      let whole = SpokenRequest.joined(words, to: last.request)
    {
      words = whole
    }
    let hadRequest = !text.isEmpty && voiceDraftText == nil
    if hadRequest, SpokenRequest.isTakenBack(words) {
      clearVoiceDraft()
      return drop("Cancelled. What next?")
    }
    var state = SpokenRequest.judge(words)
    guard state != .nothing else {
      clearVoiceDraft()
      return heardNothing()
    }
    switch intake.receive(words, id: id, isFinal: true, busy: false) {
    case .stop:
      clearVoiceDraft()
      drop("Nothing is running. Press Esc or Dismiss to hide the bar.")
    case .blocked(let reason):
      clearVoiceDraft()
      message = reason
      mic.forget()
    case .preview, .draft:
      if screenOrder(for: words) == nil && Self.requiresVoiceReview(words) {
        // Risky/uncertain final speech is reviewed with "Do it" / "Cancel" and never auto-started.
        holdForReview(words, note: "Check what I heard before running.")
        return
      }
      // Complete safe local turns (including multi-action sequences) start immediately with no
      // countdown friction and never reach the AI/agent or screen-capture path.
      if state == .complete,
        let plan = voiceLocalActionPlan(
          for: words, allowsBareContinuation: allowBareContinuation), !plan.isEmpty,
        VoiceCountdownPolicy.shouldBypassCountdown(
          isComplete: state == .complete, isSafeLocalTurn: true, isPatient: isPatient)
      {
        executeFinalLocalPlan(plan, request: words)
        if let remainder = plan.remainingText,
          !Self.strippingLeadingContinuationConnectors(remainder).isEmpty
        {
          // Preserve the remaining intent and route it with the normal countdown path.
          words = Self.strippingLeadingContinuationConnectors(remainder)
          state = SpokenRequest.judge(words)
          if state == .nothing {
            clearVoiceDraft()
            return heardNothing()
          }
          if Self.requiresVoiceReview(words) {
            holdForReview(words, note: "Check what I heard before running.")
            return
          }
        } else {
          lastRequest = words
          text = ""
          voiceDraftText = nil
          opened = (words, .now)
          message = "Opening…"
          Task { @MainActor [weak self] in
            guard let self else { return }
            self.listenAgain()
          }
          return
        }
      }
      text = words
      voiceDraftText = words
      message = state == .unfinished ? "Go on, I’m listening…" : ""
      if state != .unfinished {
        let routeMs = Self.durationMilliseconds(
          screenOrder(for: words) != nil
            ? (isPatient ? .milliseconds(1300) : .zero)
            : EarlyRequest.delay(of: route(words), for: words, isPatient: isPatient))
        let delayMs = VoiceDispatchTiming.startDelayMs(
          routeDelayMs: routeMs,
          isComplete: state == .complete,
          isPatient: isPatient
        )
        // The wait is there for going on speaking, so the time Whisper took already counts.
        let sinceSpeech = mic.phraseEndedAt.map { Self.elapsedMilliseconds(since: $0) } ?? 0
        beginStart(after: .milliseconds(max(0, delayMs - max(0, sinceSpeech))))
      }
    case .ignore:
      break
    }
  }

  private func executeFinalLocalPlan(_ plan: VoiceLocalActionPlan, request: String) {
    lastLocalOutcomeOrigin = .localCommand
    lastRequest = request
    for step in plan.steps {
      guard let route = earlyLocalActionRoute(for: step.actionText) else { continue }
      enqueueLocalAction(route: route, request: step.actionText)
    }
    if message.isEmpty || message == "Running safe step…" || message == "Done. What next?" {
      message = "Opening…"
    }
  }

  /// Routes a typed or spoken instruction submitted while a task is running so nothing is dropped.
  @discardableResult
  func submitBusyInstruction(
    _ raw: String,
    source: PendingBusyInstruction.Source = .typed,
    id: UUID? = nil
  ) -> BusyInstructionDisposition {
    let disposition = BusyInstructionRouter.route(
      raw,
      source: source,
      isConfirming: isConfirming,
      canSteer: canSteer,
      currentQueueCount: pendingBusyInstructions.count,
      id: id ?? UUID()
    )
    switch disposition {
    case .ignoredEmpty:
      return .ignoredEmpty
    case .stopRequested:
      stopActiveTask(reason: source == .voice ? "Stopped by voice." : "Stopped by user.")
      return .stopRequested
    case .approvalBlocked(let reason):
      busyNotice = reason
      message = reason
      return .approvalBlocked(reason)
    case .steered(let item):
      let steer: (() -> String?)?
      if let steerAgentWithSource {
        steer = { steerAgentWithSource(item.text, item.id, source) }
      } else if let steerAgent {
        steer = { steerAgent(item.text) }
      } else {
        steer = nil
      }
      guard let steer else {
        return queueBusyInstruction(item, notice: "Live redirect unavailable — saved below: “\(item.previewText)”")
      }
      if let error = steer() {
        let safe = FailureDiagnostics.sanitize(error, maxLength: 180)
        if source == .voice, Self.isHeldOrBlockedVoiceMessage(safe) {
          busyNotice = safe
          message = safe
          return .approvalBlocked(safe)
        }
        var failed = item
        failed.status = .redirectFailed(safe)
        failed.reason = "Could not redirect live — kept here so nothing is lost."
        guard appendPendingInstruction(failed) else {
          let reason = "Couldn’t redirect live: \(FailureDiagnostics.sanitize(error, maxLength: 120)). Queue full (\(BusyInstructionRouter.maxQueued))."
          busyNotice = reason
          message = reason
          return .queueFull(reason)
        }
        busyNotice = "Couldn’t redirect live: \(FailureDiagnostics.sanitize(error, maxLength: 120)). Saved below."
        message = busyNotice
        return .queued(failed)
      }
      activeRedirect = item
      busyNotice = "Redirecting: “\(item.previewText)”"
      message = busyNotice
      if let snapshot = agentSessionSnapshot?(), snapshot.hasAppliedDirective(item.id) {
        markRedirectApplied(id: item.id)
      }
      return .steered(item)
    case .queued(let item):
      let notice = item.status == .awaitingConfirmation
        ? "Saved while approval is pending: “\(item.previewText)”"
        : "Saved while task runs: “\(item.previewText)”"
      return queueBusyInstruction(item, notice: notice)
    case .queueFull(let reason):
      busyNotice = reason
      message = reason
      return .queueFull(reason)
    }
  }

  private static func isHeldOrBlockedVoiceMessage(_ message: String) -> Bool {
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if trimmed == VoiceDirectiveBlockReason.approval.message
      || trimmed == VoiceDirectiveBlockReason.unsafeInput.message
    {
      return true
    }
    return [
      "Didn’t catch a request. Still listening.",
      "Still listening — finish the instruction.",
      "Use Allow once or Don’t allow above. Voice cannot replace a pending approval.",
      "Answer the question above; voice will not replace a pending question.",
      "Visual sharing needs an explicit choice above. Voice cannot approve or bypass it.",
    ].contains(trimmed)
  }

  private func queueBusyInstruction(
    _ item: PendingBusyInstruction,
    notice: String
  ) -> BusyInstructionDisposition {
    guard appendPendingInstruction(item) else {
      let reason = "Queue full (\(BusyInstructionRouter.maxQueued)). Stop & run, edit, or discard a queued instruction first."
      busyNotice = reason
      message = reason
      return .queueFull(reason)
    }
    busyNotice = notice
    message = notice
    return .queued(item)
  }

  @discardableResult
  private func appendPendingInstruction(_ item: PendingBusyInstruction) -> Bool {
    guard pendingBusyInstructions.count < BusyInstructionRouter.maxQueued else { return false }
    pendingBusyInstructions.append(item)
    return true
  }

  /// Applies session snapshot updates so accepted redirects leave the pending state once drained.
  func observeAgentSession(_ snapshot: AgentSessionSnapshot) {
    let wasPaused = observedSessionSnapshot?.isPaused == true
    if observedSessionSnapshot != snapshot {
      observedSessionSnapshot = snapshot
    }
    let nextNote = snapshot.phase.isActive ? (task?.statusNote ?? "") : ""
    if statusNote != nextNote {
      statusNote = nextNote
      if isTaskActive { message = workingMessage }
    }
    if snapshot.isPaused, !wasPaused, task?.userHasControl == true {
      message = "You have control. Press Resume or say “continue”."
      // The task waits for the user now, so the bar must be there to go on from.
      if isDismissedWhileActive {
        isOpen = true
        isDismissedWhileActive = false
        show(takesKeyboard: false)
      }
    } else if wasPaused, !snapshot.isPaused, isTaskActive {
      message = workingMessage
    }
    guard let redirect = activeRedirect, redirect.status == .sendingRedirect,
      snapshot.hasAppliedDirective(redirect.id)
    else { return }
    markRedirectApplied(id: redirect.id)
  }

  func markRedirectApplied(id: UUID) {
    guard activeRedirect?.id == id else { return }
    activeRedirect = nil
    busyNotice = "Redirect applied."
    message = busyNotice
  }

  func markRedirectFailed(id: UUID, reason: String) {
    guard var current = activeRedirect, current.id == id else { return }
    let safe = FailureDiagnostics.sanitize(reason, maxLength: 180)
    current.status = .redirectFailed(safe)
    current.reason = "Redirect failed — kept here so nothing is lost."
    activeRedirect = nil
    if appendPendingInstruction(current) {
      busyNotice = "Redirect failed: \(safe). Saved below."
    } else {
      busyNotice = "Redirect failed: \(safe). Queue full (\(BusyInstructionRouter.maxQueued))."
    }
    message = busyNotice
  }

  /// Runs a saved queued instruction; if a task is still active, stops it first only after explicit click.
  func runPendingInstruction(id: UUID) {
    guard let index = pendingBusyInstructions.firstIndex(where: { $0.id == id }) else { return }
    let item = pendingBusyInstructions[index]
    if isTaskActive {
      stopActiveTask(reason: "Stopped to run queued instruction.")
      if isTaskActive {
        busyNotice = "Stopping current task… click Run now once it stops."
        message = busyNotice
        return
      }
    }
    pendingBusyInstructions.remove(at: index)
    busyNotice = ""
    if !isOpen { open(docked: isHomeShown && NSApp.isActive && AppDelegate.window?.isKeyWindow == true, listens: false) }
    typed(item.text)
    submit()
  }

  func editPendingInstruction(id: UUID) {
    guard let index = pendingBusyInstructions.firstIndex(where: { $0.id == id }) else { return }
    let item = pendingBusyInstructions.remove(at: index)
    if pendingBusyInstructions.isEmpty { busyNotice = "" }
    if !isOpen { open(docked: isHomeShown && NSApp.isActive && AppDelegate.window?.isKeyWindow == true, listens: false) }
    typed(item.text)
  }

  func discardPendingInstruction(id: UUID) {
    let previousNotice = busyNotice
    pendingBusyInstructions.removeAll { $0.id == id }
    if pendingBusyInstructions.isEmpty {
      busyNotice = ""
      if isTaskActive, message == previousNotice || message.isEmpty { message = workingMessage }
    }
  }

  /// "Yes", "the second one" or "Notes" answer a question, whatever they would be as a request.
  private func isAnswer(_ text: String) -> Bool {
    let sounds: Set<String> = ["um", "uh", "hmm", "hm", "mm", "ah", "oh", "er", "erm"]
    let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    return !words.isEmpty && !words.allSatisfy(sounds.contains)
  }

  private func pauseStart() {
    countdown?.cancel()
    countdown = nil
    isStarting = false
    lastStartDelayMs = nil
    earlyActionNoticeToken = nil
  }

  /// Commits a pending spoken countdown immediately without waiting out the grace timer.
  func runNow() {
    guard isStarting else { return }
    wasSpoken = true
    submit()
  }

  private func beginStart(after delay: Duration) {
    let delayMs = Self.durationMilliseconds(delay)
    startDelay = delay
    lastStartDelayMs = delayMs
    isStarting = true
    countdown = Task { [weak self] in
      if delay > .zero {
        try? await Task.sleep(for: delay)
      } else {
        await Task.yield()
      }
      let waitStarted = ContinuousClock.now
      while let self, !Task.isCancelled, self.mic.isSpeaking || self.mic.isTranscribing {
        let elapsedMs = Self.elapsedMilliseconds(since: waitStarted)
        guard VoiceCountdownPolicy.shouldKeepWaitingForSpeech(elapsedMs: elapsedMs) else {
          break
        }
        try? await Task.sleep(
          for: .milliseconds(VoiceCountdownPolicy.activeSpeechPollMs))
      }
      guard !Task.isCancelled else { return }
      self?.wasSpoken = true
      self?.submit()
    }
  }

  private var taskBannerKind: TaskBannerKind {
    guard showsTask, let task else { return .none }
    switch TaskPhase.from(
      loop: task, origin: currentAgentOrigin, sessionSnapshot: observedSessionSnapshot)
    {
    case .idle, .startingMic, .listening, .typing, .transcribing: return .none
    case .preparing, .authorizing, .awaitingProvider, .acting, .paused: return .working
    case .needsApproval: return .confirming
    case .needsInput: return .asking
    case .completed: return .completed
    case .cancelled: return .cancelled
    case .failed(let reason, let origin):
      let category = FailureDiagnostics.classify(reason: reason, origin: origin).category
      return .failed(category)
    }
  }

  var hintResolution: QuickBarHintResolution {
    QuickBarHintResolver.resolve(
      QuickBarHintInput(
        message: message,
        isStarting: isStarting,
        isTranscribing: mic.isTranscribing,
        isSpeaking: mic.isSpeaking,
        isActivelyListening: isActivelyListening,
        isStartingAudio: isStartingMicrophone,
        hasText: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        taskKind: taskBannerKind,
        speechSummary: speechStatusSummary,
        micStatus: currentMicPermission,
        voiceUnavailableNotice: voiceUnavailableNotice,
        messageNeedsAISettings: messageNeedsAISettings,
        isPatient: isPatient,
        startDelayMs: lastStartDelayMs,
        canSteer: canSteer,
        isRedirecting: activeRedirect != nil,
        pendingBusyCount: pendingBusyInstructions.count
      )
    )
  }

  /// Honest status line under the request input.
  var hint: String { hintResolution.text }

  // MARK: Typing and starting

  /// Typing takes over from the microphone and from a request about to start.
  func typed(_ value: String) {
    guard value != text else { return }
    clearPendingReview()
    text = value
    onWords(value)
    message = isTaskActive ? workingMessage : ""
    voiceUnavailableNotice = false
    lastUnavailableMessage = ""
    messageNeedsAISettings = false
    partialTranscript = nil
    resetVoiceUtteranceTracking()
    wasSpoken = false
    opened = nil
    pauseStart()
    if !value.isEmpty { if isListening { endListening() } } else { listenAgain() }
  }

  func submit() {
    // The user goes before any program.
    if isTaskActive, task?.isForeign == true, !text.isEmpty { stopActiveTask(reason: "Stopped for a request of yours.") }
    let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // While a task works, words are for the task.
    let request = isTaskActive ? said : savedRequest(said) ?? said
    let isSpokenRequest = VoiceSubmissionOrigin.isSpoken(
      wasSpoken: wasSpoken, voiceDraftText: voiceDraftText)
    let recordedDelayMs = isSpokenRequest ? lastStartDelayMs : 0
    let recordedSTTMs = isSpokenRequest ? pendingSTTMs : nil
    pauseStart()
    clearPendingReview()
    guard !request.isEmpty, isOpen else { return }
    guard request.count <= 1000 else {
      message = "Please use fewer than 1,000 characters."
      return
    }
    if early == nil, runsBeside(request) {
      text = ""
      voiceDraftText = nil
      wasSpoken = false
      listenAgain()
      return
    }
    if early != nil || !isTaskActive { isSpokenTask = early != nil || isSpokenRequest }
    if early != nil, isTaskActive { return finishEarly(request) }
    if isTaskActive {
      let disposition = submitBusyInstruction(
        request, source: isSpokenRequest ? .voice : .typed)
      switch disposition {
      case .steered, .queued, .stopRequested:
        text = ""
        voiceDraftText = nil
      case .approvalBlocked, .queueFull, .ignoredEmpty:
        break
      }
      wasSpoken = false
      return
    }
    voiceUnavailableNotice = false
    lastUnavailableMessage = ""
    messageNeedsAISettings = false
    busyNotice = ""
    partialTranscript = nil
    pendingSTTMs = nil
    instantResult = nil
    hasFailedAtOnce = false
    isResultFolded = true
    lastRequest = request
    if isSpokenRequest { showWords(request) }
    let app = NSWorkspace.shared.frontmostApplication
    let front = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : app
    let route = isTaught(request) ? .agent : route(request)
    task?.resetClock()
    task?.markLastWordHeard()
    if !isTaught(request), let order = screenOrder(for: request) {
      runScreenOrder(
        order,
        request: request,
        isSpokenRequest: isSpokenRequest,
        recordedSTTMs: recordedSTTMs,
        recordedDelayMs: recordedDelayMs ?? 0)
      return
    }
    if case .agent = route, !isTaught(request), runPlainSteps(of: request) { return }
    let routeLabel = Self.routeLabel(for: route, origin: currentAgentOrigin)
    let started = ContinuousClock.now
    runStartedAt = started
    performance = PerformanceFeedback(
      routeLabel: routeLabel,
      isPatient: isPatient && isSpokenRequest,
      isActive: true,
      sttMs: recordedSTTMs,
      dispatchDelayMs: recordedDelayMs
    )
    opened = nil
    switch route {
    case .result(let answer):
      lastLocalOutcomeOrigin = .localCommand
      let elapsed = Self.elapsedMilliseconds(since: started)
      let perfID = performance?.requestID
      performance?.firstFeedbackMs = elapsed
      finalizePerformance(outcomeLabel: "done", active: false, requestID: perfID)
      onInstant?(request, answer)
      message = answer
      instantResult = answer
      isResultFolded = false
      text = ""
      listenAgain()
      foldWhenRead()
    case .open, .search, .site, .quick:
      lastLocalOutcomeOrigin = .localCommand
      if case .quick = route {} else if isSpokenRequest { opened = (request, .now) }
      text = ""
      message = "Opening…"
      releaseKeyboard()
      listenAgain()
      let perfID = performance?.requestID
      Task {
        do {
          try await perform(route, front)
          let elapsed = Self.elapsedMilliseconds(since: started)
          if performance?.requestID == perfID { performance?.firstFeedbackMs = elapsed }
          finalizePerformance(outcomeLabel: "done", active: false, requestID: perfID)
          var said = "Opened"
          if case .quick(let command) = route { said = command.title }
          if message == "Opening…" { message = said == "Opened" ? "Done. What next?" : said }
          onInstant?(request, said)
        } catch {
          finalizePerformance(outcomeLabel: "failed", active: false, requestID: perfID)
          let safe = FailureDiagnostics.sanitize(error.localizedDescription)
          onInstant?(request, safe)
          message = safe
          hasFailedAtOnce = true
        }
      }
    case .agent:
      let name = installedName(of: front)
      if let problem = startAgent?(request, name) {
        if problem.lowercased().contains("running") {
          // Race with an active task starting: keep the instruction instead of dropping it.
          let disposition = submitBusyInstruction(
            request, source: isSpokenRequest ? .voice : .typed)
          if case .queued = disposition {
            text = ""
            voiceDraftText = nil
          }
          return
        }
        finalizePerformance(outcomeLabel: "failed", active: false)
        let diag = FailureDiagnostics.classify(reason: problem, origin: .unknown)
        message = diag.safeSummary
        messageNeedsAISettings = diag.primaryActions.contains(.openAISettings)
        mic.forget()
      } else {
        if let short = agentOrigin().shortLabel {
          performance?.routeLabel = short
        }
        text = ""
        message = workingMessage
        releaseKeyboard()
        listenAgain()
      }
    }
  }

  private func recordFirstFeedbackIfNeeded() {
    guard let started = runStartedAt, var perf = performance, perf.firstFeedbackMs == nil else { return }
    perf.firstFeedbackMs = Self.elapsedMilliseconds(since: started)
    perf.stepCount = task?.log.count ?? perf.stepCount
    perf.tokenCount = task?.tokens ?? perf.tokenCount
    performance = perf
  }

  private func finalizePerformance(
    outcomeLabel: String,
    active: Bool,
    requestID: UUID? = nil
  ) {
    guard var perf = performance else { return }
    if let requestID, perf.requestID != requestID { return }
    guard perf.isActive || active else { return }
    if let started = runStartedAt {
      perf.elapsedMs = Self.elapsedMilliseconds(since: started)
    }
    if let task, task.state != .idle, task.goal == lastRequest, !lastRequest.isEmpty {
      if task.thinkTime > 0 { perf.modelWaitSeconds = task.thinkTime }
      if task.actTime > 0 { perf.actionSeconds = task.actTime }
      perf.stepCount = task.log.count
      perf.tokenCount = task.tokens
    }
    if let short = currentAgentOrigin.shortLabel, perf.routeLabel == "AI task" {
      perf.routeLabel = short
    }
    perf.outcomeLabel = outcomeLabel
    perf.isActive = active
    performance = perf
    if !active {
      runStartedAt = nil
      onPerformance?(perf)
    }
  }

  private static func routeLabel(for route: BarRoute, origin: TaskOrigin) -> String {
    switch route {
    case .result, .open, .quick: "Local"
    case .search: "Web search"
    case .site: "Site"
    case .agent: origin.shortLabel ?? "AI task"
    }
  }

  private static func durationMilliseconds(_ duration: Duration) -> Int {
    let seconds = duration / .seconds(1)
    return max(0, Int((seconds * 1000.0).rounded()))
  }

  private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
    durationMilliseconds(ContinuousClock.now - start)
  }

  private func route(_ request: String) -> BarRoute {
    if localPredictionEnabled, let ready = localPredictor.route(of: request, apps: Desktop.apps, sites: sites) {
      return ready
    }
    return BarRoute.route(request, installedApps: Array(Desktop.apps.keys), sites: sites())
  }

  @ObservationIgnored private var lastScreenOrderCache: (
    request: String, hasUndo: Bool, hasDrawing: Bool, numbers: Int, appCount: Int, order: ScreenOrder?
  )?
  @ObservationIgnored private var screenOrderRequestID: UInt64 = 0

  private func screenOrder(for request: String) -> ScreenOrder? {
    let hasUndo = WindowArranger.shared.hasUndo
    let hasDrawing = !Sketch.shared.isEmpty
    let numbers = ScreenNumbers.shared.count
    let appCount = Desktop.apps.count
    if let cached = lastScreenOrderCache,
      cached.request == request,
      cached.hasUndo == hasUndo,
      cached.hasDrawing == hasDrawing,
      cached.numbers == numbers,
      cached.appCount == appCount
    {
      return cached.order
    }
    let installed = Array(Desktop.apps.keys)
    let order = ScreenOrder.parse(
      request,
      hasUndo: hasUndo,
      hasDrawing: hasDrawing,
      numbers: numbers
    ) { raw in
      AppNames.openTarget(raw, installedApps: installed)
    }
    lastScreenOrderCache = (request, hasUndo, hasDrawing, numbers, appCount, order)
    return order
  }

  private func runScreenOrder(
    _ order: ScreenOrder,
    request: String,
    isSpokenRequest: Bool,
    recordedSTTMs: Int?,
    recordedDelayMs: Int
  ) {
    screenOrderRequestID &+= 1
    let orderID = screenOrderRequestID
    lastLocalOutcomeOrigin = .localCommand
    let started = ContinuousClock.now
    runStartedAt = started
    let perf = PerformanceFeedback(
      routeLabel: "Local",
      isPatient: isPatient && isSpokenRequest,
      isActive: true,
      sttMs: recordedSTTMs,
      dispatchDelayMs: recordedDelayMs
    )
    let perfID = perf.requestID
    performance = perf
    opened = nil
    text = ""
    let working: String = switch order {
    case .arrange: "Arranging windows…"
    case .undoArrange: "Restoring windows…"
    case .clearDrawing: "Clearing drawing…"
    case .undoDrawing: "Undoing drawing…"
    case .number(.show): "Numbering…"
    case .number(.hide): "Hiding numbers…"
    case .number: "Clicking…"
    case .fact: ""
    }
    message = working
    releaseKeyboard()
    listenAgain()
    Task { @MainActor in
      let result: ScreenToolResult = switch order {
      case .arrange(let arrangement):
        await WindowArranger.shared.arrange(arrangement)
      case .undoArrange:
        await WindowArranger.shared.restore()
      case .clearDrawing:
        {
          let cleared = Sketch.shared.clear()
          return ScreenToolResult(
            isDone: cleared,
            text: cleared ? "Cleared the drawing." : "There is no drawing to clear.")
        }()
      case .undoDrawing:
        {
          let undone = Sketch.shared.undo()
          return ScreenToolResult(
            isDone: undone,
            text: undone ? "Undid the last drawing." : "There is no drawing to undo.")
        }()
      case .number(.show): await ScreenNumbers.shared.show()
      case .number(.hide):
        {
          ScreenNumbers.shared.hide()
          return ScreenToolResult(isDone: true, text: "Numbers are gone.")
        }()
      case .number(.click(let number)): await ScreenNumbers.shared.click(number, opens: false)
      case .number(.open(let number)): await ScreenNumbers.shared.click(number, opens: true)
      case .fact(let order): MyFacts.shared.follow(order)
      }
      self.onInstant?(request, result.text)
      // Only the latest order may change what the bar says now.
      guard self.screenOrderRequestID == orderID else { return }
      let elapsed = Self.elapsedMilliseconds(since: started)
      if self.performance?.requestID == perfID { self.performance?.firstFeedbackMs = elapsed }
      self.finalizePerformance(
        outcomeLabel: result.isDone ? "done" : "failed", active: false, requestID: perfID)
      if self.message == working { self.message = result.text }
      if !result.isDone { self.hasFailedAtOnce = true }
    }
  }

  @ObservationIgnored private static var activeOpenStatus: (@MainActor (String) -> Void)?

  private static func run(_ route: BarRoute, _ front: NSRunningApplication?) async throws {
    switch route {
    case .open(let name):
      _ = try await Desktop.openApp(name, onStatus: activeOpenStatus)
      AgentPointer.shared.show(name, doing: "Open \(name)")
    case .search(let query):
      let url = try WebSearch.url(for: query)
      let inFront = front.flatMap {
        ScreenReader.isBrowser($0.bundleIdentifier) ? $0.bundleURL : nil
      }
      guard let browser = inFront ?? NSWorkspace.shared.urlForApplication(toOpen: url) else {
        throw Problem("No browser is available.")
      }
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      let opened = try await NSWorkspace.shared.open(
        [url], withApplicationAt: browser, configuration: config)
      DesktopWorld.bringForward(opened)
      AgentPointer.shared.show(opened, doing: "Search for \(query)", atAddress: true)
    case .site(let site):
      let known = site.browser.flatMap {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
      }
      guard let browser = known ?? NSWorkspace.shared.urlForApplication(toOpen: site.url) else {
        throw Problem("No browser is available.")
      }
      if let appName = site.browser.flatMap({ bundle in
        Desktop.apps.first { $0.value.caseInsensitiveCompare(bundle) == .orderedSame }?.key
      }) {
        await Desktop.awaitOpen(of: appName)
      }
      guard !Task.isCancelled else { throw CancellationError() }
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      let opened = try await NSWorkspace.shared.open(
        [site.url], withApplicationAt: browser, configuration: config)
      DesktopWorld.bringForward(opened)
      AgentPointer.shared.show(opened, doing: site.title, atAddress: true)
    case .quick(let command): try await DesktopWorld.press(command, in: front)
    case .agent, .result: break
    }
  }
}

/// A borderless panel that takes the keyboard without taking the front from the user's app.
final class KeyPanel: NSPanel {
  var onCancel: (() -> Void)?
  /// ⌘W. Without it the panel stays, because something still waits for the user there.
  var onClose: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) { onCancel?() }
}

extension AgentLoop.State {
  /// Goes on by itself, without a question for the user.
  var isAtWork: Bool { self == .thinking || self == .acting }
}

/// Interim transcript draft displayed separately from committed typed text.
struct PartialTranscriptStrip: View {
  let partial: PartialTranscriptState

  private var badgeColor: Color {
    switch partial.safety {
    case .partialOnly: Look.quiet
    case .safeClause: Look.moss
    case .finalTranscript: Look.falls
    case .blockedApproval: Look.amber
    }
  }

  var body: some View {
    HStack(spacing: 8) {
      Text(partial.displayBadge)
        .font(Look.ours(10, .semibold))
        .foregroundStyle(badgeColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(badgeColor.opacity(0.12), in: Capsule())
      Text(partial.text)
        .font(Look.yours(12.5, .regular))
        .italic()
        .foregroundStyle(Look.quiet)
        .lineLimit(1)
        .truncationMode(.head)
      Spacer(minLength: 0)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(partial.displayBadge): \(partial.text)")
  }
}

/// Visible queue/redirect status for instructions submitted while a task is running.
struct PendingBusyInstructionsStrip: View {
  let bar: QuickBar

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let redirect = bar.activeRedirect {
        row(redirect, isRedirect: true)
      }
      ForEach(bar.pendingBusyInstructions) { item in
        row(item, isRedirect: false)
      }
    }
  }

  private func row(_ item: PendingBusyInstruction, isRedirect: Bool) -> some View {
    let badgeColor: Color = {
      switch item.status {
      case .sendingRedirect, .redirectApplied: Look.falls
      case .redirectFailed: Look.danger
      case .awaitingConfirmation: Look.amber
      case .queued: Look.amber
      }
    }()
    return HStack(spacing: 8) {
      Image(systemName: item.source == .voice ? "waveform" : "text.cursor")
        .font(Look.ours(10, .semibold))
        .foregroundStyle(badgeColor)
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          Text(item.statusBadge)
            .font(Look.ours(10, .semibold))
            .foregroundStyle(badgeColor)
          Text(item.previewText)
            .font(Look.ours(12, .medium))
            .foregroundStyle(Look.ink)
            .lineLimit(1)
        }
        if !item.reason.isEmpty {
          Text(item.reason)
            .font(Look.ours(10.5))
            .foregroundStyle(Look.quiet)
            .lineLimit(1)
        }
      }
      Spacer(minLength: 6)
      if !isRedirect {
        Button(bar.isTaskActive ? "Stop & run" : "Run now") {
          bar.runPendingInstruction(id: item.id)
        }
        .buttonStyle(WordButton(isMain: !bar.isTaskActive))
        Button("Edit") { bar.editPendingInstruction(id: item.id) }
          .buttonStyle(.plain)
          .font(Look.ours(11, .medium))
          .foregroundStyle(Look.falls)
        Button { bar.discardPendingInstruction(id: item.id) } label: {
          Image(systemName: "xmark")
            .font(Look.ours(9.5, .bold))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Look.quiet)
        .accessibilityLabel("Discard queued instruction")
        .help("Discard queued instruction")
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(Look.fill.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(badgeColor.opacity(0.24), lineWidth: 0.75)
    }
  }
}
