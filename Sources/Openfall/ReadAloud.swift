import AVFoundation
import NaturalLanguage
import OpenfallCore

/// Reads the answer to a spoken request with a voice of macOS. Off until the user wants it, and
/// nothing is loaded before the first answer.
@MainActor final class ReadAloud: NSObject, AVSpeechSynthesizerDelegate {
  static let shared = ReadAloud()
  static let key = "windwake.readsAloud"

  private var synthesizer: AVSpeechSynthesizer?
  private var voice: OwnVoice?
  private var isReading = false
  /// The answer being read: the end of an earlier one must not count as its end.
  private var reading: ObjectIdentifier?
  private var quietAt: ContinuousClock.Instant?

  func read(_ answer: String) {
    guard UserDefaults.standard.bool(forKey: Self.key) else { return }
    let text = Self.plain(answer)
    guard !text.isEmpty else { return }
    stop()
    let synthesizer = synthesizer ?? AVSpeechSynthesizer()
    self.synthesizer = synthesizer
    synthesizer.delegate = self
    let utterance = AVSpeechUtterance(string: text)
    if let language = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue,
      Locale.current.language.languageCode?.identifier != language
    {
      utterance.voice = AVSpeechSynthesisVoice(language: language)
    }
    voice = OwnVoice(reading: text)
    isReading = true
    reading = ObjectIdentifier(utterance)
    synthesizer.speak(utterance)
  }

  func stop() {
    guard isReading else { return }
    isReading = false
    quietAt = .now
    synthesizer?.stopSpeaking(at: .immediate)
  }

  /// True for what the microphone heard of the answer being read. As soon as the user says something
  /// of their own, reading stops.
  func isOwnVoice(_ heard: String) -> Bool {
    guard let voice else { return false }
    // The words of the last sentence come a moment after it was read.
    if !isReading, let quietAt, quietAt.duration(to: .now) > .seconds(4) {
      self.voice = nil
      return false
    }
    if SpeechSegmenter.isExactStopOrCancel(heard) || SpeechSegmenter.isExplicitEndStop(heard) {
      stop()
      return false
    }
    if voice.isEcho(heard) { return true }
    stop()
    return false
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    let done = ObjectIdentifier(utterance)
    Task { @MainActor in
      guard self.reading == done else { return }
      self.isReading = false
      self.quietAt = .now
    }
  }

  /// Without marks and addresses, which nobody wants to hear, and no longer than a minute or so.
  static func plain(_ answer: String) -> String {
    let text = answer
      .replacing(/\[([^\]]+)\]\([^)]*\)/) { String($0.output.1) }
      .replacing(/https?:\/\/\S+/, with: "")
      .replacing(/[*_`#>|]+/, with: "")
    guard text.count > 900 else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    let start = text.prefix(900)
    let end = start.lastIndex { ".!?\n".contains($0) } ?? start.lastIndex(of: " ") ?? start.endIndex
    return String(start[..<end])
  }
}
