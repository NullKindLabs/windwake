@preconcurrency import AVFoundation
import Foundation
import NaturalLanguage
import Observation
import OpenfallCore

/// Microphone to phrases. Audio stays in memory until a phrase ends; the phrase is written to a
/// private (0700 dir / 0600 file) temporary WAV for the local transcriber and deleted on every exit
/// path.
///
/// While speech continues the segmenter emits bounded rolling windows. Those windows are decoded
/// incrementally (at most one partial decode in flight, newest pending window wins), fed to
/// `SpeechIncrementalTracker`, and exposed through `partialDisplay` plus the callback hooks below.
/// Stable clauses are only ever *suggestions*: callers must check `isSafeToAct` and the safety
/// classification before acting.
@MainActor @Observable final class MicListener {
  private(set) var isOn = false
  /// True only while `AVAudioEngine` is genuinely running and receiving microphone samples.
  private(set) var isCapturing = false
  /// True while awaiting microphone authorization or starting `AVAudioEngine`.
  private(set) var isStartingAudio = false
  private(set) var isSpeaking = false
  private(set) var level: Float = 0
  private(set) var isTranscribing = false
  private(set) var lastProblem: String?

  /// Latest bounded live partial transcript for observation-driven UI. Display only; never act on it.
  private(set) var partialDisplay: SpeechPartialDisplay?
  /// Latest stable clause (mid-speech or finalized) for observation-driven UI.
  private(set) var lastStableClause: SpeechStableClause?
  /// True while a bounded rolling partial is being decoded locally.
  private(set) var isPartialTranscribing = false

  /// Optional explicit model override; when nil, uses `speech.selectedModelID`.
  @ObservationIgnored var selectedModelID: String?
  @ObservationIgnored var language = "auto"
  @ObservationIgnored var onText: ((String) -> Void)?
  @ObservationIgnored var onTranscript: ((SpeechTranscript) -> Void)?
  @ObservationIgnored var onProblem: ((String) -> Void)?
  /// Something was heard, but no words.
  @ObservationIgnored var onNothing: (() -> Void)?
  /// A phrase ended without a final text of its own. Nothing may wait for one.
  @ObservationIgnored var onOver: ((UUID) -> Void)?
  /// Display-only bounded partial updates. Never execute commands from this callback.
  @ObservationIgnored var onPartialDisplay: ((SpeechPartialDisplay) -> Void)?
  /// Ordering-safe partial outcome (display + any stable clauses). Mirrors `QuickBar.applyPartialOutcome`.
  @ObservationIgnored var onPartialOutcome: ((SpeechPartialOutcome) -> Void)?
  /// Stable clauses detected mid-speech or while finalizing. Check `isSafeToAct` and `safety`.
  @ObservationIgnored var onStableClause: ((SpeechStableClause) -> Void)?
  /// Final utterance outcome with safety classification and partial/final dedup metadata.
  @ObservationIgnored var onFinalOutcome: ((SpeechFinalOutcome) -> Void)?
  /// Convenience view of `SpeechFinalOutcome.final` when non-nil.
  @ObservationIgnored var onFinalUpdate: ((SpeechFinalUpdate) -> Void)?
  /// Called when the provisional partial display is cleared, or started over for a new utterance.
  @ObservationIgnored var onPartialDisplayCleared: ((UUID?) -> Void)?
  /// Single record per spoken utterance from `.started` through close.
  struct Utterance {
    let id: UUID
    /// Estimated loudness (dBFS) of this phrase; nil until known (never borrowed from another phrase).
    var loudnessDB: Float?
    /// Total seconds clearly above the room floor (evidence of real speech even without live words).
    var voicedSeconds: Double = 0
    /// Loudness above the room floor (dB) at phrase end.
    var loudnessAboveRoomDB: Float = 0
    /// Live recognizer language code captured when the phrase started (e.g. `"en"`).
    var liveLanguageCode: String?
    /// Whisper language hint resolved once for this utterance.
    var resolvedLanguageHint: String?
    var liveText = ""
    var hadLiveWords = false
    /// Lowest per-word confidence across all live words, or nil if any word lacked confidence.
    var liveMinConfidence: Double?
    var finalText: String?
    var isUncertain = false
    /// True when the phrase only crossed the sensitive stop threshold (never sent to Whisper).
    var startedSensitively = false
    /// True once a live stop command acted for this utterance (executes at most once).
    var stopExecuted = false
    /// True once accepted into speaker loudness learning.
    var loudnessLearned = false
    /// True once somebody further away is heard in this phrase. `liveText` then stays as it was.
    var hasBackgroundVoice = false
    /// True once closed (turn, watchdog entry, and joined audio released).
    var isClosed = false

    /// It sounded like a person, even if no word was recognized. Key clicks do not.
    var soundsSpoken: Bool { voicedSeconds >= 0.40 && loudnessAboveRoomDB >= 12 }
  }
  /// Stop/cancel detected directly from the live recognizer (fires once per utterance ID, at any
  /// loudness, even while a task runs or on a sensitive-only burst).
  @ObservationIgnored var onLiveStop: ((UUID, String) -> Void)?
  /// Atomic delivery of each final outcome alongside its authoritative utterance record and text.
  @ObservationIgnored var onFinalDelivery: ((SpeechFinalOutcome, Utterance, String) -> Void)?
  /// Decides whether an earlier queued phrase A should be accepted into the joined context when B
  /// is already waiting, so accepted A commits audio+text together while rejected A leaves nothing.
  @ObservationIgnored var decideQueuedJoin: ((Utterance, String) -> Bool)?
  /// True for a whole plain command such as "open Notes". It runs at once, whatever is said next.
  @ObservationIgnored var standsAlone: ((String) -> Bool)?
  /// Called as soon as a phrase ends so the UI can show visible status immediately.
  @ObservationIgnored var onPhraseEnded: ((UUID) -> Void)?
  /// A phrase ended and nothing (text, action, or status) followed within 2 s.
  @ObservationIgnored var onPhraseStalled: ((UUID) -> Void)?
  /// Audio started arriving again after a silence stall notice.
  @ObservationIgnored var onAudioRecovered: (() -> Void)?
  /// What was said so far, for steps that need no model. Told again when the speaker goes quiet.
  @ObservationIgnored var onLive: ((LiveHearing) -> Void)?
  struct LiveHearing {
    let utteranceID: UUID
    let text: String
    /// How long the speaker has been quiet, once all their words are in `text`; zero until then.
    let quietSeconds: Double
    /// How long no new word came although the microphone went on. In a loud room it never gets
    /// quiet, but the words still show that the speaker has stopped.
    var steadySeconds = 0.0
    /// Seconds since someone as loud as this phrase's speaker was heard (ignores typing/fan).
    var speakerQuietSeconds = 0.0
    /// True while someone as loud as the speaker is still speaking.
    var soundsLikeSpeaker = false
    /// True when the recognizer reported high confidence for every word so far.
    var isConfident = false
    /// Estimated loudness of THIS phrase (dBFS), or nil if unknown.
    var loudnessDB: Float?
    /// The phrase is over.
    let isLast: Bool
  }
  /// Streams words from macOS while the bar listens. The slower Whisper partials are only used where
  /// that is not possible.
  @ObservationIgnored let live = LiveWords()
  @ObservationIgnored var usesLiveWords = false {
    didSet {
      guard usesLiveWords != oldValue else { return }
      if usesLiveWords { if isOn { live.warm() } } else { live.rest() }
    }
  }
  /// The quiet after which an app or page may open, and after which a search is taken as complete.
  /// Both are shorter than the pause that ends a phrase.
  static let settleSeconds = 0.3
  static let sureSeconds = 0.5
  /// A whole, unambiguous app name runs after words stay unchanged for ~150 ms AND speaker is
  /// quiet for ~200 ms (or words stay unchanged for ~700 ms).
  static let certainSteadySeconds = 0.15
  static let speakerQuietForCertainSeconds = 0.20
  static let certainFallbackSteadySeconds = 0.70
  /// Provisional exact stop/cancel waits until words stay unchanged for 250 ms and speaker is quiet.
  static let pendingLiveStopSteadySeconds = 0.25
  /// Minimum per-word confidence required to send free text (e.g. search words) from live words.
  static let minLiveFreeTextConfidence = 0.85
  /// The same without new words, where the room is never quiet. Words come up to half a second late.
  static let steadySeconds = 0.35
  static let steadyLongSeconds = 0.8
  /// Watchdog deadlines while the microphone is on.
  static let audioStallSeconds = 1.5
  static let wordsAreLateSeconds = 0.8
  static let nextPieceSeconds = 0.15
  static let longestWaitForMoreSeconds = 8.0
  static let phraseStallSeconds = 2.0
  /// More sensitive stop-word detection while a task is working.
  @ObservationIgnored var isSensitiveStopMode = false {
    didSet {
      segmenter.isSensitiveStopMode = isSensitiveStopMode
      if !isSensitiveStopMode, let pending = pendingLiveStop,
        SpeechSegmenter.isLoneStopLookalike(pending.text)
      {
        pendingLiveStop = nil
      }
    }
  }
  /// True while the app is waiting for a spoken answer to a question (disables lone stop lookalikes).
  @ObservationIgnored var isAskingQuestion = false
  @ObservationIgnored private var steady = SteadyWords()
  @ObservationIgnored private var steadyStage = 0
  @ObservationIgnored private var speakerQuietNotified = false
  /// What the room sounded like last time, so that the next recording does not take it for speech.
  @ObservationIgnored private var room: Float?
  @ObservationIgnored private var utterances: [UUID: Utterance] = [:]
  @ObservationIgnored private var utteranceOrder: [UUID] = []
  /// Pending join candidate awaiting acceptance so rejected phrases never pollute `joinedAudio`.
  @ObservationIgnored private var pendingJoin: (
    id: UUID, audio: [Float], reconciliation: SpeechTranscriptReconciliation.JoinedTranscript
  )?
  @ObservationIgnored private var watchdog: Task<Void, Never>?
  @ObservationIgnored private var lastSampleAt: ContinuousClock.Instant?
  @ObservationIgnored private var hasReopenedForSilence = false
  @ObservationIgnored private var audioStallReported = false
  @ObservationIgnored private var outstandingPhrases: [(id: UUID, endedAt: ContinuousClock.Instant, stalled: Bool)] = []
  @ObservationIgnored private var liveFed = 0
  @ObservationIgnored private var liveGivenUp: UUID?
  @ObservationIgnored private var liveRevision = 0
  @ObservationIgnored private var liveUpdate: LiveWords.Update?
  @ObservationIgnored private var pendingLiveStop: (id: UUID, text: String)?
  /// Utterance that ended just before the current one, so its late `isLast` live update can pass.
  @ObservationIgnored private var previousEndedUtteranceID: UUID?
  @ObservationIgnored private var liveQuietStage = 0
  /// Off while only waiting for the name, where each phrase stands alone.
  @ObservationIgnored var joinsPhrases = false
  /// Fast quiet threshold that ends a phrase (short stop commands end here). Ongoing speech holds
  /// to `max(pause, naturalPause)` so a natural 350 ms pause does not fragment a spoken task.
  @ObservationIgnored var pause = 0.8 {
    didSet {
      segmenter.pause = pause
      reconfigureSegmenterTimings()
    }
  }
  /// Patient-mode timing profile. When `pauseProfile` is nil, uses `.patient` for patient mode
  /// and `.balanced` otherwise. `pause` remains the explicit end-of-phrase silence threshold.
  @ObservationIgnored var isPatient = false {
    didSet { reconfigureSegmenterTimings() }
  }
  /// Optional explicit custom pause profile; overrides `isPatient` profile selection.
  @ObservationIgnored var pauseProfile: SpeechPauseProfile? {
    didSet { reconfigureSegmenterTimings() }
  }
  /// Enables bounded rolling partial audio snapshots while speech continues. Enabled by default
  /// here; `SpeechSegmenter` itself still defaults partials off for source compatibility.
  @ObservationIgnored var partialConfig = SpeechPartialConfig() {
    didSet { reconfigureSegmenterTimings() }
  }
  /// Natural end-of-phrase hold for ongoing speech when `pause` is shorter (fast mode). Keeps
  /// ordinary 350 ms pauses inside one spoken task; patient mode's longer `pause` still wins.
  @ObservationIgnored var naturalPause = SpeechSegmenter.defaultNaturalPause {
    didSet { reconfigureSegmenterTimings() }
  }
  /// Short utterances up to this duration still end at the fast `pause` threshold so commands
  /// such as "stop" remain immediate; longer stop/close phrases are finalized via partial text.
  @ObservationIgnored var fastStopMaxSpeechSeconds = SpeechSegmenter.defaultFastStopMaxSpeechSeconds {
    didSet { reconfigureSegmenterTimings() }
  }
  /// Output bounds and agreement thresholds for stable clause detection.
  @ObservationIgnored var incrementalConfig = SpeechIncrementalConfig()
  /// Timeout for each bounded partial decode. Final transcription uses the existing 180 s timeout.
  @ObservationIgnored var partialTimeout: Duration = .seconds(20)

  @ObservationIgnored private let speech: LocalSpeechService
  @ObservationIgnored private let injectedTranscriber: (any SpeechTranscribing)?
  @ObservationIgnored private let injectedPartialTranscriber: (any SpeechTranscribing)?

  /// Narrow read-only speech readiness snapshot so callers never need access to `speech`.
  var speechReadinessSnapshot: SpeechReadinessSnapshot {
    .from(speech.readiness, selectedModelName: speech.selectedModel?.displayName)
  }

  /// Narrow read-only speech refresh flag so callers never need access to `speech`.
  var isSpeechRefreshing: Bool {
    speech.isRefreshing
  }

  /// Bounded rolling audio and reconciled text for joined multi-phrase transcription.
  @ObservationIgnored private var joinedAudio = SpeechJoinedAudioBuffer()
  /// Once a clause ran, never include its audio in another joined transcription.
  @ObservationIgnored var hasCommittedClause: ((UUID) -> Bool)?
  @ObservationIgnored private var waiting: [PendingPhrase] = []
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var transcriptionTask: Task<Void, Never>?
  @ObservationIgnored private var transcriptionToken = UUID()
  @ObservationIgnored private var engine: AVAudioEngine?
  @ObservationIgnored private var pump: Task<Void, Never>?
  @ObservationIgnored private var segmenter = SpeechSegmenter()
  @ObservationIgnored private var session = 0
  @ObservationIgnored private var changes: (any NSObjectProtocol)?

  // Incremental speech state.
  @ObservationIgnored private var liveTracker = SpeechIncrementalTracker()
  @ObservationIgnored private var liveUtteranceID: UUID?
  @ObservationIgnored private var pendingPartial: SpeechPartialAudio?
  @ObservationIgnored private var latestPartialRevision = 0
  @ObservationIgnored private var latestPartialUtteranceID: UUID?
  @ObservationIgnored private var partialWorkerTask: Task<Void, Never>?
  @ObservationIgnored private var partialWorkerToken: UUID?
  @ObservationIgnored private var partialEpoch = 0
  @ObservationIgnored private var partialTasksToDrain: [Task<Void, Never>] = []
  @ObservationIgnored private var transcriptionTasksToDrain: [Task<Void, Never>] = []
  @ObservationIgnored private var finalPipelineActive = false

  /// The final pass, begun while the user is quiet but may still go on. It is used only when nothing
  /// but silence followed, so it saves time and never changes a word.
  private struct EarlyFinal {
    let utteranceID: UUID
    let audio: [Float]
    let quiet: Double
    /// `SpeechSegmenter.pausesEnded` then: anything heard since makes this text old.
    let pausesEnded: Int
    let speakerDB: Float?
    let language: String?
    let modelID: String?
    let task: Task<PhraseOutcome, Never>
    /// How much of the phrase is in `audio`. What came after it is looked at once, up to `seenCount`.
    var phraseCount = 0
    var seenCount = 0
    /// The loudest sound since that still counts as quiet.
    var loudestQuiet: Float = -90
    /// Its phrase is over, so nothing said from now on can make it old.
    var hasEnded = false
  }
  @ObservationIgnored private var earlyFinal: EarlyFinal?
  /// The words of a phrase at a pause that may end it. The final text may still differ.
  @ObservationIgnored var onEarlyText: ((UUID, String) -> Void)?
  /// In-flight early transcription task, awaited before any new transcription starts so two calls
  /// to `speech.transcribe` never collide with `SpeechError.busy`.
  @ObservationIgnored private var inFlightEarlyTask: Task<PhraseOutcome, Never>?
  /// Someone spoke since the last early pass began, so another one can be worth it.
  @ObservationIgnored private var mayFinishEarly = true
  /// A pass that became old without the speaker going on, as by a last "t", is begun again once.
  @ObservationIgnored private var hasRetriedEarly = false
  /// The user went on after an early pass of this phrase, so the next pause gets no head start.
  @ObservationIgnored private var hasGoneOn = false
  /// How long somebody spoke before the pause. In the pause the room itself may count as a voice.
  @ObservationIgnored private var voicedBeforePause = 0.0
  static let earlyFinalSeconds = 0.2
  /// The quiet that is enough when the live words are sure, complete and all there.
  static let promptEarlyFinalSeconds = 0.12
  /// The quiet without live words, where only the sound tells that somebody spoke. It is shorter
  /// than the pause that asks for a partial; a patient phrase has time for the partial first.
  static let wordlessEarlyFinalSeconds = 0.26
  static let patientWordlessEarlyFinalSeconds = 0.6
  #if DEBUG
    @ObservationIgnored private var earlyStarts: [Double] = []
    @ObservationIgnored private var earlyDrops = 0
  #endif
  /// When the last phrase ended.
  @ObservationIgnored private(set) var phraseEndedAt: ContinuousClock.Instant?

  private struct PendingPhrase: Sendable {
    let audio: [Float]
    let utteranceID: UUID
    let tracker: SpeechIncrementalTracker
  }

  private struct PartialDecodeResult: Sendable {
    let transcript: SpeechTranscript
    let elapsedMs: UInt64
  }

  init(
    speech: LocalSpeechService? = nil,
    transcriber: (any SpeechTranscribing)? = nil,
    partialTranscriber: (any SpeechTranscribing)? = nil
  ) {
    self.speech = speech ?? .shared
    self.injectedTranscriber = transcriber
    self.injectedPartialTranscriber = partialTranscriber
    reconfigureSegmenterTimings()
    live.onUpdate = { [weak self] in self?.liveWordsChanged($0) }
  }

  /// Effective clause/grace timing profile currently used by the incremental tracker.
  var activePauseProfile: SpeechPauseProfile {
    pauseProfile ?? (isPatient ? .patient : .balanced)
  }

  /// Configures patient pauses in one call: optional profile override, patient mode, and optional
  /// explicit end-of-phrase quiet. Updates the running segmenter/tracker immediately.
  func configurePauses(
    profile: SpeechPauseProfile? = nil,
    isPatient: Bool? = nil,
    pause explicitPause: Double? = nil,
    naturalPause explicitNaturalPause: Double? = nil
  ) {
    if let profile { self.pauseProfile = profile }
    if let isPatient { self.isPatient = isPatient }
    if let explicitPause {
      self.pause = explicitPause
    } else if profile != nil || isPatient != nil {
      self.pause = activePauseProfile.activePause(isPatient: self.isPatient)
    }
    if let explicitNaturalPause { self.naturalPause = explicitNaturalPause }
    reconfigureSegmenterTimings()
  }

  func start() {
    guard !isOn else { return }
    if injectedTranscriber == nil, !speech.isReady {
      let summary = SpeechStatusSummary.from(
        readiness: speechReadinessSnapshot,
        isRefreshing: isSpeechRefreshing,
        micStatus: MicrophonePermissionState.from(AVCaptureDevice.authorizationStatus(for: .audio))
      )
      lastProblem = summary.unavailableMessage
      onProblem?(summary.unavailableMessage)
      return
    }
    lastProblem = nil
    if injectedTranscriber == nil { speech.prewarm() }
    if usesLiveWords { live.warm() }
    isOn = true
    isStartingAudio = true
    isCapturing = false
    session += 1
    let id = session
    segmenter = makeSegmenter()
    liveTracker = SpeechIncrementalTracker(config: incrementalConfig)
    liveUtteranceID = nil
    pendingPartial = nil
    latestPartialRevision = 0
    latestPartialUtteranceID = nil
    joinedAudio.reset()
    partialEpoch += 1
    clearPartialDisplay()
    lastSampleAt = nil
    hasReopenedForSilence = false
    audioStallReported = false
    outstandingPhrases.removeAll()
    startWatchdog(for: id)
    Task {
      let granted = await AVCaptureDevice.requestAccess(for: .audio)
      guard session == id, isOn else { return }
      guard granted else {
        let message = "Allow the microphone for Windwake in System Settings → Privacy & Security."
        lastProblem = message
        stop()
        onProblem?(message)
        return
      }
      do { try open(id) } catch {
        let message = "The microphone could not be started."
        lastProblem = message
        stop()
        onProblem?(message)
      }
    }
  }

  #if DEBUG
    /// Listens to samples given to `receive` instead of the microphone.
    func startWithoutMicrophone() {
      speech.prewarm()
      if usesLiveWords { live.warm() }
      isOn = true
      isCapturing = true
      session += 1
      segmenter = makeSegmenter()
    }
  #endif

  func stop() {
    if isOn, injectedTranscriber == nil { speech.releaseWarmWorkersSoon() }
    session += 1
    isOn = false
    isStartingAudio = false
    isCapturing = false
    isSpeaking = false
    level = 0
    watchdog?.cancel()
    watchdog = nil
    outstandingPhrases.removeAll()
    lastSampleAt = nil
    hasReopenedForSilence = false
    audioStallReported = false
    forget()
    close()
    room = segmenter.room
    segmenter.reset()
    live.rest()
  }

  /// Records that a phrase outcome (text, action, or status) is now visible for `id`.
  func markPhraseHandled(id: UUID) {
    outstandingPhrases.removeAll { $0.id == id }
  }

  /// Looks up the record for a specific utterance ID (returns nil when ID is nil or unknown —
  /// never borrows loudness or live words from another phrase).
  func utterance(id: UUID?) -> Utterance? {
    guard let id else { return nil }
    return utterances[id]
  }

  /// Updates an existing utterance record in place.
  func updateUtterance(_ id: UUID, _ mutate: (inout Utterance) -> Void) {
    guard var record = utterances[id] else { return }
    mutate(&record)
    utterances[id] = record
  }

  /// Commits a previously previewed joined phrase once accepted (keeps `joinedAudio` clean on rejection).
  func commitJoined(for id: UUID) {
    guard let pending = pendingJoin, pending.id == id else { return }
    pendingJoin = nil
    joinedAudio.keep(pending.audio, pending.reconciliation, loudnessDB: utterances[id]?.loudnessDB)
  }

  /// Closes an utterance once: clears its watchdog entry and any pending uncommitted join without
  /// touching newer capture, live recognizer, tracker, or queued finals.
  func closeUtterance(_ id: UUID) {
    markPhraseHandled(id: id)
    if pendingJoin?.id == id { pendingJoin = nil }
    if pendingLiveStop?.id == id { pendingLiveStop = nil }
    if var record = utterances[id] {
      record.isClosed = true
      utterances[id] = record
    }
  }

  /// Discards a rejected utterance without polluting `joinedAudio` or wiping newer speech.
  func discardUtterance(_ id: UUID) {
    closeUtterance(id)
  }

  private func ensureUtterance(_ id: UUID) {
    guard utterances[id] == nil else { return }
    utterances[id] = Utterance(id: id)
    utteranceOrder.append(id)
    while utteranceOrder.count > 64 {
      utterances.removeValue(forKey: utteranceOrder.removeFirst())
    }
  }

  #if DEBUG
    /// Current joined audio duration (seconds) for deterministic smoke checks.
    var joinedAudioDurationSeconds: Double { joinedAudio.durationSeconds }
    /// Current joined text for deterministic smoke checks.
    var joinedAudioText: String { joinedAudio.text }
    /// Injects a live recognizer update directly (used by `--voice-order-check`).
    func simulateLiveUpdate(_ update: LiveWords.Update) {
      ensureUtterance(update.utteranceID)
      liveWordsChanged(update)
    }
    /// Registers an utterance directly for scripted smoke checks.
    func registerUtterance(_ record: Utterance) {
      utterances[record.id] = record
      if !utteranceOrder.contains(record.id) { utteranceOrder.append(record.id) }
    }
    /// Stages a real audio+text join candidate for deterministic isolation checks (mirrors final pipeline).
    func stagePendingJoin(id: UUID, audio: [Float], text: String) {
      let rec = SpeechTranscriptReconciliation.reconcileJoined(
        transcriptText: text, previouslyKeptText: joinedAudio.text)
      pendingJoin = (id: id, audio: audio, reconciliation: rec)
    }
    /// The quiet at which each early pass began, and how many were called off.
    var earlyFinalStartsForCheck: [Double] { earlyStarts }
    var earlyFinalsDroppedForCheck: Int { earlyDrops }
    /// Tests single-transcription reuse of an early final when `live.languageCode` is already gone.
    func simulateEarlyFinalReuseCheck(audio: [Float], liveText: String, liveLang: String) async -> Int {
      let id = UUID()
      ensureUtterance(id)
      utterances[id]?.liveLanguageCode = liveLang
      utterances[id]?.liveText = liveText
      utterances[id]?.hadLiveWords = true
      let earlyLang = resolveLanguageHint(for: id, liveText: liveText)
      let task = Task { @MainActor [weak self] in
        await self?.runTranscription(of: audio, isEarly: true, languageOverride: earlyLang) ?? .cancelled
      }
      earlyFinal = EarlyFinal(
        utteranceID: id, audio: audio, quiet: 0.4, pausesEnded: 0, speakerDB: nil,
        language: earlyLang, modelID: selectedModelID, task: task)
      let requestLang = resolveLanguageHint(for: id, liveText: liveText)
      let reused = await takeEarlyFinal(for: audio, of: id, hint: requestLang)
      if reused == nil {
        _ = await runTranscription(of: audio, languageOverride: requestLang)
      }
      return reused != nil ? 1 : 2
    }
    /// Advances steady/speaker-quiet stop check directly for deterministic smoke checks.
    func simulateTick(phraseSeconds: Double, speakerQuietSeconds: Double) {
      guard let pending = pendingLiveStop else { return }
      guard utterances[pending.id]?.isClosed != true else {
        pendingLiveStop = nil
        return
      }
      let steadyNow = steady.id == pending.id ? steady.seconds(at: phraseSeconds) : 0
      if steadyNow >= Self.pendingLiveStopSteadySeconds
        && speakerQuietSeconds >= Self.speakerQuietForCertainSeconds
      {
        fireLiveStopIfAllowed(id: pending.id, text: pending.text)
      }
    }
    /// Triggers the end-of-phrase handler directly for scripted smoke checks.
    func simulateSpeechEnded(id: UUID, samples: [Float], loudnessDB: Float?) {
      ensureUtterance(id)
      utterances[id]?.loudnessDB = loudnessDB
      liveUtteranceID = id
      handleSpeechEnded(samples)
    }
    var activeUtteranceIDForCheck: UUID? { segmenter.activeUtteranceID }
    /// Queues whole phrases as if they had just been said.
    func simulatePhrases(_ phrases: [(record: Utterance, audio: [Float])]) {
      for phrase in phrases {
        registerUtterance(phrase.record)
        var tracker = SpeechIncrementalTracker(config: incrementalConfig)
        tracker.beginUtterance(id: phrase.record.id)
        waiting.append(
          PendingPhrase(audio: phrase.audio, utteranceID: phrase.record.id, tracker: tracker))
      }
      startFinalPipelineIfNeeded()
    }
    /// Resets utterances for clean smoke-check isolation.
    func resetUtterancesForCheck() {
      utterances.removeAll()
      utteranceOrder.removeAll()
      pendingJoin = nil
      outstandingPhrases.removeAll()
    }
    /// Returns true if a watchdog stall entry exists for `id`.
    func isOutstanding(id: UUID) -> Bool {
      outstandingPhrases.contains { $0.id == id }
    }
  #endif

  /// Lightweight main-actor watchdog active only while the microphone is on. No busy polling:
  /// sleeps until the earliest pending deadline (1.5 s sample silence or 2.0 s post-phrase wait).
  private func startWatchdog(for id: Int) {
    watchdog?.cancel()
    watchdog = Task { @MainActor [weak self] in
      while let self, self.isOn, self.session == id, !Task.isCancelled {
        let now = ContinuousClock.now
        var wait = Duration.seconds(Self.audioStallSeconds)
        if self.isCapturing, self.engine != nil, let lastSampleAt = self.lastSampleAt {
          let elapsed = now - lastSampleAt
          if elapsed >= .seconds(Self.audioStallSeconds) {
            if !self.hasReopenedForSilence {
              self.hasReopenedForSilence = true
              self.reopenInputAfterStall(id: id)
            } else if !self.audioStallReported {
              self.audioStallReported = true
              let message = "No audio is arriving from the microphone."
              self.lastProblem = message
              self.onProblem?(message)
            }
          } else {
            wait = min(wait, Duration.seconds(Self.audioStallSeconds) - elapsed)
          }
        }
        if let oldestIndex = self.outstandingPhrases.indices.first {
          let oldest = self.outstandingPhrases[oldestIndex]
          let elapsed = now - oldest.endedAt
          if !oldest.stalled, elapsed >= .seconds(Self.phraseStallSeconds) {
            self.outstandingPhrases[oldestIndex].stalled = true
            self.onPhraseStalled?(oldest.id)
          } else if !oldest.stalled {
            wait = min(wait, Duration.seconds(Self.phraseStallSeconds) - elapsed)
          }
        }
        let clamped = max(.milliseconds(100), min(wait, .seconds(Self.audioStallSeconds)))
        try? await Task.sleep(for: clamped)
      }
    }
  }

  /// The user chose another microphone.
  func changeInput() {
    if isOn { reopenInputAfterStall(id: session) }
  }

  private func reopenInputAfterStall(id: Int) {
    guard isOn, session == id else { return }
    close()
    isStartingAudio = true
    do {
      try open(id)
    } catch {
      let message = "The microphone stopped sending audio and could not be reopened."
      lastProblem = message
      stop()
      onProblem?(message)
    }
  }

  private func close() {
    if let changes { NotificationCenter.default.removeObserver(changes) }
    changes = nil
    pump?.cancel()
    pump = nil
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
    isCapturing = false
    isStartingAudio = false
  }

  /// Effective tracker/segmenter profile with clause settlement fitted inside the active
  /// end-of-phrase silence. Fast mode ends phrases at 0.30/0.35 s before the balanced 0.38 s
  /// clause pause; fitting guarantees one final clause-settlement opportunity before `.ended`.
  private var activeIncrementalProfile: SpeechPauseProfile {
    activePauseProfile.fittedForPhraseEnd(pause)
  }

  private func makeSegmenter() -> SpeechSegmenter {
    var config = partialConfig
    if config.enabled {
      let profile = activeIncrementalProfile
      config.clauseSilenceSeconds = min(2.0, max(config.clauseSilenceSeconds, profile.clausePause))
    }
    var result = SpeechSegmenter(
      pause: pause,
      partialConfig: config,
      naturalPause: naturalPause,
      fastStopMaxSpeechSeconds: fastStopMaxSpeechSeconds
    )
    if let room { result.room = room }
    result.isSensitiveStopMode = isSensitiveStopMode
    return result
  }

  private func reconfigureSegmenterTimings() {
    segmenter.pause = pause
    segmenter.naturalPause = naturalPause
    segmenter.fastStopMaxSpeechSeconds = fastStopMaxSpeechSeconds
    var config = partialConfig
    if config.enabled {
      let profile = activeIncrementalProfile
      config.clauseSilenceSeconds = min(2.0, max(config.clauseSilenceSeconds, profile.clausePause))
    }
    segmenter.partialConfig = config
  }

  private func open(_ id: Int) throws {
    let engine = AVAudioEngine()
    Microphones.useChosen(for: engine)
    let format = engine.inputNode.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0,
      let stream = Self.tap(engine.inputNode, format)
    else { throw Problem("No microphone") }
    engine.prepare()
    try engine.start()
    self.engine = engine
    isStartingAudio = false
    isCapturing = true
    lastSampleAt = .now
    lastProblem = nil
    pump = Task { [weak self] in
      for await samples in stream {
        guard let self, self.session == id else { return }
        self.receive(samples)
      }
    }
    // Headphones came or went: the engine stops by itself, so start on the new input.
    changes = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.session == id, self.isOn else { return }
        self.close()
        self.isStartingAudio = true
        do { try self.open(id) } catch {
          let message = "The microphone is no longer available."
          self.lastProblem = message
          self.stop()
          self.onProblem?(message)
        }
      }
    }
  }

  /// Runs on the audio thread, so it must not touch the main actor.
  nonisolated private static func tap(_ node: AVAudioInputNode, _ format: AVAudioFormat)
    -> AsyncStream<[Float]>?
  {
    guard
      let mono = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(SpeechSegmenter.sampleRate),
        channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: format, to: mono)
    else { return nil }
    let (stream, continuation) = AsyncStream<[Float]>.makeStream(
      bufferingPolicy: .bufferingNewest(200))
    let box = Converter(converter: converter, output: mono)
    node.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
      let samples = box.convert(buffer)
      if !samples.isEmpty { continuation.yield(samples) }
    }
    return stream
  }

  private final class Converter: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AVAudioFormat
    init(converter: AVAudioConverter, output: AVAudioFormat) {
      self.converter = converter
      self.output = output
    }
    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
      let ratio = output.sampleRate / buffer.format.sampleRate
      let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
      guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else {
        return []
      }
      nonisolated(unsafe) var isUsed = false
      nonisolated(unsafe) let input = buffer
      var error: NSError?
      _ = converter.convert(to: result, error: &error) { _, status in
        if isUsed {
          status.pointee = .noDataNow
          return nil
        }
        isUsed = true
        status.pointee = .haveData
        return input
      }
      guard error == nil, let data = result.floatChannelData else { return [] }
      return Array(UnsafeBufferPointer(start: data[0], count: Int(result.frameLength)))
    }
  }

  func receive(_ samples: [Float]) {
    lastSampleAt = .now
    if hasReopenedForSilence || audioStallReported {
      hasReopenedForSilence = false
      let wasReported = audioStallReported
      audioStallReported = false
      if wasReported {
        if lastProblem == "No audio is arriving from the microphone." { lastProblem = nil }
        onAudioRecovered?()
      }
    }
    let events = segmenter.process(samples)
    // Many times a second: setting a value draws whatever shows it, so only real changes are set.
    if abs(segmenter.level - level) > 0.02 { level = segmenter.level }
    if segmenter.isSpeaking != isSpeaking { isSpeaking = segmenter.isSpeaking }
    for event in events {
      switch event {
      case .started:
        // Said into a microphone that was open for long: the model may have been put away.
        if injectedTranscriber == nil { speech.prewarm() }
        let id = segmenter.activeUtteranceID ?? segmenter.lastUtteranceID ?? UUID()
        handleSpeechStarted(utteranceID: id)
        beginLive(id)
      case .partial(let audio):
        if followsLive(audio) { continue }
        handlePartialAudio(audio)
      case .ended(let phrase):
        if live.utteranceID != nil {
          if liveFed < phrase.count { live.feed(Array(phrase[liveFed...])) }
          live.finish()
        }
        handleSpeechEnded(phrase)
      case .dropped:
        live.cancel()
        if usesLiveWords { live.warm() }
        handleSpeechDropped()
      }
    }
    feedLive()
    endIfSteady()
    dropEarlyFinalIfOld()
    startEarlyFinalIfQuiet()
  }

  /// The words show that the speaker has stopped, although the room is too loud to hear it.
  private func endIfSteady() {
    guard let id = segmenter.activeUtteranceID, steady.id == id else { return }
    let seconds = steady.seconds(at: segmenter.phraseSeconds)
    let stage =
      seconds >= Self.steadyLongSeconds ? 4
      : seconds >= Self.certainFallbackSteadySeconds ? 3
      : seconds >= Self.steadySeconds ? 2
      : seconds >= Self.certainSteadySeconds ? 1 : 0
    let speakerQuiet = segmenter.speakerQuietSeconds >= Self.speakerQuietForCertainSeconds
    if stage != steadyStage || (speakerQuiet && !speakerQuietNotified && stage >= 1) {
      steadyStage = stage
      if speakerQuiet && stage >= 1 { speakerQuietNotified = true }
      if (stage > 0 || speakerQuiet), live.utteranceID == id { tellLive() }
    }
    if seconds >= steady.limit(soundsLikeSpeaker: segmenter.soundsLikeSpeaker) { segmenter.end() }
    checkPendingLiveStop()
  }

  private func fireLiveStopIfAllowed(id: UUID, text: String) {
    ensureUtterance(id)
    guard utterances[id]?.isClosed != true, utterances[id]?.stopExecuted != true else { return }
    utterances[id]?.stopExecuted = true
    if pendingLiveStop?.id == id { pendingLiveStop = nil }
    if segmenter.isSpeaking { segmenter.requestEnd() }
    onLiveStop?(id, text)
  }

  private func checkPendingLiveStop() {
    guard let pending = pendingLiveStop else { return }
    guard utterances[pending.id]?.isClosed != true else {
      pendingLiveStop = nil
      return
    }
    let steadyNow = steady.id == pending.id ? steady.seconds(at: segmenter.phraseSeconds) : 0
    if steadyNow >= Self.pendingLiveStopSteadySeconds
      && segmenter.speakerQuietSeconds >= Self.speakerQuietForCertainSeconds
    {
      fireLiveStopIfAllowed(id: pending.id, text: pending.text)
    }
  }

  // MARK: - Early Final Pass

  /// What is known at a pause about whether the user is done.
  struct EarlyFinalSigns {
    var quietSeconds = 0.0
    var speakerQuietSeconds = 0.0
    /// How long no new word came.
    var steadySeconds = 0.0
    var hasLiveWords = false
    /// The live words are sure, sound like a whole request and reach up to the pause.
    var areWordsSettled = false
    /// The user already went on once after such a pause.
    var hasGoneOn = false
    /// Without live words: it was long and loud enough for speech, and a request is expected.
    var soundsSpoken = false
    var isPatient = false
  }

  enum EarlyFinalStart: Equatable {
    /// The room is quiet.
    case quiet
    /// Only the speaker is; the room is loud.
    case speakerQuiet
  }

  /// Whether the final pass may begin now. A wrong guess costs a pass and never a word, because
  /// `takeEarlyFinal` compares the audio.
  static func earlyFinalStart(_ signs: EarlyFinalSigns) -> EarlyFinalStart? {
    guard signs.hasLiveWords else {
      let enough = signs.isPatient ? patientWordlessEarlyFinalSeconds : wordlessEarlyFinalSeconds
      return signs.soundsSpoken && signs.quietSeconds >= enough ? .quiet : nil
    }
    if signs.quietSeconds >= earlyFinalSeconds { return .quiet }
    if signs.areWordsSettled, !signs.hasGoneOn, signs.steadySeconds >= certainSteadySeconds,
      min(signs.quietSeconds, signs.speakerQuietSeconds) >= promptEarlyFinalSeconds
    {
      return .quiet
    }
    if signs.speakerQuietSeconds >= earlyFinalSeconds, signs.steadySeconds >= earlyFinalSeconds {
      return .speakerQuiet
    }
    return nil
  }

  private func earlyFinalSigns(for id: UUID) -> EarlyFinalSigns {
    let quiet = segmenter.quietSeconds
    var signs = EarlyFinalSigns(
      quietSeconds: quiet, speakerQuietSeconds: segmenter.speakerQuietSeconds,
      steadySeconds: steady.id == id ? steady.seconds(at: segmenter.phraseSeconds) : 0,
      hasLiveWords: utterances[id]?.hadLiveWords == true,
      hasGoneOn: hasGoneOn, isPatient: isPatient)
    if signs.hasLiveWords {
      if let words = liveUpdate, words.utteranceID == id {
        signs.areWordsSettled =
          (words.minConfidence ?? 0) >= Self.minLiveFreeTextConfidence
          && words.heardSeconds >= segmenter.phraseSeconds - quiet - 0.25
          && SpokenRequest.judge(words.text) == .complete
      }
    } else {
      // While only waiting for the name, or for "stop", nobody waits for the text.
      signs.soundsSpoken =
        joinsPhrases && voicedBeforePause >= 0.40
        && segmenter.currentPhraseLoudnessDB - segmenter.room >= 12
    }
    return signs
  }

  private func startEarlyFinalIfQuiet() {
    if segmenter.quietSeconds == 0 { voicedBeforePause = segmenter.voicedSeconds }
    if segmenter.quietSeconds == 0 && segmenter.speakerQuietSeconds == 0 {
      mayFinishEarly = true
      hasRetriedEarly = false
    }
    // One worker does all, so a pass that was called off has to end before the next one begins.
    guard !segmenter.startedSensitively, mayFinishEarly, inFlightEarlyTask == nil,
      let id = segmenter.activeUtteranceID,
      transcriptionTask == nil, waiting.isEmpty, partialWorkerTask == nil, pendingPartial == nil
    else { return }
    let signs = earlyFinalSigns(for: id)
    guard let start = Self.earlyFinalStart(signs) else { return }
    mayFinishEarly = false
    let phrase = segmenter.phrase(after: 0)
    var joined = joinedAudio
    let audio = joinsPhrases ? joined.appendAudio(phrase) : phrase
    let speakerDB: Float? =
      start == .quiet
      ? nil : (segmenter.currentPhraseLoudnessDB > -89 ? segmenter.currentPhraseLoudnessDB : nil)
    let earlyLang = resolveLanguageHint(
      for: id, liveText: (joinsPhrases ? joinedAudio.text + " " : "") + (liveUpdate?.text ?? ""))
    let audioIsJoined = joinsPhrases && joinedAudio.durationSeconds > 0
    let task = Task { @MainActor [weak self] in
      await self?.runTranscription(of: audio, isEarly: true, languageOverride: earlyLang) ?? .cancelled
    }
    inFlightEarlyTask = task
    earlyFinal = EarlyFinal(
      utteranceID: id, audio: audio, quiet: max(signs.quietSeconds, signs.speakerQuietSeconds),
      pausesEnded: segmenter.pausesEnded, speakerDB: speakerDB, language: earlyLang,
      modelID: selectedModelID, task: task, phraseCount: phrase.count, seenCount: phrase.count)
    #if DEBUG
      earlyStarts.append(signs.quietSeconds)
    #endif
    Task { @MainActor [weak self] in
      _ = await task.value
      guard let self else { return }
      if self.inFlightEarlyTask == task { self.inFlightEarlyTask = nil }
      // Still quiet: these are most likely the words of the final text.
      if self.earlyFinal?.task == task, !audioIsJoined, !task.isCancelled,
        case .success(let transcript) = await task.value, !transcript.isUncertain
      { self.onEarlyText?(id, transcript.text) }
      // To call off a long pass can take the loaded model with it. The user is still speaking, so
      // there is time to load it again.
      if task.isCancelled, self.isOn, self.injectedTranscriber == nil { self.speech.prewarm() }
      self.startPartialWorkerIfNeeded()
    }
  }

  /// Calls the early pass off as soon as something was heard that its text would lack. The worker is
  /// then free by the time the phrase ends.
  private func dropEarlyFinalIfOld() {
    guard let early = earlyFinal, !early.hasEnded,
      early.utteranceID == segmenter.activeUtteranceID
    else { return }
    if early.pausesEnded == segmenter.pausesEnded {
      let new = segmenter.phrase(after: early.seenCount)
      let frame = Int(SpeechSegmenter.frameDurationSeconds * Double(SpeechSegmenter.sampleRate))
      var loudest: Float = -90
      for start in stride(from: 0, to: new.count, by: frame) {
        let sound = Array(new[start..<min(start + frame, new.count)])
        loudest = max(loudest, SpeechSegmenter.speakerLoudness(of: sound))
      }
      earlyFinal?.seenCount += new.count
      // The whole comparison is only made for something louder than what passed it before.
      guard loudest > early.loudestQuiet else { return }
      if SpeechSegmenter.onlyAddsQuiet(
        early.audio + segmenter.phrase(after: early.phraseCount), to: early.audio,
        quiet: early.quiet, speakerDB: early.speakerDB)
      {
        earlyFinal?.loudestQuiet = loudest
        return
      }
    }
    dropEarlyFinal()
    hasGoneOn = true
    if !hasRetriedEarly {
      hasRetriedEarly = true
      mayFinishEarly = true
    }
  }

  /// `inFlightEarlyTask` stays until the worker has let go, and whatever comes next waits for it.
  private func dropEarlyFinal() {
    guard let early = earlyFinal else { return }
    earlyFinal = nil
    early.task.cancel()
    #if DEBUG
      earlyDrops += 1
    #endif
  }

  /// Resolves and caches the Whisper language hint once per utterance using the live recognizer's
  /// language code captured when the phrase began.
  private func resolveLanguageHint(for id: UUID, liveText: String) -> String? {
    if let cached = utterances[id]?.resolvedLanguageHint { return cached }
    let liveCode = utterances[id]?.liveLanguageCode ?? live.languageCode
    let hint = Self.effectiveLanguage(
      for: liveText, configured: language, liveLanguageCode: liveCode)
    if hint != language {
      utterances[id]?.resolvedLanguageHint = hint
    }
    return hint
  }

  /// Picks the live recognizer's language for this one phrase when configured as `"auto"` and
  /// `NLLanguageRecognizer` is >= 0.80 confident across at least 3 live words. Never changes settings
  /// or reloads the model.
  static func effectiveLanguage(
    for liveText: String, configured: String?, liveLanguageCode: String?
  ) -> String? {
    let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard trimmed.isEmpty || trimmed == "auto",
      let liveCode = liveLanguageCode?.lowercased(), !liveCode.isEmpty
    else { return configured }
    let words = liveText.split { !$0.isLetter && !$0.isNumber }
    guard words.count >= 3 else { return configured }
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(liveText)
    guard let (detected, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
      confidence >= 0.80
    else { return configured }
    let detectedCode = detected.rawValue.split(separator: "-").first.map(String.init)?.lowercased()
    return detectedCode == liveCode ? liveCode : configured
  }

  /// The words of the early pass, if `audio` is the same speech with more quiet (or only
  /// quieter-than-speaker sound) after it. Accepts whenever the audio matches, unless the early
  /// pass ran in auto and its detected language disagrees with a confident hint.
  private func takeEarlyFinal(
    for audio: [Float], of utteranceID: UUID, hint: String?
  ) async -> PhraseOutcome? {
    guard let early = earlyFinal else { return nil }
    guard early.utteranceID == utteranceID, early.modelID == selectedModelID,
      SpeechSegmenter.onlyAddsQuiet(audio, to: early.audio, quiet: early.quiet, speakerDB: early.speakerDB)
    else {
      // Of no use any more, so it need not be waited for to its end.
      dropEarlyFinal()
      return nil
    }
    earlyFinal = nil
    let outcome = await early.task.value
    guard early.modelID == selectedModelID, case .success(let transcript) = outcome else { return nil }
    let earlyWasAuto =
      (early.language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
      .isEmpty || early.language?.lowercased() == "auto"
    if earlyWasAuto, let hint, !hint.isEmpty, hint.lowercased() != "auto",
      let detected = transcript.detectedLanguage?.lowercased(), !detected.isEmpty,
      detected.split(separator: "-").first != hint.lowercased().split(separator: "-").first
    {
      return nil
    }
    return outcome
  }

  // MARK: - Live Words

  private func beginLive(_ id: UUID) {
    liveFed = 0
    liveRevision = 0
    liveUpdate = nil
    liveQuietStage = 0
    steady = SteadyWords(id: id)
    steadyStage = 0
    speakerQuietNotified = false
    if usesLiveWords {
      _ = live.begin(id)
      ensureUtterance(id)
      utterances[id]?.liveLanguageCode = live.languageCode
    }
  }

  /// Hands on each sample of the phrase exactly once, the run-up before its first word included.
  private func feedLive() {
    guard let id = segmenter.activeUtteranceID else { return }
    // Said before the recognizer was ready: it gets the phrase from its start and soon catches up.
    if usesLiveWords, live.utteranceID == nil, live.isReady, liveGivenUp != id, live.begin(id) {
      liveFed = 0
    }
    guard live.utteranceID == id else { return }
    let more = segmenter.phrase(after: liveFed)
    liveFed += more.count
    live.feed(more)
    let quiet = segmenter.quietSeconds
    let stage = quiet >= Self.sureSeconds ? 2 : quiet >= Self.settleSeconds ? 1 : 0
    guard stage != liveQuietStage else { return }
    if stage == 1, liveQuietStage == 0 { live.settle() }
    liveQuietStage = stage
    if stage > 0 { tellLive() }
  }

  /// True while the words come from macOS, so that the big model is left alone until the phrase ends.
  /// A recognizer that stays silent is given up for this phrase.
  private func followsLive(_ audio: SpeechPartialAudio) -> Bool {
    guard live.utteranceID == audio.utteranceID else { return false }
    // Only what stood out from the room counts: before the first word there is nothing to write.
    if live.hasWords || segmenter.voicedSeconds < 2 { return true }
    live.cancel()
    liveGivenUp = audio.utteranceID
    return false
  }

  /// Every text of a recognizer comes by here first: nothing of Windwake's own voice counts, and what
  /// the user taught is put right.
  private func understood(_ text: String) -> String? {
    if ReadAloud.shared.isOwnVoice(text) { return nil }
    return OwnWords.shared.applied(to: text)
  }

  private func liveWordsChanged(_ heard: LiveWords.Update) {
    guard let text = understood(heard.text) else { return }
    var update = heard
    update.text = text
    ensureUtterance(update.utteranceID)
    // Closed, already-stopped, or obsolete utterances never act. Allow a late `isLast` from the
    // phrase that ended just before the current one so its instant path is not lost.
    guard utterances[update.utteranceID]?.isClosed != true else { return }
    let isLateLast =
      update.isLast
      && update.utteranceID == previousEndedUtteranceID
      && utterances[update.utteranceID]?.stopExecuted != true
    if segmenter.isSpeaking, let active = segmenter.activeUtteranceID,
      update.utteranceID != active, !isLateLast
    {
      return
    }
    if isLateLast { previousEndedUtteranceID = nil }
    if utterances[update.utteranceID]?.liveLanguageCode == nil {
      utterances[update.utteranceID]?.liveLanguageCode = live.languageCode
    }
    let isExactStop =
      SpeechSegmenter.isExactStopOrCancel(update.text)
      || (isSensitiveStopMode && !isAskingQuestion
        && SpeechSegmenter.isLoneStopLookalike(update.text))
    let isExplicitEnd = SpeechSegmenter.isExplicitEndStop(update.text)
    if isExplicitEnd {
      utterances[update.utteranceID]?.hadLiveWords = true
      utterances[update.utteranceID]?.liveText = update.text
      fireLiveStopIfAllowed(id: update.utteranceID, text: update.text)
      return
    }
    if isExactStop {
      utterances[update.utteranceID]?.hadLiveWords = true
      utterances[update.utteranceID]?.liveText = update.text
      if update.isLast {
        fireLiveStopIfAllowed(id: update.utteranceID, text: update.text)
      } else {
        // Provisional exact stop/cancel waits 250 ms steady + 200 ms speaker quiet so
        // "Cancel my 3 pm meeting" / "Stop sharing my screen" never cancels on its first word.
        pendingLiveStop = (id: update.utteranceID, text: update.text)
        noteWords(update.text, id: update.utteranceID, at: segmenter.phraseSeconds)
        checkPendingLiveStop()
      }
      return
    }
    // More words arrived after a provisional "stop"/"cancel": cancel the pending stop.
    if pendingLiveStop?.id == update.utteranceID { pendingLiveStop = nil }
    guard !update.isLast else {
      // Once somebody else is heard in a phrase, only what the user had said before counts.
      let own = utterances[update.utteranceID].flatMap { $0.hasBackgroundVoice ? $0 : nil }
      let raw = own?.liveText ?? update.text
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty {
        let minConf = own != nil ? own?.liveMinConfidence : update.minConfidence
        utterances[update.utteranceID]?.hadLiveWords = true
        utterances[update.utteranceID]?.liveText = text
        utterances[update.utteranceID]?.liveMinConfidence = minConf
        let confident = minConf.map { $0 >= Self.minLiveFreeTextConfidence } ?? false
        onLive?(
          LiveHearing(
            utteranceID: update.utteranceID, text: text, quietSeconds: Self.sureSeconds,
            speakerQuietSeconds: Self.speakerQuietForCertainSeconds,
            soundsLikeSpeaker: false, isConfident: confident,
            loudnessDB: utterances[update.utteranceID]?.loudnessDB, isLast: true))
      }
      return
    }
    guard update.utteranceID == segmenter.activeUtteranceID || !segmenter.isSpeaking, isOn else {
      return
    }
    // A quieter voice after a real room-level gap must neither extend the phrase nor add words
    // (stop commands already acted above).
    if steady.id == update.utteranceID, steady.hasWords, segmenter.isSeparateQuieterVoice {
      utterances[update.utteranceID]?.hasBackgroundVoice = true
      return
    }
    let activeDB: Float? = segmenter.currentPhraseLoudnessDB > -89 ? segmenter.currentPhraseLoudnessDB : nil
    utterances[update.utteranceID]?.hadLiveWords = true
    utterances[update.utteranceID]?.liveText = update.text
    utterances[update.utteranceID]?.liveMinConfidence = update.minConfidence
    if let activeDB { utterances[update.utteranceID]?.loudnessDB = activeDB }
    if liveUtteranceID != update.utteranceID {
      liveUtteranceID = update.utteranceID
      liveTracker.beginUtterance(id: update.utteranceID)
    }
    liveUpdate = update
    noteWords(update.text, id: update.utteranceID, at: segmenter.phraseSeconds)
    tellLive()
    liveRevision += 1
    let quiet = liveQuiet
    let outcome = liveTracker.ingestPartial(
      update.text, utteranceID: update.utteranceID, revision: liveRevision,
      modelID: "Apple", trailingSilenceSeconds: quiet, pauseProfile: activeIncrementalProfile)
    deliver(outcome, text: update.text, isUncertain: false)
  }

  private func noteWords(_ text: String, id: UUID, at seconds: Double) {
    if steady.id != id { steady = SteadyWords(id: id) }
    guard !steady.hasWords || !segmenter.isSeparateQuieterVoice else { return }
    if steady.note(text, at: seconds) {
      steadyStage = 0
      speakerQuietNotified = false
    }
  }

  /// Zero while words are still on their way.
  private var liveQuiet: Double {
    guard let liveUpdate else { return 0 }
    let spoken = Double(liveFed) / Double(SpeechSegmenter.sampleRate) - segmenter.quietSeconds
    return liveUpdate.heardSeconds >= spoken - 0.25 ? segmenter.quietSeconds : 0
  }

  private func tellLive() {
    guard let liveUpdate, utterances[liveUpdate.utteranceID]?.isClosed != true else { return }
    checkPendingLiveStop()
    let confident = liveUpdate.minConfidence.map { $0 >= Self.minLiveFreeTextConfidence } ?? false
    let activeDB: Float? = segmenter.currentPhraseLoudnessDB > -89 ? segmenter.currentPhraseLoudnessDB : nil
    onLive?(
      LiveHearing(
        utteranceID: liveUpdate.utteranceID, text: liveUpdate.text, quietSeconds: liveQuiet,
        steadySeconds: steady.id == liveUpdate.utteranceID
          ? steady.seconds(at: segmenter.phraseSeconds) : 0,
        speakerQuietSeconds: segmenter.speakerQuietSeconds,
        soundsLikeSpeaker: segmenter.soundsLikeSpeaker,
        isConfident: confident,
        loudnessDB: activeDB ?? utterances[liveUpdate.utteranceID]?.loudnessDB,
        isLast: false))
  }

  // MARK: - Incremental Speech Handling

  private func handleSpeechStarted(utteranceID: UUID) {
    ensureUtterance(utteranceID)
    mayFinishEarly = true
    hasRetriedEarly = false
    hasGoneOn = false
    voicedBeforePause = 0
    utterances[utteranceID]?.startedSensitively = segmenter.startedSensitively
    clearPartialDisplay()
    if liveUtteranceID != utteranceID {
      cancelPartialPipeline()
      latestPartialRevision = 0
      latestPartialUtteranceID = utteranceID
    }
    liveUtteranceID = utteranceID
    liveTracker.beginUtterance(id: utteranceID)
  }

  private func handlePartialAudio(_ audio: SpeechPartialAudio) {
    if liveUtteranceID != audio.utteranceID {
      liveUtteranceID = audio.utteranceID
      liveTracker.beginUtterance(id: audio.utteranceID)
      latestPartialRevision = 0
      latestPartialUtteranceID = audio.utteranceID
      pendingPartial = nil
    }
    if latestPartialUtteranceID != audio.utteranceID {
      latestPartialUtteranceID = audio.utteranceID
      latestPartialRevision = 0
    }
    guard audio.revision > latestPartialRevision else {
      SpeechWorkerMetrics.shared.recordPartialCoalesced()
      return
    }
    latestPartialRevision = audio.revision
    // Bounded queue: only the newest rolling window matters; stale in-flight work is discarded.
    pendingPartial = audio
    startPartialWorkerIfNeeded()
  }

  private func handleSpeechEnded(_ phrase: [Float]) {
    let utteranceID = liveUtteranceID ?? segmenter.lastUtteranceID ?? UUID()
    let trackerSnapshot = liveTracker
    let hadPartialWork = partialWorkerTask != nil || pendingPartial != nil
    liveTracker.reset()
    liveUtteranceID = nil
    finalPipelineActive = true
    cancelPartialPipeline()
    if hadPartialWork {
      SpeechWorkerMetrics.shared.recordFinalPrioritized()
    }
    let endedAt = ContinuousClock.now
    phraseEndedAt = endedAt
    previousEndedUtteranceID = utteranceID
    ensureUtterance(utteranceID)
    if segmenter.lastPhraseLoudnessDB > -89 {
      utterances[utteranceID]?.loudnessDB = segmenter.lastPhraseLoudnessDB
      utterances[utteranceID]?.voicedSeconds = segmenter.lastPhraseVoicedSeconds
      utterances[utteranceID]?.loudnessAboveRoomDB = segmenter.lastPhraseAboveRoomDB
    }
    outstandingPhrases.append((id: utteranceID, endedAt: endedAt, stalled: false))
    if outstandingPhrases.count > 16 { outstandingPhrases.removeFirst() }
    onPhraseEnded?(utteranceID)
    if let early = earlyFinal, !early.hasEnded {
      if early.pausesEnded == segmenter.pausesEnded {
        earlyFinal?.hasEnded = true
      } else {
        dropEarlyFinal()
      }
    }
    waiting.append(PendingPhrase(audio: phrase, utteranceID: utteranceID, tracker: trackerSnapshot))
    startFinalPipelineIfNeeded()
  }

  private func handleSpeechDropped() {
    if let liveUtteranceID { onOver?(liveUtteranceID) }
    pendingLiveStop = nil
    // The text of the phrase before may still be on its way.
    if earlyFinal?.hasEnded == false { dropEarlyFinal() }
    liveUtteranceID = nil
    latestPartialRevision = 0
    latestPartialUtteranceID = nil
    liveTracker.reset()
    cancelPartialPipeline()
    clearPartialDisplay()
  }

  private func cancelPartialPipeline() {
    partialEpoch += 1
    pendingPartial = nil
    if let task = partialWorkerTask {
      task.cancel()
      partialTasksToDrain.append(task)
      partialWorkerTask = nil
      partialWorkerToken = nil
      isPartialTranscribing = false
    }
  }

  private func startPartialWorkerIfNeeded() {
    guard !finalPipelineActive, partialWorkerTask == nil, inFlightEarlyTask == nil,
      let audio = pendingPartial
    else { return }
    pendingPartial = nil
    let token = UUID()
    partialWorkerToken = token
    let sessionID = session
    let epoch = partialEpoch
    isPartialTranscribing = true
    let task = Task { @MainActor [weak self] in
      // One that was called off before it began is in the list itself and must not wait for it.
      guard let self, !Task.isCancelled else { return }
      let drains = self.partialTasksToDrain
      self.partialTasksToDrain = []
      for pendingDrain in drains { await pendingDrain.value }
      await self.drainPartialQueue(initial: audio, sessionID: sessionID, epoch: epoch)
      self.finishPartialWorker(token: token)
    }
    partialWorkerTask = task
  }

  private func finishPartialWorker(token: UUID) {
    guard partialWorkerToken == token else { return }
    partialWorkerToken = nil
    partialWorkerTask = nil
    isPartialTranscribing = false
    startPartialWorkerIfNeeded()
  }

  private func drainPartialQueue(
    initial: SpeechPartialAudio, sessionID: Int, epoch: Int
  ) async {
    var next: SpeechPartialAudio? = initial
    while let audio = next {
      guard session == sessionID, partialEpoch == epoch, !Task.isCancelled else { break }
      guard liveUtteranceID == audio.utteranceID else { break }

      // A newer window already queued makes this one obsolete; decode only the newest window.
      if pendingSupersedes(audio) {
        let newest = pendingPartial
        pendingPartial = nil
        SpeechWorkerMetrics.shared.recordPartialCoalesced()
        next = newest
        continue
      }
      if audio.revision < latestPartialRevision {
        let newest = pendingPartial
        pendingPartial = nil
        SpeechWorkerMetrics.shared.recordPartialCoalesced()
        next = newest
        continue
      }

      let result = await transcribePartialAudio(audio, sessionID: sessionID, epoch: epoch)
      guard session == sessionID, partialEpoch == epoch, !Task.isCancelled else { break }

      // A newer window nearly always arrives while a large model decodes. Its words come later still,
      // so these are used now; only those of another phrase are thrown away.
      if let result, liveUtteranceID == audio.utteranceID {
        ingestPartialResult(result, for: audio)
      }
      guard session == sessionID, partialEpoch == epoch, !Task.isCancelled else { break }
      next = pendingPartial
      pendingPartial = nil
    }
  }

  private func pendingSupersedes(_ audio: SpeechPartialAudio) -> Bool {
    guard let pending = pendingPartial else { return false }
    if pending.utteranceID != audio.utteranceID { return true }
    return pending.revision > audio.revision
  }

  private func ingestPartialResult(
    _ result: PartialDecodeResult, for audio: SpeechPartialAudio
  ) {
    guard liveUtteranceID == audio.utteranceID else { return }
    let outcome = liveTracker.ingestPartial(
      result.transcript.text,
      utteranceID: audio.utteranceID,
      revision: audio.revision,
      isUncertain: result.transcript.isUncertain,
      modelID: result.transcript.modelID,
      usedFallback: result.transcript.usedFallback,
      isBoundedWindow: audio.isBoundedWindow,
      trailingSilenceSeconds: audio.trailingSilenceSeconds,
      elapsedMs: result.elapsedMs,
      pauseProfile: activeIncrementalProfile
    )
    let end = Double(audio.totalSampleCount) / Double(SpeechSegmenter.sampleRate)
    // Only current, complete, certain results feed SteadyWords and live step execution.
    if !audio.isBoundedWindow, !result.transcript.isUncertain, !outcome.ignoredStale {
      let speakerActive = !steady.hasWords || !segmenter.isSeparateQuieterVoice
      if speakerActive {
        noteWords(result.transcript.text, id: audio.utteranceID, at: end)
        let endDB: Float? = segmenter.currentPhraseLoudnessDB > -89 ? segmenter.currentPhraseLoudnessDB : nil
        onLive?(
          LiveHearing(
            utteranceID: audio.utteranceID, text: result.transcript.text,
            quietSeconds: audio.trailingSilenceSeconds, steadySeconds: steady.seconds(at: end),
            speakerQuietSeconds: segmenter.speakerQuietSeconds,
            soundsLikeSpeaker: segmenter.soundsLikeSpeaker,
            isConfident: false,
            loudnessDB: endDB ?? utterances[audio.utteranceID]?.loudnessDB,
            isLast: false))
      }
    }
    deliver(outcome, text: result.transcript.text, isUncertain: result.transcript.isUncertain)
  }

  private func deliver(_ outcome: SpeechPartialOutcome, text: String, isUncertain: Bool) {
    onPartialOutcome?(outcome)
    guard !outcome.ignoredStale else { return }
    if segmenter.isSpeaking, !isUncertain, SpeechSegmenter.isFastStopPhrase(text) {
      segmenter.requestEnd()
    }
    if let display = outcome.display {
      partialDisplay = display
      onPartialDisplay?(display)
    }
    for clause in outcome.stableClauses {
      lastStableClause = clause
      onStableClause?(clause)
    }
  }

  private func transcribePartialAudio(
    _ audio: SpeechPartialAudio, sessionID: Int, epoch: Int
  ) async -> PartialDecodeResult? {
    guard session == sessionID, partialEpoch == epoch, !Task.isCancelled else { return nil }
    let folder: URL
    let file: URL
    do {
      folder = try SpeechTempFiles.createPrivateDirectory(prefix: "WindwakeVoicePartial")
      let wavData = SpeechSegmenter.wav(audio.samples)
      file = try SpeechTempFiles.writePrivateWAV(wavData, in: folder, name: "partial.wav")
      try SpeechWAVValidator.validateFile(at: file)
    } catch {
      return nil
    }
    defer { SpeechTempFiles.removeIfPresent(folder) }

    let started = ContinuousClock.now
    do {
      let transcript: SpeechTranscript
      if let partialTranscriber = injectedPartialTranscriber ?? injectedTranscriber {
        let modelID = selectedModelID ?? speech.selectedModelID ?? LocalSpeechService.defaultModelID
        transcript = try await partialTranscriber.transcribe(
          wavURL: file,
          modelID: modelID,
          language: language,
          timeout: partialTimeout
        )
      } else {
        transcript = try await speech.transcribePartial(
          file,
          language: language,
          modelID: selectedModelID,
          timeout: partialTimeout
        )
      }
      guard !Task.isCancelled, let text = understood(transcript.text) else { return nil }
      let elapsedMs = UInt64(max(0, (ContinuousClock.now - started) / .milliseconds(1)))
      return PartialDecodeResult(
        transcript: transcript.with(text: text),
        elapsedMs: transcript.totalElapsedMs ?? elapsedMs
      )
    } catch {
      // Partial decodes are best-effort; the final phrase transcription remains authoritative.
      return nil
    }
  }

  private func clearPartialDisplay(utteranceID: UUID? = nil) {
    let clearedID = partialDisplay?.utteranceID ?? utteranceID
    guard partialDisplay != nil || utteranceID != nil else { return }
    partialDisplay = nil
    onPartialDisplayCleared?(clearedID)
  }

  // MARK: - Final Transcription

  /// Forgets what was said, cancels any in-flight transcription worker, and starts a fresh turn.
  func forget() {
    joinedAudio.reset()
    pendingJoin = nil
    dropEarlyFinal()
    inFlightEarlyTask?.cancel()
    waiting = []
    generation += 1
    transcriptionToken = UUID()
    if let task = transcriptionTask {
      task.cancel()
      transcriptionTasksToDrain.append(task)
    }
    transcriptionTask = nil
    isTranscribing = false
    finalPipelineActive = false
    outstandingPhrases.removeAll()
    liveUtteranceID = nil
    latestPartialRevision = 0
    latestPartialUtteranceID = nil
    liveTracker.reset(clearHistory: true)
    live.cancel()
    liveUpdate = nil
    pendingLiveStop = nil
    cancelPartialPipeline()
    clearPartialDisplay()
  }

  private func startFinalPipelineIfNeeded() {
    guard transcriptionTask == nil, !waiting.isEmpty else { return }
    finalPipelineActive = true
    isTranscribing = true
    let id = session
    let token = UUID()
    transcriptionToken = token
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.session == id, self.transcriptionToken == token {
          self.transcriptionTask = nil
          self.isTranscribing = false
          self.finalPipelineActive = false
          self.startPartialWorkerIfNeeded()
        }
      }
      // The first part of a request that goes on. It counts by itself if the rest can't be read.
      var firstPart: (turn: Int, transcript: SpeechTranscript)?
      var hold = Hold()
      while self.session == id, self.transcriptionToken == token, !Task.isCancelled,
        !self.waiting.isEmpty
      {
        let turn = self.generation
        var (phrase, isAside, hadLiveWords) = self.nextPhrase()
        let useJoin = self.joinsPhrases && !isAside
        let priorKeptText: String
        let audio: [Float]
        if useJoin {
          priorKeptText = self.joinedAudio.text
          // Non-mutating preview: rejected phrases must never pollute `joinedAudio`.
          audio = self.joinedAudio.previewAudio(phrase.audio)
        } else {
          priorKeptText = ""
          if !isAside { self.joinedAudio.reset() }
          audio = phrase.audio
        }
        let requestLanguage = self.resolveLanguageHint(
          for: phrase.utteranceID,
          liveText: priorKeptText + " " + (self.utterances[phrase.utteranceID]?.liveText ?? ""))
        var outcome: PhraseOutcome
        if let early = await self.takeEarlyFinal(
          for: audio, of: phrase.utteranceID, hint: requestLanguage)
        {
          outcome = early
        } else {
          guard self.session == id, self.transcriptionToken == token, !Task.isCancelled else {
            return
          }
          outcome = await self.runTranscription(of: audio, languageOverride: requestLanguage)
        }
        guard self.session == id, self.transcriptionToken == token, !Task.isCancelled else {
          return
        }
        guard turn == self.generation else { continue }
        if !isAside, let part = firstPart {
          firstPart = nil
          if part.turn == turn {
            if self.hasCommittedClause?(phrase.utteranceID) == true {
              // What came after was a command of its own: its late live words have run it. The first
              // part is a request by itself, and the command is written down after it.
              self.waiting.insert(phrase, at: 0)
              phrase = self.phrase(standingFor: part.transcript, like: phrase.utteranceID)
              outcome = .success(part.transcript)
            } else if !outcome.hasText {
              outcome = .success(part.transcript)
            }
          }
        }
        switch outcome {
        case .success(let transcript):
          self.markPhraseHandled(id: phrase.utteranceID)
          let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else {
            self.clearPartialDisplay(utteranceID: phrase.utteranceID)
            self.onOver?(phrase.utteranceID)
            self.onNothing?()
            continue
          }
          // Live words act on "stop" at once. Where they did not understand it, the text tells.
          let stop =
            useJoin && !hadLiveWords
            ? SpokenRequest.stopSaid(in: text, after: priorKeptText) : nil
          let reconciliation = SpeechTranscriptReconciliation.reconcileJoined(
            transcriptText: stop ?? text,
            previouslyKeptText: useJoin && stop == nil ? priorKeptText : ""
          )
          let finalText = reconciliation.trackerInput
          let displayText = reconciliation.displayText
          var committed = self.hasCommittedClause?(phrase.utteranceID) == true
          // A whole command is done when it has run. Joined with what is said next, it would run again.
          let isWhole = stop != nil || self.standsAlone?(displayText) == true
          let mayGoOn = useJoin && !isWhole
          self.ensureUtterance(phrase.utteranceID)
          self.utterances[phrase.utteranceID]?.finalText = finalText
          self.utterances[phrase.utteranceID]?.isUncertain = transcript.isUncertain
          if mayGoOn, !committed {
            if hold.turn != turn { hold = Hold(turn: turn) }
            await self.waitWhileUserGoesOn(after: phrase, turn: turn, hold: &hold)
            guard self.session == id, self.transcriptionToken == token, !Task.isCancelled else {
              return
            }
            guard turn == self.generation else { continue }
            // Late live words may have run a step of it meanwhile.
            committed = self.hasCommittedClause?(phrase.utteranceID) == true
          }
          if mayGoOn, !committed, self.joinsPhrases, !hold.isOver,
            self.goesOn(after: phrase.utteranceID)
          {
            // Another phrase B is already queued. Decide A now: if accepted, commit A's audio+text
            // together so the combined decode emits one complete final; if rejected, keep neither.
            let acceptA: Bool
            if let record = self.utterances[phrase.utteranceID], let decideQueuedJoin = self.decideQueuedJoin {
              acceptA = decideQueuedJoin(record, displayText)
            } else {
              acceptA = true
            }
            if acceptA {
              self.joinedAudio.keep(
                phrase.audio, reconciliation,
                loudnessDB: self.utterances[phrase.utteranceID]?.loudnessDB)
              firstPart = (turn, transcript)
            }
            self.closeUtterance(phrase.utteranceID)
            self.onOver?(phrase.utteranceID)
            self.onTranscript?(transcript)
            continue
          }
          if !isAside { hold = Hold() }
          var tracker = phrase.tracker
          let finalOutcome = tracker.ingestFinal(
            finalText,
            utteranceID: phrase.utteranceID,
            isUncertain: transcript.isUncertain,
            modelID: transcript.modelID,
            usedFallback: transcript.usedFallback,
            elapsedMs: transcript.totalElapsedMs ?? transcript.workerElapsedMs ?? 0
          )
          self.liveTracker.absorbHistory(from: tracker)
          // Install the join candidate BEFORE delivering so acceptance commits audio+text together
          // (and rejection discards both).
          if mayGoOn, !committed {
            self.pendingJoin = (id: phrase.utteranceID, audio: phrase.audio, reconciliation: reconciliation)
          } else if !isAside {
            self.pendingJoin = nil
            self.joinedAudio.reset()
          }
          let deliveredText = committed ? finalText : displayText
          self.onTranscript?(transcript)
          if let record = self.utterances[phrase.utteranceID], let onFinalDelivery = self.onFinalDelivery {
            self.clearPartialDisplay(utteranceID: finalOutcome.final?.utteranceID ?? phrase.utteranceID)
            self.onFinalOutcome?(finalOutcome)
            if let final = finalOutcome.final { self.onFinalUpdate?(final) }
            for clause in finalOutcome.stableClauses {
              self.lastStableClause = clause
              self.onStableClause?(clause)
            }
            onFinalDelivery(finalOutcome, record, deliveredText)
          } else {
            self.emitFinalOutcome(finalOutcome, utteranceID: phrase.utteranceID)
            self.onText?(deliveredText)
          }
          if committed || !self.joinsPhrases {
            self.pendingJoin = nil
            self.joinedAudio.reset()
          }
        case .noSpeech, .cancelled:
          self.closeUtterance(phrase.utteranceID)
          self.onOver?(phrase.utteranceID)
          if case .noSpeech = outcome {
            self.clearPartialDisplay(utteranceID: phrase.utteranceID)
            self.onNothing?()
          } else if turn == self.generation {
            self.clearPartialDisplay(utteranceID: phrase.utteranceID)
            self.onNothing?()
          }
        case .failure(let message):
          self.closeUtterance(phrase.utteranceID)
          let safe = FailureDiagnostics.sanitize(message)
          self.onOver?(phrase.utteranceID)
          self.clearPartialDisplay(utteranceID: phrase.utteranceID)
          self.lastProblem = safe
          self.onProblem?(safe)
        }
      }
    }
    transcriptionTask = task
  }

  // MARK: - Pauses inside one request

  /// The next phrase to write down. When part of a request is kept already, everything the user
  /// added since comes at once: "for next … Friday" takes one pass and not one for each piece.
  /// `isAside` is a sound that does not belong to the request. It is written down by itself, so a
  /// "stop" from across the room still counts, but it can't change the request.
  /// A command that has run already is not part of it either, and ends it. `hadLiveWords` is about
  /// the first of the parts.
  private func nextPhrase() -> (phrase: PendingPhrase, isAside: Bool, hadLiveWords: Bool) {
    func one(isAside: Bool) -> (PendingPhrase, Bool, Bool) {
      let phrase = waiting.removeFirst()
      let ends = hasCommittedClause?(phrase.utteranceID) == true
      if ends { joinedAudio.reset() }
      return (phrase, isAside && !ends, utterances[phrase.utteranceID]?.hadLiveWords == true)
    }
    guard joinsPhrases, joinedAudio.durationSeconds > 0 else { return one(isAside: false) }
    var parts: [PendingPhrase] = []
    for phrase in waiting {
      if hasCommittedClause?(phrase.utteranceID) == true { break }
      if isMore(phrase.utteranceID, than: joinedAudio.loudnessDB) { parts.append(phrase) }
    }
    guard let last = parts.last else { return one(isAside: true) }
    waiting.removeAll { phrase in parts.contains { $0.utteranceID == phrase.utteranceID } }
    ensureUtterance(last.utteranceID)
    let records = parts.compactMap { utterances[$0.utteranceID] }
    let hadLiveWords = records.first?.hadLiveWords == true
    // The request is as loud as its loudest part. A last word said softly must not undo all of it.
    let loudness = (records.compactMap(\.loudnessDB) + [joinedAudio.loudnessDB].compactMap { $0 }).max()
    updateUtterance(last.utteranceID) { record in
      record.loudnessDB = loudness
      record.hadLiveWords = records.contains(where: \.hadLiveWords)
      record.voicedSeconds = records.reduce(0) { $0 + $1.voicedSeconds }
      record.loudnessAboveRoomDB = records.map(\.loudnessAboveRoomDB).max() ?? 0
      record.liveText = records.map(\.liveText).filter { !$0.isEmpty }.joined(separator: " ")
    }
    guard parts.count > 1 else { return (last, false, hadLiveWords) }
    for part in parts.dropLast() {
      closeUtterance(part.utteranceID)
      onOver?(part.utteranceID)
    }
    // Its own guesses are only about the last piece, so they are not compared with all of the text.
    var tracker = SpeechIncrementalTracker(config: incrementalConfig)
    tracker.beginUtterance(id: last.utteranceID)
    let whole = PendingPhrase(
      audio: parts.flatMap(\.audio), utteranceID: last.utteranceID, tracker: tracker)
    return (whole, false, hadLiveWords)
  }

  /// A first part that was closed when it was kept, as a phrase of its own again.
  private func phrase(standingFor transcript: SpeechTranscript, like id: UUID) -> PendingPhrase {
    let own = UUID()
    ensureUtterance(own)
    updateUtterance(own) { record in
      record.loudnessDB = joinedAudio.loudnessDB ?? utterances[id]?.loudnessDB
      record.hadLiveWords = true
      record.liveText = transcript.text
    }
    var tracker = SpeechIncrementalTracker(config: incrementalConfig)
    tracker.beginUtterance(id: own)
    return PendingPhrase(audio: [], utteranceID: own, tracker: tracker)
  }

  /// Whether a phrase can be more of what the user said before: somebody spoke, and not from
  /// further away. Key clicks and other people are written down for themselves, after the request.
  private func isMore(_ id: UUID, than loudness: Float?) -> Bool {
    guard let record = utterances[id] else { return true }
    if let loudness, let own = record.loudnessDB, own < loudness - HandsFreeGate.quietMarginDB {
      return false
    }
    return record.hadLiveWords || record.soundsSpoken || !usesLiveWords
  }

  /// Whether more of the request is waiting to be written down.
  private func goesOn(after id: UUID) -> Bool {
    let loudness = [utterances[id]?.loudnessDB, joinedAudio.loudnessDB].compactMap { $0 }.max()
    return waiting.prefix { hasCommittedClause?($0.utteranceID) != true }
      .contains { isMore($0.utteranceID, than: loudness) }
  }

  /// How long one request was held so far, over all of its pauses.
  private struct Hold {
    var turn = -1
    var end: ContinuousClock.Instant?
    var unsure = Duration.zero
    /// Live words understood some part of the request, so they would understand the rest.
    var hasLiveWords = false
    var isOver: Bool { end.map { $0 <= .now } ?? false }
  }

  private enum Speaker { case user, maybeUser, nobody }

  /// Who is heard after a pause. Live words tell, but they are known about half a second after
  /// they were said, so the newest sound may still be the user.
  private func speaker(after phrase: PendingPhrase, hasLiveWords: Bool) -> Speaker {
    let before = utterances[phrase.utteranceID]?.loudnessDB
    let isNear = { (loudness: Float?) -> Bool in
      guard let loudness, let before else { return true }
      return loudness >= before - HandsFreeGate.quietMarginDB
    }
    if segmenter.isSpeaking, !segmenter.startedSensitively, let id = segmenter.activeUtteranceID,
      id != phrase.utteranceID, isNear(segmenter.currentPhraseLoudnessDB)
    {
      if utterances[id]?.hadLiveWords == true { return .user }
      // Live words know one language. Where they did not understand the first part, a voice counts.
      if !hasLiveWords, segmenter.voicedSeconds >= 0.4 { return .user }
      if segmenter.speakingSeconds < Self.wordsAreLateSeconds { return .maybeUser }
    }
    let now = ContinuousClock.now
    let isUndecided = waiting.contains { other in
      guard let record = utterances[other.utteranceID], isNear(record.loudnessDB),
        let ended = outstandingPhrases.last(where: { $0.id == other.utteranceID })?.endedAt
      else { return false }
      // A loud room cuts one breath into pieces. The next piece begins a few frames after the last.
      let isClear = record.hadLiveWords || record.soundsSpoken || !usesLiveWords
      return ended.duration(to: now)
        < .seconds(isClear ? Self.nextPieceSeconds : Self.wordsAreLateSeconds)
    }
    return isUndecided ? .maybeUser : .nobody
  }

  /// Holds the text of a phrase while the user goes on after a pause, so that all of it becomes one
  /// request. Sounds that may still turn out to be noise hold it only for a moment.
  private func waitWhileUserGoesOn(
    after phrase: PendingPhrase, turn: Int, hold: inout Hold
  ) async {
    var last = ContinuousClock.now
    let end = hold.end ?? last + .seconds(Self.longestWaitForMoreSeconds)
    hold.end = end
    if utterances[phrase.utteranceID]?.hadLiveWords == true { hold.hasLiveWords = true }
    while turn == generation, joinsPhrases, last < end, !Task.isCancelled {
      let speaker = speaker(after: phrase, hasLiveWords: hold.hasLiveWords)
      if speaker == .nobody { return }
      if speaker == .maybeUser, hold.unsure >= .seconds(Self.wordsAreLateSeconds) { return }
      try? await Task.sleep(for: .milliseconds(20))
      let now = ContinuousClock.now
      if speaker == .maybeUser { hold.unsure += last.duration(to: now) }
      last = now
    }
  }

  private func emitFinalOutcome(_ outcome: SpeechFinalOutcome, utteranceID: UUID) {
    clearPartialDisplay(utteranceID: outcome.final?.utteranceID ?? utteranceID)
    onFinalOutcome?(outcome)
    if let final = outcome.final { onFinalUpdate?(final) }
    for clause in outcome.stableClauses {
      lastStableClause = clause
      onStableClause?(clause)
    }
  }

  private enum PhraseOutcome: Sendable {
    case success(SpeechTranscript)
    case noSpeech
    case cancelled
    case failure(String)

    var hasText: Bool {
      guard case .success(let transcript) = self else { return false }
      return !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  private func runTranscription(
    of audio: [Float], isEarly: Bool = false, languageOverride: String? = nil
  ) async -> PhraseOutcome {
    if !isEarly, let inFlight = inFlightEarlyTask {
      _ = await inFlight.value
    }
    // Work that was called off ends first. A task that was called off itself is in one of these
    // lists and must not wait for it; whoever comes next does.
    if Task.isCancelled { return .cancelled }
    let calledOff = transcriptionTasksToDrain + partialTasksToDrain
    transcriptionTasksToDrain = []
    partialTasksToDrain = []
    for pending in calledOff { await pending.value }
    let folder: URL
    let file: URL
    do {
      folder = try SpeechTempFiles.createPrivateDirectory(prefix: "WindwakeVoice")
      let wavData = SpeechSegmenter.wav(audio)
      file = try SpeechTempFiles.writePrivateWAV(wavData, in: folder, name: "phrase.wav")
      try SpeechWAVValidator.validateFile(at: file)
    } catch {
      return .failure(error.localizedDescription)
    }
    defer { SpeechTempFiles.removeIfPresent(folder) }

    let requestLang = languageOverride ?? language
    // One iterative busy-wait loop with one deadline; no recursion, no second WAV.
    let busyDeadline = ContinuousClock.now + .seconds(4)
    while true {
      if Task.isCancelled { return .cancelled }
      do {
        let transcript: SpeechTranscript
        if let injectedTranscriber {
          let modelID = selectedModelID ?? speech.selectedModelID ?? LocalSpeechService.defaultModelID
          transcript = try await injectedTranscriber.transcribe(
            wavURL: file,
            modelID: modelID,
            language: requestLang,
            timeout: .seconds(180)
          )
        } else {
          transcript = try await speech.transcribe(
            file,
            language: requestLang,
            modelID: selectedModelID
          )
        }
        if Task.isCancelled { return .cancelled }
        guard let text = understood(transcript.text) else { return .noSpeech }
        return .success(transcript.with(text: text))
      } catch is CancellationError {
        return .cancelled
      } catch SpeechError.cancelled {
        return .cancelled
      } catch SpeechError.noSpeech {
        return .noSpeech
      } catch SpeechError.busy {
        guard ContinuousClock.now < busyDeadline else {
          return .failure("Local speech is still finishing the previous phrase.")
        }
        try? await Task.sleep(for: .milliseconds(100))
      } catch {
        return .failure(error.localizedDescription)
      }
    }
  }
}
