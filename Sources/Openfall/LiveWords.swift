import AVFoundation
import CoreMedia
import Foundation
import OpenfallCore
import Speech

/// The words of a phrase while it is still being said, from the recognizer that is part of macOS. It
/// runs on this Mac and streams, so words are there about half a second after they were said. The
/// local Whisper model still writes the final text; this only lets Windwake begin before that.
@MainActor final class LiveWords {
  struct Update {
    let utteranceID: UUID
    var text: String
    /// How far into the phrase the words reach.
    let heardSeconds: Double
    /// Lowest per-word confidence reported by macOS (`transcriptionConfidence`), or nil if absent.
    var minConfidence: Double? = nil
    /// The phrase is over and nothing more will come.
    let isLast: Bool
  }

  /// Names to expect, such as those of the installed apps.
  var vocabulary: () -> [String] = { [] }
  var onUpdate: ((Update) -> Void)?
  /// Off in checks that bring their own words.
  var isOn = true

  private var spare: Session?
  private var current: Session?
  private var warming: Task<Void, Never>?
  private var epoch = 0
  private var isMissing = false
  /// Whether the recognizer being made is still wanted when it is ready.
  private var isWanted = false

  /// The phrase being followed right now.
  var utteranceID: UUID? { current?.id }
  var hasWords: Bool { current?.hasWords == true }
  /// The next phrase can be followed from its first word.
  var isReady: Bool { spare != nil }
  /// Primary ISO language code of the active/warm live recognizer (e.g. `"en"`).
  var languageCode: String? { current?.languageCode ?? spare?.languageCode }

  /// Gets the next phrase's recognizer ready, so that its first word is not late.
  func warm() {
    guard isOn, !isMissing else { return }
    isWanted = true
    guard spare == nil, warming == nil else { return }
    let words = Array(vocabulary().prefix(400))
    warming = Task { [weak self] in
      let session = await Session.make(vocabulary: words)
      guard let self else { return }
      self.warming = nil
      guard let session else { return self.isMissing = true }
      // The microphone may have been turned off meanwhile.
      if self.isWanted { self.spare = session } else { session.cancel() }
    }
  }

  /// Follows a new phrase. False when the recognizer is not there, or not ready yet.
  func begin(_ id: UUID) -> Bool {
    guard isOn, let session = spare else {
      warm()
      return false
    }
    spare = nil
    current?.cancel()
    current = session
    let started = epoch
    session.start(id) { [weak self, weak session] update in
      guard let self, self.epoch == started else { return }
      self.onUpdate?(update)
      if update.isLast, self.current === session { self.current = nil }
    }
    return true
  }

  func feed(_ samples: [Float]) { current?.feed(samples) }

  /// The user paused: whatever was said so far is written down now, not when more has been heard.
  func settle() { current?.settle() }

  /// The phrase is over; its last words follow with `isLast`.
  func finish() {
    current?.finish()
    current = nil
    warm()
  }

  /// Forgets the phrase. Nothing of it is told any more.
  func cancel() {
    epoch += 1
    current?.cancel()
    current = nil
  }

  /// The microphone is off: gives the memory back.
  func rest() {
    cancel()
    isWanted = false
    spare?.cancel()
    spare = nil
  }

  // MARK: One phrase

  @MainActor private final class Session {
    let languageCode: String
    private let analyzer: SpeechAnalyzer
    private let ears: Ears
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let format: AVAudioFormat
    private(set) var id: UUID?
    private(set) var hasWords = false
    private var fed: Int64 = 0
    private var final = ""
    private var finalEnd = 0.0
    private var finalMinConfidence: Double?
    private var finalHasWords = false
    private var reader: Task<Void, Never>?
    private var isSettling = false
    private var isOver = false

    private init(
      languageCode: String,
      analyzer: SpeechAnalyzer, ears: Ears,
      input: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat
    ) {
      self.languageCode = languageCode
      self.analyzer = analyzer
      self.ears = ears
      self.input = input
      self.format = format
    }

    /// The recognizers of macOS. The one for dictation gives each word about half a second after it
    /// was said; the other one waits for more than a second and only steps in without it.
    private enum Ears {
      case dictation(DictationTranscriber)
      case transcription(SpeechTranscriber)

      var module: any SpeechModule {
        switch self {
        case .dictation(let module): return module
        case .transcription(let module): return module
        }
      }

      func read(
        _ take: @MainActor (_ text: AttributedString, _ end: CMTime, _ isFinal: Bool) -> Bool
      ) async throws {
        switch self {
        case .dictation(let module):
          for try await result in module.results {
            guard await take(result.text, result.range.end, result.isFinal) else {
              return
            }
          }
        case .transcription(let module):
          for try await result in module.results {
            guard await take(result.text, result.range.end, result.isFinal) else {
              return
            }
          }
        }
      }

      /// English as the user speaks it, because the steps that run at once are read in English.
      static func all() async -> [(ears: Ears, locale: Locale)] {
        let own = ([Locale.current.identifier] + Locale.preferredLanguages)
          .map(Locale.init(identifier:))
        let english = own.first { $0.language.languageCode?.identifier == "en" }
        let wanted = [english, Locale(identifier: "en_US")].compactMap { $0 }
        var result: [(Ears, Locale)] = []
        for locale in wanted {
          guard let known = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            continue
          }
          result.append(
            (.dictation(
              DictationTranscriber(
                locale: known, contentHints: [.shortForm], transcriptionOptions: [],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [.transcriptionConfidence])),
              known))
          break
        }
        guard SpeechTranscriber.isAvailable else { return result }
        for locale in wanted {
          guard let known = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            continue
          }
          result.append(
            (.transcription(
              SpeechTranscriber(
                locale: known, transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.transcriptionConfidence])), known))
          break
        }
        return result
      }
    }

    /// One that is on this Mac already, else the first one, which macOS then fetches once from Apple.
    private static func pick() async throws -> (ears: Ears, locale: Locale)? {
      let all = await Ears.all()
      for (ears, locale) in all {
        // Only a reserved language counts as installed.
        if await !AssetInventory.reservedLocales.contains(where: { $0.identifier == locale.identifier }) {
          _ = try? await AssetInventory.reserve(locale: locale)
        }
        if await AssetInventory.status(forModules: [ears.module]) == .installed {
          return (ears, locale)
        }
      }
      guard let first = all.first,
        let request = try await AssetInventory.assetInstallationRequest(supporting: [first.ears.module])
      else { return nil }
      try await request.downloadAndInstall()
      return first
    }

    static func make(vocabulary: [String]) async -> Session? {
      do {
        guard let picked = try await pick(),
          let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [picked.ears.module]),
          format.sampleRate == Double(SpeechSegmenter.sampleRate), format.channelCount == 1,
          format.commonFormat == .pcmFormatInt16
        else { return nil }
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(
          modules: [picked.ears.module],
          options: .init(priority: .userInitiated, modelRetention: .lingering))
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary
        try await analyzer.setContext(context)
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)
        let code = picked.locale.language.languageCode?.identifier.lowercased() ?? "en"
        return Session(languageCode: code, analyzer: analyzer, ears: picked.ears, input: input, format: format)
      } catch {
        return nil
      }
    }

    func start(_ id: UUID, tell: @escaping @MainActor (Update) -> Void) {
      self.id = id
      let ears = ears
      reader = Task { [weak self] in
        try? await ears.read { text, end, isFinal in
          guard let self else { return false }
          self.take(text, end: end, isFinal: isFinal, id: id, tell: tell)
          return true
        }
        guard let self, !Task.isCancelled else { return }
        tell(
          Update(
            utteranceID: id, text: self.final, heardSeconds: self.finalEnd,
            minConfidence: self.finalMinConfidence, isLast: true))
      }
    }

    /// Lowest per-word confidence across all alphanumeric runs. Returns `nil` if ANY word is
    /// missing a confidence value so callers never treat unmeasured words as confident.
    private static func lowestConfidence(in attributed: AttributedString) -> Double? {
      var lowest: Double?
      var sawWord = false
      for run in attributed.runs {
        let slice = attributed[run.range]
        guard slice.characters.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
        sawWord = true
        guard let value = run[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self],
          value.isFinite
        else {
          return nil
        }
        lowest = lowest.map { min($0, value) } ?? value
      }
      return sawWord ? lowest : nil
    }

    private func take(
      _ attributed: AttributedString, end: CMTime, isFinal: Bool, id: UUID,
      tell: @MainActor (Update) -> Void
    ) {
      let text = String(attributed.characters)
      let seconds = end.isNumeric ? end.seconds : finalEnd
      let pieceHasWords = text.contains(where: { $0.isLetter || $0.isNumber })
      let pieceConfidence = Self.lowestConfidence(in: attributed)
      // Once any non-empty piece has no confidence value, the whole transcript is unknown (nil);
      // it must never inherit confidence from an earlier or later piece.
      let wholeConfidence: Double? = {
        guard pieceHasWords else { return finalMinConfidence }
        guard finalHasWords else { return pieceConfidence }
        guard let a = finalMinConfidence, let b = pieceConfidence else { return nil }
        return min(a, b)
      }()
      // A final piece replaces what was guessed for it; the next guess comes after it.
      let isApart = final.isEmpty || final.last?.isWhitespace == true || text.first?.isWhitespace == true
      let whole = final + (isApart ? "" : " ") + text
      if isFinal {
        final = whole
        finalEnd = max(finalEnd, seconds)
        finalMinConfidence = wholeConfidence
        finalHasWords = finalHasWords || pieceHasWords
      }
      guard whole.contains(where: \.isLetter) else { return }
      hasWords = true
      tell(
        Update(
          utteranceID: id, text: whole, heardSeconds: seconds,
          minConfidence: wholeConfidence, isLast: false))
    }

    func feed(_ samples: [Float]) {
      guard !samples.isEmpty,
        let buffer = AVAudioPCMBuffer(
          pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
        let data = buffer.int16ChannelData?[0]
      else { return }
      buffer.frameLength = AVAudioFrameCount(samples.count)
      for (index, sample) in samples.enumerated() {
        data[index] = Int16(max(-1, min(1, sample.isFinite ? sample : 0)) * 32767)
      }
      fed += Int64(samples.count)
      input.yield(AnalyzerInput(buffer: buffer))
    }

    func settle() {
      guard !isSettling, !isOver, fed > 0 else { return }
      isSettling = true
      let now = CMTime(value: fed, timescale: CMTimeScale(SpeechSegmenter.sampleRate))
      Task { [weak self, analyzer] in
        try? await analyzer.finalize(through: now)
        self?.isSettling = false
      }
    }

    func finish() {
      isOver = true
      input.finish()
      // Kept alive by this task until the last words are there.
      Task { [self] in
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await reader?.value
      }
    }

    func cancel() {
      isOver = true
      reader?.cancel()
      input.finish()
      Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }
  }
}
