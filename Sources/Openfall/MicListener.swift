@preconcurrency import AVFoundation
import Foundation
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
  /// What was said so far, for steps that need no model. Told again when the speaker goes quiet.
  @ObservationIgnored var onLive: ((LiveHearing) -> Void)?
  struct LiveHearing {
    let utteranceID: UUID
    let text: String
    /// How long the speaker has been quiet, once all their words are in `text`; zero until then.
    let quietSeconds: Double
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
  @ObservationIgnored private var liveFed = 0
  @ObservationIgnored private var liveGivenUp: UUID?
  @ObservationIgnored private var liveRevision = 0
  @ObservationIgnored private var liveUpdate: LiveWords.Update?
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
    let audio: [Float]
    let quiet: Double
    /// `SpeechSegmenter.pausesEnded` then: anything heard since makes this text old.
    let pausesEnded: Int
    var isOld = false
    let language: String?
    let modelID: String?
    let task: Task<PhraseOutcome, Never>
  }
  @ObservationIgnored private var earlyFinal: EarlyFinal?
  /// Someone spoke since the last early pass began, so another one can be worth it.
  @ObservationIgnored private var mayFinishEarly = true
  /// One at a time, however often the user pauses.
  @ObservationIgnored private var isFinishingEarly = false
  static let earlyFinalSeconds = 0.2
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
    forget()
    close()
    segmenter.reset()
    live.rest()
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
    return SpeechSegmenter(
      pause: pause,
      partialConfig: config,
      naturalPause: naturalPause,
      fastStopMaxSpeechSeconds: fastStopMaxSpeechSeconds
    )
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
    let format = engine.inputNode.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0,
      let stream = Self.tap(engine.inputNode, format)
    else { throw Problem("No microphone") }
    engine.prepare()
    try engine.start()
    self.engine = engine
    isStartingAudio = false
    isCapturing = true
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
        handleSpeechDropped()
      }
    }
    feedLive()
    startEarlyFinalIfQuiet()
  }

  // MARK: - Early Final Pass

  private func startEarlyFinalIfQuiet() {
    let quiet = segmenter.quietSeconds
    if quiet == 0 { mayFinishEarly = true }
    // Only where macOS brings the words meanwhile; elsewhere the model is busy with those.
    guard quiet >= Self.earlyFinalSeconds, mayFinishEarly, !isFinishingEarly,
      let id = segmenter.activeUtteranceID, live.utteranceID == id, live.hasWords,
      transcriptionTask == nil, waiting.isEmpty, partialWorkerTask == nil
    else { return }
    mayFinishEarly = false
    let phrase = segmenter.phrase(after: 0)
    var joined = joinedAudio
    let audio = joinsPhrases ? joined.appendAudio(phrase) : phrase
    let task = Task { @MainActor [weak self] in await self?.runTranscription(of: audio) ?? .cancelled }
    earlyFinal = EarlyFinal(
      audio: audio, quiet: quiet, pausesEnded: segmenter.pausesEnded, language: language, modelID: selectedModelID, task: task)
    isFinishingEarly = true
    Task { @MainActor [weak self] in
      _ = await task.value
      self?.isFinishingEarly = false
    }
  }

  /// The words of the early pass, if `audio` is the same speech with more quiet after it.
  private func takeEarlyFinal(for audio: [Float]) async -> PhraseOutcome? {
    guard let early = earlyFinal else { return nil }
    earlyFinal = nil
    // One worker does all: whatever it has begun has to end first.
    let outcome = await early.task.value
    guard !early.isOld, early.language == language, early.modelID == selectedModelID,
      SpeechSegmenter.onlyAddsQuiet(audio, to: early.audio, quiet: early.quiet),
      case .success = outcome
    else { return nil }
    return outcome
  }

  // MARK: - Live Words

  private func beginLive(_ id: UUID) {
    liveFed = 0
    liveRevision = 0
    liveUpdate = nil
    liveQuietStage = 0
    if usesLiveWords { _ = live.begin(id) }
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
    if live.hasWords || audio.elapsedSpeechSeconds < 3 { return true }
    live.cancel()
    liveGivenUp = audio.utteranceID
    return false
  }

  private func liveWordsChanged(_ update: LiveWords.Update) {
    guard !update.isLast else {
      let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty {
        onLive?(
          LiveHearing(
            utteranceID: update.utteranceID, text: text, quietSeconds: Self.sureSeconds, isLast: true))
      }
      return
    }
    guard update.utteranceID == segmenter.activeUtteranceID, isOn else { return }
    if liveUtteranceID != update.utteranceID {
      liveUtteranceID = update.utteranceID
      liveTracker.beginUtterance(id: update.utteranceID)
    }
    liveUpdate = update
    tellLive()
    liveRevision += 1
    let quiet = liveQuiet
    let outcome = liveTracker.ingestPartial(
      update.text, utteranceID: update.utteranceID, revision: liveRevision,
      modelID: "Apple", trailingSilenceSeconds: quiet, pauseProfile: activeIncrementalProfile)
    deliver(outcome, text: update.text, isUncertain: false)
  }

  /// Zero while words are still on their way.
  private var liveQuiet: Double {
    guard let liveUpdate else { return 0 }
    let spoken = Double(liveFed) / Double(SpeechSegmenter.sampleRate) - segmenter.quietSeconds
    return liveUpdate.heardSeconds >= spoken - 0.25 ? segmenter.quietSeconds : 0
  }

  private func tellLive() {
    guard let liveUpdate else { return }
    onLive?(
      LiveHearing(
        utteranceID: liveUpdate.utteranceID, text: liveUpdate.text, quietSeconds: liveQuiet,
        isLast: false))
  }

  // MARK: - Incremental Speech Handling

  private func handleSpeechStarted(utteranceID: UUID) {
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
    let utteranceID = liveUtteranceID ?? UUID()
    let trackerSnapshot = liveTracker
    let hadPartialWork = partialWorkerTask != nil || pendingPartial != nil
    liveTracker.reset()
    liveUtteranceID = nil
    finalPipelineActive = true
    cancelPartialPipeline()
    if hadPartialWork {
      SpeechWorkerMetrics.shared.recordFinalPrioritized()
    }
    phraseEndedAt = .now
    if let early = earlyFinal, early.pausesEnded != segmenter.pausesEnded { earlyFinal?.isOld = true }
    waiting.append(PendingPhrase(audio: phrase, utteranceID: utteranceID, tracker: trackerSnapshot))
    startFinalPipelineIfNeeded()
  }

  private func handleSpeechDropped() {
    earlyFinal = nil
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
    guard !finalPipelineActive, partialWorkerTask == nil, let audio = pendingPartial else { return }
    pendingPartial = nil
    let token = UUID()
    partialWorkerToken = token
    let sessionID = session
    let epoch = partialEpoch
    isPartialTranscribing = true
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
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
    // A window that no longer starts with the first word would read like another request.
    if !audio.isBoundedWindow, !result.transcript.isUncertain, !outcome.ignoredStale {
      onLive?(
        LiveHearing(
          utteranceID: audio.utteranceID, text: result.transcript.text,
          quietSeconds: audio.trailingSilenceSeconds, isLast: false))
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
      guard !Task.isCancelled else { return nil }
      let elapsedMs = UInt64(max(0, (ContinuousClock.now - started) / .milliseconds(1)))
      return PartialDecodeResult(
        transcript: transcript,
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
    earlyFinal = nil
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
    liveUtteranceID = nil
    latestPartialRevision = 0
    latestPartialUtteranceID = nil
    liveTracker.reset(clearHistory: true)
    live.cancel()
    liveUpdate = nil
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
      let pendingTranscriptions = self.transcriptionTasksToDrain
      self.transcriptionTasksToDrain = []
      for pending in pendingTranscriptions { await pending.value }
      let pendingPartials = self.partialTasksToDrain
      self.partialTasksToDrain = []
      for pending in pendingPartials { await pending.value }

      while self.session == id, self.transcriptionToken == token, !Task.isCancelled,
        !self.waiting.isEmpty
      {
        let turn = self.generation
        // Process one phrase per utterance so its tracker snapshot matches its own text and
        // queued phrases never merge into a false correction. Joined audio still accumulates
        // across phrases through the bounded buffer below.
        let phrase = self.waiting.removeFirst()
        let useJoin = self.joinsPhrases
        let priorKeptText: String
        let audio: [Float]
        if useJoin {
          priorKeptText = self.joinedAudio.text
          audio = self.joinedAudio.appendAudio(phrase.audio)
        } else {
          priorKeptText = ""
          self.joinedAudio.reset()
          audio = phrase.audio
        }
        let outcome: PhraseOutcome
        if let early = await self.takeEarlyFinal(for: audio) {
          outcome = early
        } else {
          guard self.session == id, self.transcriptionToken == token, !Task.isCancelled else {
            return
          }
          outcome = await self.runTranscription(of: audio)
        }
        guard self.session == id, self.transcriptionToken == token, !Task.isCancelled else {
          return
        }
        guard turn == self.generation else { continue }
        switch outcome {
        case .success(let transcript):
          let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else {
            self.clearPartialDisplay(utteranceID: phrase.utteranceID)
            self.onNothing?()
            continue
          }
          let reconciliation = SpeechTranscriptReconciliation.reconcileJoined(
            transcriptText: text,
            previouslyKeptText: useJoin ? priorKeptText : ""
          )
          let finalText = reconciliation.trackerInput
          let displayText = reconciliation.displayText
          let committed = self.hasCommittedClause?(phrase.utteranceID) == true
          if useJoin, self.joinsPhrases, !self.waiting.isEmpty, !committed {
            // Another phrase of this joined request is already queued. Keep the reconciled
            // full text and let the next combined decode emit one final outcome + onText pair,
            // so a deferred final transcript never loses its pending dedup decision.
            self.joinedAudio.record(reconciliation)
            self.onTranscript?(transcript)
            continue
          }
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
          self.emitFinalOutcome(finalOutcome, utteranceID: phrase.utteranceID)
          if useJoin, !committed {
            self.joinedAudio.record(reconciliation)
          } else {
            self.joinedAudio.reset()
          }
          self.onTranscript?(transcript)
          // Consume the dedup decision before a queued phrase can replace it.
          if committed { self.onText?(finalText) }
          else if self.waiting.isEmpty || !self.joinsPhrases { self.onText?(displayText) }
          // The name may just have opened the bar; then this phrase is the start of a request.
          if committed || !self.joinsPhrases {
            self.joinedAudio.reset()
          }
        case .noSpeech, .cancelled:
          if case .noSpeech = outcome {
            self.clearPartialDisplay(utteranceID: phrase.utteranceID)
            self.onNothing?()
          }
        case .failure(let message):
          let safe = FailureDiagnostics.sanitize(message)
          self.clearPartialDisplay(utteranceID: phrase.utteranceID)
          self.lastProblem = safe
          self.onProblem?(safe)
        }
      }
    }
    transcriptionTask = task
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
  }

  private func runTranscription(of audio: [Float]) async -> PhraseOutcome {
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

    do {
      let transcript: SpeechTranscript
      if let injectedTranscriber {
        let modelID = selectedModelID ?? speech.selectedModelID ?? LocalSpeechService.defaultModelID
        transcript = try await injectedTranscriber.transcribe(
          wavURL: file,
          modelID: modelID,
          language: language,
          timeout: .seconds(180)
        )
      } else {
        transcript = try await speech.transcribe(
          file,
          language: language,
          modelID: selectedModelID
        )
      }
      if Task.isCancelled { return .cancelled }
      return .success(transcript)
    } catch is CancellationError {
      return .cancelled
    } catch SpeechError.cancelled {
      return .cancelled
    } catch SpeechError.noSpeech {
      return .noSpeech
    } catch {
      return .failure(error.localizedDescription)
    }
  }
}
