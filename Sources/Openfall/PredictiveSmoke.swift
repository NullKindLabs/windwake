#if DEBUG
  import Foundation
  import OpenfallCore

  /// `--predictive-check`: when the final pass may begin before a phrase is over, and that a wrong
  /// guess never changes a word or runs two passes at once. The sound is made here and time is
  /// counted in samples. No window, no microphone, no model.
  @MainActor enum PredictiveSmoke {
    /// Each pass stays open until the check answers it, even one that was called off: like a real
    /// worker, it lets go only when it is done.
    private final class HeldTranscriber: SpeechTranscribing, @unchecked Sendable {
      private let lock = NSLock()
      private var open: [Int: CheckedContinuation<String, Never>] = [:]
      private var _calls = 0
      private var _calledOff: Set<Int> = []
      private var _most = 0
      var calls: Int { lock.withLock { _calls } }
      var calledOff: Set<Int> { lock.withLock { _calledOff } }
      /// The most passes that were open at the same time.
      var most: Int { lock.withLock { _most } }
      func isOpen(_ call: Int) -> Bool { lock.withLock { open[call] != nil } }

      func transcribe(
        wavURL: URL, modelID: String, language: String, timeout: Duration
      ) async throws -> SpeechTranscript {
        let call = lock.withLock { () -> Int in
          _calls += 1
          return _calls
        }
        let text = await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            lock.withLock {
              open[call] = continuation
              _most = max(_most, open.count)
            }
          }
        } onCancel: {
          lock.withLock { _ = _calledOff.insert(call) }
        }
        try Task.checkCancellation()
        return SpeechTranscript(
          text: text, modelID: modelID, requestedLanguage: language, detectedLanguage: "en",
          workerElapsedMs: 1, totalElapsedMs: 1, isUncertain: false, uncertaintyReasons: [])
      }

      func answer(_ call: Int, _ text: String) {
        let continuation = lock.withLock { open.removeValue(forKey: call) }
        continuation?.resume(returning: text)
      }
    }

    @MainActor private final class Ear {
      let mic: MicListener
      let model = HeldTranscriber()
      var delivered: [String] = []

      init(partials: Bool = false, isPatient: Bool = false, joins: Bool = true) {
        mic = MicListener(transcriber: model)
        mic.language = "en"
        mic.joinsPhrases = joins
        mic.isPatient = isPatient
        mic.pause = isPatient ? 1.2 : 0.65
        // Only the pause asks for a partial, so that the number of passes is known.
        mic.partialConfig = partials ? SpeechPartialConfig(intervalSeconds: 3) : .disabled
        mic.onFinalDelivery = { [weak self] _, _, text in self?.delivered.append(text) }
        mic.startWithoutMicrophone()
        quiet(50)
      }

      /// 20 ms each, as many at a time as the segmenter looks at.
      func hear(_ frames: Int, _ level: Float) {
        for frame in 0..<frames {
          // Softer for a moment now and then, like syllables: a steady tone counts as a fan. The last
          // five are loud, so the pause begins exactly where the sound ends.
          let part = (frames - 1 - frame) % 6 == 5 ? level * 0.25 : level
          mic.receive((0..<320).map { sin(Float(frame * 320 + $0) * 0.08) * part })
        }
      }
      func quiet(_ frames: Int) { hear(frames, 0.0005) }
      func speak(_ frames: Int = 50) { hear(frames, 0.12) }

      func words(_ text: String, confidence: Double?, heard: Double = 60) {
        guard let id = mic.activeUtteranceIDForCheck else { return }
        mic.simulateLiveUpdate(
          .init(utteranceID: id, text: text, heardSeconds: heard, minConfidence: confidence, isLast: false))
      }
      /// Speech whose words are known a little before it ends.
      func say(_ text: String, confidence: Double? = 0.95, heard: Double = 60) {
        speak(35)
        words(text, confidence: confidence, heard: heard)
        hear(15, 0.12)
      }

      var starts: [Double] { mic.earlyFinalStartsForCheck }
      func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
      }
      func opened(_ call: Int) async -> Bool { await wait { self.model.isOpen(call) } }
      /// Long enough for a pass that must not begin.
      func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
    }

    private static func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
      guard condition else {
        print("FAIL predictive:", name, detail())
        exit(1)
      }
      print("PASS", name)
    }

    private static func near(_ value: Double?, _ wanted: Double) -> Bool {
      value.map { abs($0 - wanted) < 0.011 } ?? false
    }

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--predictive-check") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      rules()
      await onsets()
      await finalText()
      await goingOn()
      await oneAtATime()
      print("PASS all predictive checks")
      exit(0)
    }

    private static func rules() {
      typealias Signs = MicListener.EarlyFinalSigns
      let settled = Signs(
        quietSeconds: 0.12, speakerQuietSeconds: 0.12, steadySeconds: 0.15, hasLiveWords: true,
        areWordsSettled: true)
      func start(_ change: (inout Signs) -> Void) -> MicListener.EarlyFinalStart? {
        var signs = settled
        change(&signs)
        return MicListener.earlyFinalStart(signs)
      }
      check(start { _ in } == .quiet, "settled words need little quiet")
      check(start { $0.quietSeconds = 0.10 } == nil, "but some")
      check(start { $0.speakerQuietSeconds = 0.10 } == nil, "of the speaker too")
      check(start { $0.steadySeconds = 0.1 } == nil, "new words wait")
      check(start { $0.areWordsSettled = false } == nil, "unsure words wait")
      check(start { $0.hasGoneOn = true } == nil, "no head start after a wrong guess")
      check(start { ($0.areWordsSettled, $0.quietSeconds) = (false, 0.2) } == .quiet, "any words start at 0.2 s")
      check(
        start { ($0.areWordsSettled, $0.quietSeconds, $0.speakerQuietSeconds, $0.steadySeconds) = (false, 0, 0.2, 0.2) }
          == .speakerQuiet, "a loud room goes by the speaker")
      check(
        start { ($0.areWordsSettled, $0.quietSeconds, $0.speakerQuietSeconds) = (false, 0, 0.5) } == nil,
        "and by steady words")
      let wordless = Signs(quietSeconds: 0.26, speakerQuietSeconds: 0.26, soundsSpoken: true)
      check(MicListener.earlyFinalStart(wordless) == .quiet, "a voice without live words starts")
      check(
        MicListener.earlyFinalStart(Signs(quietSeconds: 1, speakerQuietSeconds: 1)) == nil,
        "a noise without live words does not")
      check(
        MicListener.earlyFinalStart(Signs(speakerQuietSeconds: 1, steadySeconds: 1, soundsSpoken: true)) == nil,
        "nor a voice in a loud room without live words")
      check(
        MicListener.earlyFinalStart(Signs(quietSeconds: 0.3, soundsSpoken: true, isPatient: true)) == nil,
        "a patient phrase leaves time for the partial")
    }

    private static func onsets() async {
      func onset(_ ear: Ear, _ prepare: (Ear) -> Void) -> Double? {
        prepare(ear)
        ear.quiet(28)
        let first = ear.starts.first
        ear.mic.stop()
        return first
      }
      let sure = onset(Ear()) { $0.say("Compare train tickets") }
      check(near(sure, 0.12), "sure words start after 0.12 s", "\(String(describing: sure))")
      let unsure = onset(Ear()) { $0.say("Compare train tickets", confidence: 0.5) }
      check(near(unsure, 0.2), "unsure words after 0.2 s", "\(String(describing: unsure))")
      let unknown = onset(Ear()) { $0.say("Compare train tickets", confidence: nil) }
      check(near(unknown, 0.2), "unmeasured words too", "\(String(describing: unknown))")
      let half = onset(Ear()) { $0.say("Open the") }
      check(near(half, 0.2), "half a request too", "\(String(describing: half))")
      let late = onset(Ear()) { $0.say("Compare train tickets", heard: 0.3) }
      check(near(late, 0.2), "words that are behind too", "\(String(describing: late))")
      let wordless = onset(Ear()) { $0.speak() }
      check(near(wordless, 0.26), "no words after 0.26 s", "\(String(describing: wordless))")
      let short = onset(Ear()) { $0.speak(12) }
      check(short == nil, "a short sound never", "\(String(describing: short))")
      let idle = onset(Ear(joins: false)) { $0.speak() }
      check(idle == nil, "waiting for the name never", "\(String(describing: idle))")
      let patient = Ear(isPatient: true)
      patient.speak()
      patient.quiet(40)
      check(near(patient.starts.first, 0.6), "patient after 0.6 s", "\(patient.starts)")
      patient.mic.stop()
    }

    private static func finalText() async {
      do {
        let ear = Ear()
        ear.say("Compare plain tickets")
        ear.quiet(20)
        check(await ear.opened(1), "the pass runs before the phrase is over")
        ear.model.answer(1, "Compare train tickets")
        await ear.settle()
        check(ear.mic.activeUtteranceIDForCheck != nil && ear.delivered.isEmpty, "nothing is delivered before that")
        ear.quiet(40)
        check(await ear.wait { !ear.delivered.isEmpty }, "the text comes at the end")
        await ear.settle()
        check(
          ear.delivered == ["Compare train tickets"] && ear.model.calls == 1,
          "once, from one pass, and not from the live words", "\(ear.delivered) \(ear.model.calls)")
        ear.mic.stop()
      }
      do {
        let ear = Ear()
        ear.speak()
        ear.quiet(60)
        check(await ear.opened(1), "without live words the end waits for the same pass")
        ear.model.answer(1, "Compara los trenes")
        check(await ear.wait { !ear.delivered.isEmpty }, "and takes it")
        await ear.settle()
        check(ear.delivered == ["Compara los trenes"] && ear.model.calls == 1, "once")
        ear.mic.stop()
      }
      do {
        // The last "t" of a word comes after a short silence. It is too short to end the pause.
        let ear = Ear()
        ear.say("Compare train tickets")
        ear.quiet(6)
        check(await ear.opened(1) && ear.starts.count == 1, "a pass begins before the last sound")
        ear.hear(2, 0.12)
        check(ear.mic.earlyFinalsDroppedForCheck == 1, "a last sound makes it old")
        check(await ear.wait { ear.model.calledOff == [1] }, "and calls it off")
        ear.model.answer(1, "wrong")
        await ear.settle()
        ear.quiet(20)
        check(await ear.opened(2), "another pass has it")
        ear.model.answer(2, "Compare train tickets")
        ear.quiet(40)
        check(await ear.wait { !ear.delivered.isEmpty }, "and is delivered")
        await ear.settle()
        check(ear.delivered == ["Compare train tickets"] && ear.model.calls == 2 && ear.model.most == 1, "alone")
        ear.mic.stop()
      }
    }

    private static func goingOn() async {
      let whole = "Compare train tickets for next Friday"
      do {
        let ear = Ear()
        ear.say("Compare train tickets")
        ear.quiet(15)
        check(await ear.opened(1), "a pass begins in the pause")
        ear.speak(10)
        check(await ear.wait { ear.model.calledOff == [1] }, "going on calls it off")
        ear.words(whole, confidence: 0.95)
        ear.speak(35)
        ear.quiet(15)
        await ear.settle()
        check(ear.model.calls == 1, "the next pass waits until the worker lets go")
        ear.model.answer(1, "Compare train tickets")
        await ear.settle()
        ear.quiet(1)
        check(await ear.opened(2), "and then begins in the same pause")
        ear.model.answer(2, whole)
        ear.quiet(40)
        check(await ear.wait { !ear.delivered.isEmpty }, "the text comes at the end of it all")
        await ear.settle()
        check(
          ear.delivered == [whole] && ear.model.calls == 2 && ear.model.most == 1,
          "whole, once, one pass at a time", "\(ear.delivered) \(ear.model.calls) \(ear.model.most)")
        ear.mic.stop()
      }
      do {
        let ear = Ear()
        ear.say("Compare train tickets")
        ear.quiet(15)
        check(await ear.opened(1), "a pass begins again")
        ear.speak(50)
        ear.quiet(50)
        await ear.settle()
        check(ear.model.calls == 1 && ear.delivered.isEmpty, "the final pass waits for the one called off")
        ear.model.answer(1, "Compare train tickets")
        check(await ear.opened(2), "then it runs")
        ear.model.answer(2, whole)
        check(await ear.wait { !ear.delivered.isEmpty }, "and is delivered")
        await ear.settle()
        check(ear.delivered == [whole] && ear.model.calls == 2 && ear.model.most == 1, "with all the words")
        ear.mic.stop()
      }
      do {
        let ear = Ear()
        ear.say("Compare train tickets")
        ear.quiet(15)
        check(await ear.opened(1) && near(ear.starts.first, 0.12), "the first pause gets a head start")
        ear.speak(20)
        ear.model.answer(1, "Compare train tickets")
        await ear.settle()
        ear.words(whole, confidence: 0.95)
        ear.speak(30)
        ear.quiet(20)
        check(ear.starts.count == 2 && near(ear.starts.last, 0.2), "after going on the next gets none", "\(ear.starts)")
        ear.mic.forget()
        if await ear.opened(2) { ear.model.answer(2, whole) }
        ear.mic.stop()
      }
    }

    private static func oneAtATime() async {
      do {
        let ear = Ear()
        ear.say("Compare train tickets")
        ear.quiet(15)
        check(await ear.opened(1), "a pass begins before all is forgotten")
        ear.mic.forget()
        check(await ear.wait { ear.model.calledOff == [1] }, "forgetting calls it off")
        ear.quiet(40)
        await ear.settle()
        check(ear.model.calls == 1, "what comes next waits for it")
        ear.model.answer(1, "Compare train tickets")
        check(await ear.opened(2), "and then runs")
        ear.model.answer(2, "Open Notes")
        check(await ear.wait { !ear.delivered.isEmpty }, "and is delivered")
        check(ear.delivered == ["Open Notes"] && ear.model.most == 1, "alone")
        ear.mic.stop()
      }
      do {
        // A phrase that is over keeps its pass, whoever speaks next.
        let ear = Ear(joins: false)
        ear.say("Compare train tickets")
        ear.quiet(50)
        ear.speak(30)
        check(await ear.opened(1), "the next phrase begins while the pass runs")
        ear.quiet(5)
        ear.speak(10)
        await ear.settle()
        check(ear.model.calledOff.isEmpty && ear.mic.earlyFinalsDroppedForCheck == 0, "it does not call it off")
        ear.model.answer(1, "Compare train tickets")
        check(await ear.wait { !ear.delivered.isEmpty }, "the first text is delivered")
        check(ear.delivered == ["Compare train tickets"] && ear.model.calls == 1, "from its own pass")
        ear.mic.stop()
      }
      do {
        let ear = Ear(partials: true)
        ear.speak()
        ear.quiet(25)
        check(await ear.opened(1) && ear.starts.count == 1, "without live words the pass comes before the partial")
        await ear.settle()
        check(ear.model.calls == 1, "the partial waits for it")
        ear.speak(10)
        check(await ear.wait { ear.model.calledOff == [1] }, "going on calls the pass off")
        ear.model.answer(1, "Compare")
        check(await ear.opened(2), "then the partial runs")
        check(ear.model.most == 1, "never both")
        ear.model.answer(2, "Compare")
        ear.mic.stop()
      }
    }
  }
#endif
