#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore

  /// `--voice-order-check`: drives the real `QuickBar` + `MicListener` production callbacks with
  /// scripted utterances, live words, audio samples, and finals. No window, no mic, no model, no apps.
  @MainActor enum VoiceOrderSmoke {
    private final class StubWorld: AgentWorld {
      func resolveApp(_ name: String) -> String? { name }
      func observe() async throws -> ScreenState {
        ScreenState(app: "Notes", window: "Inbox", lines: [])
      }
      func perform(_ step: AgentStep, on screen: ScreenState) async throws {}
    }

    private final class CountingTranscriber: SpeechTranscribing, @unchecked Sendable {
      let lock = NSLock()
      private var _calls = 0
      var calls: Int { lock.withLock { _calls } }
      func transcribe(
        wavURL: URL, modelID: String, language: String, timeout: Duration
      ) async throws -> SpeechTranscript {
        lock.withLock { _calls += 1 }
        return SpeechTranscript(
          text: "Search the web for sourdough bread", modelID: modelID,
          requestedLanguage: language, detectedLanguage: "en",
          workerElapsedMs: 10, totalElapsedMs: 10, isUncertain: false,
          uncertaintyReasons: [], usedFallback: false, fallbackFromModelID: nil)
      }
    }

    /// Answers each pass with the next text of a script. `nil` is a pass that fails.
    private final class ScriptedTranscriber: SpeechTranscribing, @unchecked Sendable {
      private let lock = NSLock()
      private var script: [String?]
      private var _calls = 0
      var calls: Int { lock.withLock { _calls } }
      init(_ script: [String?]) { self.script = script }
      func transcribe(
        wavURL: URL, modelID: String, language: String, timeout: Duration
      ) async throws -> SpeechTranscript {
        try? await Task.sleep(for: .milliseconds(60))
        let text = lock.withLock { () -> String? in
          _calls += 1
          return script.isEmpty ? "" : script.removeFirst()
        }
        guard let text else { throw SpeechError.downloadFailed("Failed on purpose.") }
        return SpeechTranscript(
          text: text, modelID: modelID, requestedLanguage: language, detectedLanguage: "en",
          workerElapsedMs: 60, totalElapsedMs: 60, isUncertain: false,
          uncertaintyReasons: [], usedFallback: false, fallbackFromModelID: nil)
      }
    }

    /// A microphone with a scripted speech model, and what it delivered as whole requests.
    @MainActor private final class Pauses {
      let mic: MicListener
      let model: ScriptedTranscriber
      var delivered: [String] = []
      init(_ script: [String?]) {
        model = ScriptedTranscriber(script)
        mic = MicListener(transcriber: model)
        mic.language = "en"
        mic.joinsPhrases = true
        mic.usesLiveWords = true
        mic.standsAlone = { $0 == "Open Notes" }
        mic.onFinalDelivery = { [weak self] _, record, text in
          self?.delivered.append(text)
          self?.mic.commitJoined(for: record.id)
        }
        mic.startWithoutMicrophone()
        mic.receive(Pauses.sound(1, 0.0005))
      }
      static func sound(_ seconds: Double, _ level: Float) -> [Float] {
        // Louder and softer like syllables: a steady tone counts as a fan.
        (0..<Int(seconds * 16_000)).map {
          sin(Float($0) * 0.08) * level * (0.55 + 0.45 * sin(Float($0) * 0.0016))
        }
      }
      func phrase(_ words: String, loudnessDB: Float = -22, voiced: Double = 0.8, aboveRoomDB: Float = 30)
        -> (record: MicListener.Utterance, audio: [Float])
      {
        var record = MicListener.Utterance(id: UUID(), loudnessDB: loudnessDB, voicedSeconds: voiced)
        record.loudnessAboveRoomDB = aboveRoomDB
        record.liveText = words
        record.hadLiveWords = !words.isEmpty
        return (record, Pauses.sound(1, 0.1))
      }
      func waitFor(_ count: Int, milliseconds: Int = 1500) async {
        for _ in 0..<(milliseconds / 10) where delivered.count < count {
          try? await Task.sleep(for: .milliseconds(10))
        }
      }
    }

    private static func makeBar() -> QuickBar {
      let bar = QuickBar(isCheck: true)
      bar.setVoiceTestState(
        readiness: .ready(installedCount: 1, activeModelID: "test", modelDisplayName: "Test"),
        isRefreshing: false,
        micPermission: .authorized,
        isCapturing: true,
        isStarting: false
      )
      bar.perform = { _, _ in }
      bar.open(listens: true, takesKeyboard: false)
      bar.mic.usesLiveWords = true
      return bar
    }

    private static func check(_ condition: Bool, _ name: String) {
      if !condition {
        print("FAIL voice-order:", name)
        exit(1)
      }
      print("PASS", name)
    }

    /// Mirrors `MicListener.startFinalPipelineIfNeeded`: installs `pendingJoin` BEFORE calling
    /// `onFinalDelivery` (atomic outcome + utterance + text).
    private static func emitFinal(
      bar: QuickBar, id: UUID, text: String, loudnessDB: Float?, hadLiveWords: Bool = true,
      isUncertain: Bool = false, voicedSeconds: Double = 0, loudnessAboveRoomDB: Float = 0,
      audio: [Float]? = nil
    ) {
      let record = MicListener.Utterance(
        id: id, loudnessDB: loudnessDB, voicedSeconds: voicedSeconds,
        loudnessAboveRoomDB: loudnessAboveRoomDB,
        liveText: hadLiveWords ? text : "",
        hadLiveWords: hadLiveWords, liveMinConfidence: nil, finalText: text,
        isUncertain: isUncertain)
      bar.mic.registerUtterance(record)
      if bar.mic.joinsPhrases, let audio {
        bar.mic.stagePendingJoin(id: id, audio: audio, text: text)
      }
      var tracker = SpeechIncrementalTracker()
      tracker.beginUtterance(id: id)
      let outcome = tracker.ingestFinal(text, utteranceID: id, isUncertain: isUncertain, modelID: "test")
      bar.mic.onFinalDelivery?(outcome, record, text)
    }

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--voice-order-check") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)

      // Item 1 (P0): half-sentences starting with Cancel/Stop/Close and chatter ending in "cancel"
      // do NOT stop; explicit "no no stop" stops immediately; provisional "stop" waits 250ms/200ms.
      do {
        let bar = makeBar()
        var stopCount = 0
        bar.isAgentActive = { stopCount == 0 }
        bar.stopAgent = { stopCount += 1 }
        bar.mic.isSensitiveStopMode = true

        let cancelMeeting = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: cancelMeeting, text: "Cancel", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: cancelMeeting, text: "Cancel my 3 pm meeting", heardSeconds: 0.8, minConfidence: 0.9, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: cancelMeeting, text: "Cancel my 3 pm meeting", heardSeconds: 1.0, minConfidence: 0.9, isLast: true))

        let stopSharing = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: stopSharing, text: "Stop", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: stopSharing, text: "Stop sharing my screen", heardSeconds: 0.8, minConfidence: 0.9, isLast: true))

        let closeWin = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: closeWin, text: "Close the window", heardSeconds: 0.6, minConfidence: 0.9, isLast: true))

        let endCancel = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: endCancel, text: "then I told him to cancel", heardSeconds: 1.0, minConfidence: 0.9, isLast: true))
        check(stopCount == 0 && bar.isOpen, "1 half-sentence cancel/stop/close and trailing cancel never stop")

        // Provisional "stop" waits until steady >= 0.25 s and speaker quiet >= 0.20 s.
        let provStop = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: provStop, text: "stop", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        check(stopCount == 0, "1 provisional 'stop' waits before acting")
        bar.mic.simulateTick(phraseSeconds: 0.30, speakerQuietSeconds: 0.25)
        check(stopCount == 1, "1 provisional 'stop' acts once after steady+quiet")
        bar.mic.simulateLiveUpdate(.init(utteranceID: provStop, text: "stop", heardSeconds: 0.4, minConfidence: 0.9, isLast: true))
        check(stopCount == 1, "1 'stop' acts at most once per utterance ID")

        // Explicit "no no stop" acts immediately once.
        stopCount = 0
        let stopID = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: stopID, text: "no no stop", heardSeconds: 0.5, minConfidence: 0.4, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: stopID, text: "no no stop", heardSeconds: 0.6, minConfidence: 0.4, isLast: true))
        check(stopCount == 1, "1 live 'no no stop' cancels running task once per utterance ID")
        bar.close()
      }

      // Item 2 (B2): search with low or missing confidence does NOT run even at isLast.
      do {
        let bar = makeBar()
        var actions: [BarRoute] = []
        bar.perform = { route, _ in actions.append(route) }
        let id = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: id, text: "Search the web for Salvador bread", heardSeconds: 1.0, minConfidence: nil, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: id, text: "Search the web for Salvador bread", heardSeconds: 1.2, minConfidence: 0.6, isLast: true))
        try? await Task.sleep(for: .milliseconds(30))
        check(actions.isEmpty && bar.message == "Searching…", "2 unconfident search waits for final and shows Searching…")
        bar.close()
      }

      // Item 3 / C6: rejected quiet phrase leaves NEITHER audio NOR text in joinedAudio.
      do {
        let bar = makeBar()
        bar.mic.joinsPhrases = true
        let speechA = (0..<16000).map { sin(Float($0) * 0.05) * 0.1 }
        emitFinal(bar: bar, id: UUID(), text: "Open Notes", loudnessDB: -20, audio: speechA)
        try? await Task.sleep(for: .milliseconds(40))
        let durBefore = bar.mic.joinedAudioDurationSeconds
        let textBefore = bar.mic.joinedAudioText
        let speechB = (0..<16000).map { sin(Float($0) * 0.05) * 0.01 }
        emitFinal(bar: bar, id: UUID(), text: "hello there", loudnessDB: -40, audio: speechB)
        check(
          durBefore > 0 && bar.mic.joinedAudioDurationSeconds == durBefore
            && bar.mic.joinedAudioText == textBefore,
          "3/C6 rejected quiet phrase leaves joined audio and text unchanged")
        bar.close()
      }

      // Item 4 (B4): stop cancels delayed handover; stale handover does not close newer owner.
      do {
        let bar = makeBar()
        var started = false
        bar.startEarlyAgent = { _, _, _ in started = true; return nil }
        bar.perform = { _, _ in try? await Task.sleep(for: .milliseconds(120)) }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Open Notes and check my email", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Open Notes and check my email", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        bar.mic.simulateLiveUpdate(.init(utteranceID: UUID(), text: "no no stop", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        try? await Task.sleep(for: .milliseconds(220))
        check(!started, "4/B4 stop cancels delayed handover before early agent starts")
        bar.close()
      }

      // Item 5 / B3 / C10 / C13: conflict review preserves timer against quiet speech AND chatter;
      // unknown/quiet "yes" cannot confirm; loud known "yes" confirms.
      do {
        let bar = makeBar()
        var ran: [BarRoute] = []
        bar.perform = { route, _ in ran.append(route) }
        emitFinal(bar: bar, id: UUID(), text: "Open Notes", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(40))
        let conflict = UUID()
        bar.mic.registerUtterance(.init(id: conflict, loudnessDB: -22, liveText: "Open Notes", hadLiveWords: true))
        bar.followLive(.init(utteranceID: conflict, text: "Open Notes", quietSeconds: 0.5, steadySeconds: 0.8, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(40))
        emitFinal(bar: bar, id: conflict, text: "Open Safari", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(30))
        check(bar.pendingReview != nil, "C10 conflicting target holds with Do it instead of auto-opening Safari")

        emitFinal(bar: bar, id: UUID(), text: "We should talk later", loudnessDB: -38)
        check(bar.pendingReview != nil, "5/C13 quiet unrelated phrase keeps held review intact")
        emitFinal(bar: bar, id: UUID(), text: "The weather looks really nice today", loudnessDB: -22)
        check(bar.pendingReview != nil, "5 loud chatter keeps held review and timer intact")

        emitFinal(bar: bar, id: UUID(), text: "yes", loudnessDB: nil)
        try? await Task.sleep(for: .milliseconds(20))
        check(bar.pendingReview != nil, "B3 unknown-loudness 'yes' does not confirm")

        emitFinal(bar: bar, id: UUID(), text: "yes", loudnessDB: -38)
        try? await Task.sleep(for: .milliseconds(20))
        check(bar.pendingReview != nil, "B3 quiet 'yes' does not confirm")

        ran.removeAll()
        emitFinal(bar: bar, id: UUID(), text: "yes", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(60))
        check(bar.pendingReview == nil && ran.contains(.open("Safari")), "B3 loud known 'yes' confirms held Safari")
        bar.close()
      }

      // Item 6: incomplete correction ("Open Notes actually open") then dropped marker
      // ("Open Notes open calculator") never resurrects Notes.
      do {
        let bar = makeBar()
        var ran: [BarRoute] = []
        bar.perform = { route, _ in ran.append(route) }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Open Notes actually open", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Open Notes actually open", quietSeconds: 0.0, steadySeconds: 0.0, speakerQuietSeconds: 0.0, soundsLikeSpeaker: true, isConfident: true, loudnessDB: -22, isLast: false))
        bar.followLive(.init(utteranceID: id, text: "Open Notes open calculator", quietSeconds: 0.0, steadySeconds: 0.0, speakerQuietSeconds: 0.0, soundsLikeSpeaker: true, isConfident: true, loudnessDB: -22, isLast: false))
        bar.followLive(.init(utteranceID: id, text: "Open Notes open calculator", quietSeconds: 0.5, steadySeconds: 0.4, speakerQuietSeconds: 0.35, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(60))
        check(!ran.contains(.open("Notes")) && ran.contains(.open("Calculator")), "6 dropped 'actually' after incomplete correction never opens Notes")
        bar.close()
      }

      // Item 7: closed utterance never acts on late live or final delivery.
      do {
        let bar = makeBar()
        var ran: [BarRoute] = []
        bar.perform = { route, _ in ran.append(route) }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Open Calculator", hadLiveWords: true))
        bar.mic.closeUtterance(id)
        bar.followLive(.init(utteranceID: id, text: "Open Calculator", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(40))
        check(ran.isEmpty, "7 closed utterance never executes on late live words")
        bar.close()
      }

      // Item 9 / C9: 2 sensitive frames + 1 normal spike stays sensitive (never emits .partial/.ended).
      do {
        var seg = SpeechSegmenter(pause: 0.4, partialConfig: SpeechPartialConfig(enabled: true, minSpeechSeconds: 0.2))
        seg.isSensitiveStopMode = true
        let room = [Float](repeating: 0.0001, count: 8000)
        let soft = (0..<1280).map { sin(Float($0) * 0.08) * 0.0018 }  // 4 frames ~-58 dBFS
        let spike = (0..<320).map { sin(Float($0) * 0.08) * 0.02 }    // 1 normal frame
        let tail = (0..<2400).map { sin(Float($0) * 0.08) * 0.0018 }  // more soft
        let stream = room + soft + spike + tail + room
        var bad = false
        for start in stride(from: 0, to: stream.count, by: 320) {
          for event in seg.process(Array(stream[start..<min(start + 320, stream.count)])) {
            if case .partial = event { bad = true }
            if case .ended = event { bad = true }
          }
        }
        check(!bad, "9/C9 sensitive burst with single normal spike never emits .partial or .ended")
      }

      // Item 10: compareLateFinal does not swallow real extra work after a clear/whole turn.
      do {
        let names = SpokenNames(apps: ["Notes", "Calculator", "Safari"], browsers: ["Safari"], sites: SiteBook())
        let done = [SpokenStep.open("Notes")]
        let extra = SpokenSteps("Open Notes and tell me what 7 times 9 is", names: names)
        let outcome = SpokenSteps.compareLateFinal(
          turnWasClear: true, turnIsWhole: true, done: done, finalSteps: extra,
          finalText: "Open Notes and tell me what 7 times 9 is")
        if case .continueWith(_, let rest) = outcome, rest != nil {
          check(true, "10 clear/whole turn preserves extra work in final")
        } else {
          check(false, "10 clear/whole turn preserves extra work in final")
        }
        let unrelated = SpokenSteps("Delete all files", names: names)
        check(
          SpokenSteps.compareLateFinal(
            turnWasClear: true, turnIsWhole: true, done: done, finalSteps: unrelated,
            finalText: "Delete all files") != .ignore,
          "10 clear/whole turn never swallows unrelated risky final")
      }

      // Item 12: C5 quiet answer still works; first phrase loudness drop applies when learned.
      do {
        let bar = makeBar()
        var answered: String?
        let loop = AgentLoop(world: StubWorld())
        bar.task = loop
        bar.isAgentActive = { true }
        bar.answerAgent = { answered = $0 }
        bar.agentChanged(.asking("Which day?"))
        emitFinal(bar: bar, id: UUID(), text: "Thursday", loudnessDB: -45)
        check(answered == "Thursday", "C5 quiet ordinary answer 'Thursday' reaches answerAgent")
        bar.close()
      }

      // Item 13 timeout: early task review times out visibly.
      do {
        let bar = makeBar()
        var started = false
        var stopped = false
        bar.stopAgent = { stopped = true }
        bar.isAgentActive = { started && !stopped }
        bar.startEarlyAgent = { _, _, _ in started = true; return nil }
        bar.earlyReviewTimeout = .milliseconds(80)
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Open Notes and summarize", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Open Notes and summarize", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        bar.mic.onNothing?()
        try? await Task.sleep(for: .milliseconds(160))
        check(started && stopped && bar.pendingReview == nil && bar.message.contains("Cancelled"), "C13 early task review times out visibly")
        bar.close()
      }

      // Item 14 (C14): noise phrase with no live words does NOT blink "Thinking…".
      do {
        let bar = makeBar()
        let noiseID = UUID()
        bar.mic.registerUtterance(.init(id: noiseID, loudnessDB: -30, liveText: "", hadLiveWords: false))
        bar.mic.onPhraseEnded?(noiseID)
        check(bar.barNotice == .none && bar.message != "Thinking…", "10/C14 no-live-words noise never blinks Thinking…")
        let wordID = UUID()
        bar.mic.registerUtterance(.init(id: wordID, loudnessDB: -22, liveText: "Open", hadLiveWords: true))
        bar.mic.onPhraseEnded?(wordID)
        check(bar.barNotice == .transcribing && bar.message == "Thinking…", "10/C14 phrase with live words shows Thinking…")
        bar.mic.onNothing?()
        check(bar.barNotice == .none && bar.message != "Thinking…", "10/C14 Thinking… clears on onNothing")
        bar.close()
      }

      // Item 15 + chatter: no-live-words short noise drops silently; loud chatter opens nothing.
      do {
        let bar = makeBar()
        emitFinal(bar: bar, id: UUID(), text: "Open Notes", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(40))
        emitFinal(bar: bar, id: UUID(), text: "Kjellstam", loudnessDB: -22, hadLiveWords: false)
        check(bar.pendingReview == nil && bar.message != "Not sure you meant me.", "C15 no-live-words short noise drops silently")
        emitFinal(bar: bar, id: UUID(), text: "We should move the meeting to Thursday", loudnessDB: -22, hadLiveWords: true)
        check(
          bar.pendingReview?.isChatter == true && bar.drawer != .compose && bar.message != "Not sure you meant me.",
          "chatter opens no drawer, sets no message, shows no buttons")
        bar.close()
      }

      // Item 16 (C16): first early start skips English grammar for Spanish.
      do {
        let bar = makeBar()
        var earlyGoal: String?
        bar.startEarlyAgent = { goal, _, _ in earlyGoal = goal; return nil }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "La reunión se mueve al jueves por la tarde", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "La reunión se mueve al jueves por la tarde", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        check(earlyGoal != nil, "C16 first early start does not apply English grammar to Spanish")
        bar.close()
      }

      // Round 5 — 1b: lone stop lookalike ("start") stops while running after steady+quiet;
      // "start the timer" never stops; "start" while idle never stops.
      do {
        let bar = makeBar()
        var stopCount = 0
        bar.isAgentActive = { false }
        bar.stopAgent = { stopCount += 1 }
        bar.mic.isSensitiveStopMode = false
        bar.mic.simulateLiveUpdate(.init(utteranceID: UUID(), text: "start", heardSeconds: 0.3, minConfidence: 0.9, isLast: true))
        check(stopCount == 0, "R5-1b lone 'start' while idle never stops")

        bar.isAgentActive = { stopCount == 0 }
        bar.mic.isSensitiveStopMode = true
        let longer = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: longer, text: "start", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        bar.mic.simulateLiveUpdate(.init(utteranceID: longer, text: "start the timer", heardSeconds: 0.6, minConfidence: 0.9, isLast: true))
        check(stopCount == 0, "R5-1b 'start the timer' while running never stops")

        let misheard = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: misheard, text: "Start", heardSeconds: 0.2, minConfidence: 0.6, isLast: false))
        check(stopCount == 0, "R5-1b provisional 'Start' waits before stopping")
        bar.mic.simulateTick(phraseSeconds: 0.30, speakerQuietSeconds: 0.25)
        check(stopCount == 1, "R5-1b lone 'Start' while running stops after steady+quiet")
        bar.close()
      }

      // Round 5 — 2: decideQueuedJoin accepts loud request and rejects quiet background phrase.
      do {
        let bar = makeBar()
        emitFinal(bar: bar, id: UUID(), text: "Open Notes", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(30))
        let good = MicListener.Utterance(id: UUID(), loudnessDB: -22, liveText: "Compare train tickets", hadLiveWords: true)
        let bad = MicListener.Utterance(id: UUID(), loudnessDB: -42, liveText: "over there", hadLiveWords: true)
        bar.mic.registerUtterance(good)
        bar.mic.registerUtterance(bad)
        check(bar.mic.decideQueuedJoin?(good, "Compare train tickets") == true, "R5-2 queued loud request is accepted")
        check(bar.mic.decideQueuedJoin?(bad, "over there") == false, "R5-2 queued quiet phrase is rejected")
        bar.close()
      }

      // Round 5 — 3: no-live-words Spanish with strong speech evidence shows Thinking… and runs;
      // short click/noise stays dropped without Thinking….
      do {
        let bar = makeBar()
        let clickID = UUID()
        bar.mic.registerUtterance(.init(id: clickID, loudnessDB: -38, voicedSeconds: 0.12, loudnessAboveRoomDB: 8, liveText: "", hadLiveWords: false))
        bar.mic.onPhraseEnded?(clickID)
        check(bar.barNotice == .none && bar.message != "Thinking…", "R5-3 short click never shows Thinking…")

        let esID = UUID()
        bar.mic.registerUtterance(.init(id: esID, loudnessDB: -22, voicedSeconds: 0.72, loudnessAboveRoomDB: 18, liveText: "", hadLiveWords: false))
        bar.mic.onPhraseEnded?(esID)
        check(bar.barNotice == .transcribing && bar.message == "Thinking…", "R5-3 strong Spanish speech shows Thinking… without live words")
        var heardWords = ""
        bar.onWords = { heardWords = $0 }
        emitFinal(
          bar: bar, id: esID, text: "Abre la calculadora.", loudnessDB: -22, hadLiveWords: false,
          voicedSeconds: 0.72, loudnessAboveRoomDB: 18)
        check(
          heardWords == "Abre la calculadora." && bar.pendingReview == nil,
          "R5-3 strong Spanish command is not dropped by C15")
        bar.close()
      }

      // Round 5 — 4: effectiveLanguage uses live language only for >=3 confident matching words in auto mode.
      do {
        check(
          MicListener.effectiveLanguage(
            for: "Search the web for sourdough bread", configured: "auto", liveLanguageCode: "en")
            == "en",
          "R5-4 >=3 confident English live words hint 'en' for auto")
        check(
          MicListener.effectiveLanguage(
            for: "Search for", configured: "auto", liveLanguageCode: "en") == "auto",
          "R5-4 <3 words keeps auto")
        check(
          MicListener.effectiveLanguage(
            for: "Abre la calculadora ahora mismo", configured: "auto", liveLanguageCode: "en")
            == "auto",
          "R5-4 Spanish words with English live recognizer keep auto")
        check(
          MicListener.effectiveLanguage(
            for: "Search the web for sourdough bread", configured: "es", liveLanguageCode: "en")
            == "es",
          "R5-4 explicit user language is never overridden")
      }

      // Round 5 — 10 s opening window: chatter after >10 s is filtered as follow-up.
      do {
        let bar = makeBar()
        bar.ageOpenedAt(by: .seconds(12))
        emitFinal(bar: bar, id: UUID(), text: "We should move the meeting to Thursday", loudnessDB: -22, hadLiveWords: true)
        check(bar.pendingReview?.isChatter == true, "R5-10s chatter >10 s after opening is filtered as follow-up")
        bar.close()
      }

      // Round 6 — 1: "Open Safari and tell me who founded Wikipedia" preserves handover after suppress.
      do {
        let bar = makeBar()
        var startedGoal: String?
        var startedDone: [String] = []
        bar.startEarlyAgent = { goal, _, done in
          startedGoal = goal
          startedDone = done
          return nil
        }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Open Safari", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Open Safari", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        emitFinal(bar: bar, id: id, text: "Open Safari and tell me who founded Wikipedia", loudnessDB: -22)
        try? await Task.sleep(for: .milliseconds(80))
        check(
          startedGoal == "Open Safari and tell me who founded Wikipedia" && !startedDone.isEmpty,
          "R6-1 finishLive handover survives suppress and delivers second half")
        bar.close()
      }

      // Round 6 — 2: polite "Please cancel" / "Please stop" wait boundary; "stop stop" acts at once.
      do {
        let bar = makeBar()
        var stopCount = 0
        bar.isAgentActive = { stopCount == 0 }
        bar.stopAgent = { stopCount += 1 }
        bar.mic.isSensitiveStopMode = true
        let polite = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: polite, text: "Please cancel", heardSeconds: 0.3, minConfidence: 0.9, isLast: false))
        check(stopCount == 0, "R6-2 provisional 'Please cancel' waits for boundary")
        bar.mic.simulateLiveUpdate(.init(utteranceID: polite, text: "Please cancel my meeting", heardSeconds: 0.8, minConfidence: 0.9, isLast: true))
        check(stopCount == 0, "R6-2 'Please cancel my meeting' never stops")
        let politeStop = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: politeStop, text: "Please stop", heardSeconds: 0.3, minConfidence: 0.9, isLast: false))
        check(stopCount == 0, "R6-2 provisional 'Please stop' waits for boundary")
        bar.mic.simulateLiveUpdate(.init(utteranceID: politeStop, text: "Please stop sharing my screen", heardSeconds: 0.8, minConfidence: 0.9, isLast: true))
        check(stopCount == 0, "R6-2 'Please stop sharing my screen' never stops")
        let urgent = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: urgent, text: "stop stop", heardSeconds: 0.4, minConfidence: 0.9, isLast: false))
        check(stopCount == 1, "R6-2 repeated 'stop stop' stops immediately")
        bar.close()
      }

      // Round 6 — 3: after an early task finishes/retires its turn, another live command still runs.
      do {
        let bar = makeBar()
        var ran: [BarRoute] = []
        bar.perform = { route, _ in ran.append(route) }
        var earlyStarted = false
        bar.startEarlyAgent = { _, _, _ in earlyStarted = true; return nil }
        let first = UUID()
        bar.mic.registerUtterance(.init(id: first, loudnessDB: -22, liveText: "Compare train tickets", hadLiveWords: true))
        bar.followLive(.init(utteranceID: first, text: "Compare train tickets", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(60))
        bar.agentChanged(.finished("done"))
        bar.mic.onOver?(first)
        let second = UUID()
        bar.mic.registerUtterance(.init(id: second, loudnessDB: -22, liveText: "Open Notes", hadLiveWords: true))
        bar.followLive(.init(utteranceID: second, text: "Open Notes", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(60))
        check(earlyStarted && ran.contains(.open("Notes")), "R6-3 subsequent live command still works after early task turn")
        bar.close()
      }

      // Round 6 — 4: early final is reused (EXACTLY 1 transcription) when liveLanguageCode is cached.
      do {
        let counter = CountingTranscriber()
        let mic = MicListener(transcriber: counter)
        mic.language = "auto"
        let audio = (0..<8000).map { sin(Float($0) * 0.05) * 0.1 }
        let passes = await mic.simulateEarlyFinalReuseCheck(
          audio: audio, liveText: "Search the web for sourdough bread", liveLang: "en")
        check(passes == 1 && counter.calls == 1, "R6-4 valid early final runs exactly 1 transcription")
      }

      // Round 6 — 7: lone stop lookalike disabled while asking a question & dropped when task ends.
      do {
        let bar = makeBar()
        var stopCount = 0
        bar.isAgentActive = { true }
        bar.stopAgent = { stopCount += 1 }
        bar.mic.isSensitiveStopMode = true
        bar.mic.isAskingQuestion = true
        bar.mic.simulateLiveUpdate(.init(utteranceID: UUID(), text: "top", heardSeconds: 0.3, minConfidence: 0.9, isLast: true))
        check(stopCount == 0, "R6-7 lone stop lookalike disabled while app asks a question")

        bar.mic.isAskingQuestion = false
        let pending = UUID()
        bar.mic.simulateLiveUpdate(.init(utteranceID: pending, text: "start", heardSeconds: 0.2, minConfidence: 0.9, isLast: false))
        bar.mic.isSensitiveStopMode = false
        bar.mic.simulateTick(phraseSeconds: 0.4, speakerQuietSeconds: 0.3)
        check(stopCount == 0, "R6-7 pending stop lookalike dropped when task ends")
        bar.close()
      }

      // Round 7 — 1a: early request keeps its mic record open until Whisper's final arrives,
      // delivers complete text once via hearMore, and a later live command still works.
      do {
        let bar = makeBar()
        var started = false
        var finished = false
        var finalHeard: String?
        var hearMoreCalls = 0
        bar.startEarlyAgent = { _, _, _ in started = true; return nil }
        bar.isAgentActive = { started && !finished }
        bar.hearMore = { text, isLast, _ in
          if isLast {
            finalHeard = text
            hearMoreCalls += 1
          }
          return true
        }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Compare train tickets", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Compare train tickets", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        emitFinal(bar: bar, id: id, text: "Compare train tickets for next Friday", loudnessDB: -22)
        check(
          started && finalHeard == "Compare train tickets for next Friday" && hearMoreCalls == 1,
          "R7-1a early request receives final complete text once without 60 s wait")
        finished = true
        bar.agentChanged(.finished("done"))
        var ran: [BarRoute] = []
        bar.perform = { route, _ in ran.append(route) }
        let next = UUID()
        bar.mic.registerUtterance(.init(id: next, loudnessDB: -22, liveText: "Open Notes", hadLiveWords: true))
        bar.followLive(.init(utteranceID: next, text: "Open Notes", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        check(ran.contains(.open("Notes")), "R7-1a subsequent live command works after early final")
        bar.close()
      }

      // Round 7 — 1b: early request whose transcription fails ends waiting at once (reviewEarly).
      do {
        let bar = makeBar()
        var started = false
        bar.startEarlyAgent = { _, _, _ in started = true; return nil }
        bar.isAgentActive = { started }
        let id = UUID()
        bar.mic.registerUtterance(.init(id: id, loudnessDB: -22, liveText: "Compare train tickets", hadLiveWords: true))
        bar.followLive(.init(utteranceID: id, text: "Compare train tickets", quietSeconds: 0.5, steadySeconds: 0.5, speakerQuietSeconds: 0.5, soundsLikeSpeaker: false, isConfident: true, loudnessDB: -22, isLast: true))
        try? await Task.sleep(for: .milliseconds(50))
        bar.mic.onProblem?("Transcription failed.")
        check(started && bar.pendingReview != nil, "R7-1b failed transcription ends early request waiting visibly")
        bar.close()
      }

      // Round 7 — 2: decideQueuedJoin accepts quiet answer halves and first-request halves,
      // while still dropping a quiet other person on follow-ups.
      do {
        let bar = makeBar()
        // First request within 10 s: accepted even before baseline exists.
        let firstHalf = MicListener.Utterance(id: UUID(), loudnessDB: -22, liveText: "Compare train tickets", hadLiveWords: true)
        bar.mic.registerUtterance(firstHalf)
        check(bar.mic.decideQueuedJoin?(firstHalf, "Compare train tickets") == true, "R7-2 first request half accepted")

        // Question answer: accepted even when quiet (-45 dBFS vs -22 learned).
        let loop = AgentLoop(world: StubWorld())
        bar.task = loop
        bar.isAgentActive = { true }
        bar.agentChanged(.asking("Which one?"))
        let quietAnswerHalf = MicListener.Utterance(id: UUID(), loudnessDB: -45, liveText: "The blue one", hadLiveWords: true)
        bar.mic.registerUtterance(quietAnswerHalf)
        check(bar.mic.decideQueuedJoin?(quietAnswerHalf, "The blue one") == true, "R7-2 quiet answer half accepted")

        // Follow-up from quiet other person: still dropped.
        bar.agentChanged(.finished("done"))
        let quietOther = MicListener.Utterance(id: UUID(), loudnessDB: -45, liveText: "Open Notes", hadLiveWords: true)
        bar.mic.registerUtterance(quietOther)
        check(bar.mic.decideQueuedJoin?(quietOther, "Open Notes") == false, "R7-2 quiet follow-up still dropped")
        bar.close()
      }

      // Round 8: a pause inside one request.
      let whole = "Compare train tickets for next Friday"
      do {
        let test = Pauses(["Compare train tickets", whole])
        test.mic.simulatePhrases([test.phrase("Compare train tickets")])
        test.mic.receive(Pauses.sound(0.5, 0.12))
        check(test.mic.isSpeaking, "R8 the second part is being said")
        if let id = test.mic.activeUtteranceIDForCheck {
          test.mic.simulateLiveUpdate(.init(utteranceID: id, text: "for next", heardSeconds: 0.4, minConfidence: 0.9, isLast: false))
        }
        try? await Task.sleep(for: .milliseconds(300))
        check(test.delivered.isEmpty && test.model.calls == 1, "R8 the first part waits while the user goes on")
        test.mic.receive(Pauses.sound(0.6, 0.12) + Pauses.sound(2, 0.0005))
        await test.waitFor(1)
        check(test.delivered == [whole] && test.model.calls == 2, "R8 both parts become one request in two passes")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Open Notes"])
        test.mic.simulatePhrases([test.phrase("Open Notes")])
        test.mic.receive(Pauses.sound(0.5, 0.12))
        await test.waitFor(1, milliseconds: 300)
        check(test.mic.isSpeaking && test.delivered == ["Open Notes"], "R8 a whole command never waits for what is said next")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets"])
        test.mic.simulatePhrases([test.phrase("Compare train tickets")])
        test.mic.receive(Pauses.sound(1.5, 0.12))
        await test.waitFor(1, milliseconds: 300)
        check(test.mic.isSpeaking && test.delivered == ["Compare train tickets"], "R8 a long noise without words holds nothing back")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets", whole])
        test.mic.simulatePhrases([
          test.phrase("Compare train tickets"), test.phrase("for next"), test.phrase("Friday", loudnessDB: -27),
        ])
        await test.waitFor(1)
        check(test.delivered == [whole] && test.model.calls == 2, "R8 three parts take two passes")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets", whole, ""])
        test.mic.simulatePhrases([
          test.phrase("Compare train tickets"), test.phrase("for next Friday"),
          test.phrase("", loudnessDB: -45, voiced: 0.1, aboveRoomDB: 8),
        ])
        await test.waitFor(1)
        check(test.delivered == [whole] && test.model.calls == 2, "R8 key clicks after a request do not delay it")
        try? await Task.sleep(for: .milliseconds(150))
        check(test.delivered == [whole] && test.mic.joinedAudioText == whole, "R8 key clicks do not change the request")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets", "Did you feed the cat"])
        test.mic.simulatePhrases([
          test.phrase("Compare train tickets"), test.phrase("did you feed the cat", loudnessDB: -40),
        ])
        await test.waitFor(2)
        check(
          test.delivered == ["Compare train tickets", "Did you feed the cat"]
            && test.mic.joinedAudioText == "Compare train tickets",
          "R8 somebody further away is never made part of the request")
        test.mic.stop()
      }
      do {
        // Live words that do not know the language: a voice is enough.
        let test = Pauses(["Compara los trenes", "Compara los trenes para el viernes"])
        test.mic.simulatePhrases([test.phrase("", voiced: 0.8)])
        test.mic.receive(Pauses.sound(1.5, 0.12))
        try? await Task.sleep(for: .milliseconds(300))
        check(test.mic.isSpeaking && test.delivered.isEmpty, "R8 a language live words do not know is waited for")
        test.mic.receive(Pauses.sound(2, 0.0005))
        await test.waitFor(1)
        check(test.delivered == ["Compara los trenes para el viernes"], "R8 and becomes one request")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets", "Compare train tickets. Stop. For Friday."])
        test.mic.simulatePhrases([test.phrase(""), test.phrase(""), test.phrase("")])
        await test.waitFor(1)
        check(test.delivered == ["Stop"] && test.mic.joinedAudioText.isEmpty, "R8 stop in a pause stops")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Compare train tickets", "Compare train tickets. Stop. For Friday."])
        test.mic.simulatePhrases([test.phrase(""), test.phrase(""), test.phrase("for Friday")])
        await test.waitFor(1)
        check(test.delivered == ["Stop"], "R8 stop counts even if words after it are known")
        test.mic.stop()
        check(
          SpokenRequest.stopSaid(in: "Explain this. I told him to forget it. He refused.", after: "Explain this") == nil
            && SpokenRequest.stopSaid(in: "Explain this. Never forget it. He refused.", after: "Explain this") == nil
            && SpokenRequest.stopSaid(in: "Explain this. No, never mind.", after: "Explain this") != nil,
          "R8 forget it inside a story is no stop")
      }
      do {
        // The second phrase has run already, by its live words.
        let test = Pauses(["Compare train tickets", "Open Notes"])
        let second = test.phrase("Open Notes")
        let done = second.record.id
        test.mic.hasCommittedClause = { $0 == done }
        test.mic.simulatePhrases([test.phrase(""), second])
        await test.waitFor(2)
        check(
          test.delivered == ["Compare train tickets", "Open Notes"],
          "R8 a command that ran at once never swallows the request before it")
        test.mic.stop()
      }
      do {
        // It runs only while both are already written down together.
        let test = Pauses(["Compare train tickets", "Compare train tickets. Open Notes.", "Open Notes"])
        let second = test.phrase("Open Notes")
        let done = second.record.id
        test.mic.hasCommittedClause = { [weak model = test.model] in $0 == done && (model?.calls ?? 0) >= 2 }
        test.mic.simulatePhrases([test.phrase(""), second])
        await test.waitFor(2)
        check(
          test.delivered == ["Compare train tickets", "Open Notes"] && test.mic.joinedAudioText.isEmpty,
          "R8 nor one that ran late")
        test.mic.stop()
      }
      do {
        let test = Pauses(["Open Notes", "The meeting moved to Thursday"])
        test.mic.simulatePhrases([test.phrase("Open Notes")])
        await test.waitFor(1)
        test.mic.simulatePhrases([test.phrase("The meeting moved to Thursday")])
        await test.waitFor(2)
        check(
          test.delivered == ["Open Notes", "The meeting moved to Thursday"],
          "R8 a command that is done is not said again with the next words")
        test.mic.stop()
      }
      do {
        // Request, key clicks, a command that ran but can't be read, then something new.
        let test = Pauses(["Compare train tickets", "", "", "Find a hotel"])
        let command = test.phrase("Open Notes")
        let done = command.record.id
        test.mic.hasCommittedClause = { $0 == done }
        test.mic.simulatePhrases([
          test.phrase("Compare train tickets"), test.phrase("", loudnessDB: -45, voiced: 0.1, aboveRoomDB: 8),
          command, test.phrase("Find a hotel"),
        ])
        await test.waitFor(2)
        check(
          test.delivered == ["Compare train tickets", "Find a hotel"] && test.mic.joinedAudioText == "Find a hotel",
          "R8 a command ends the request before it")
        test.mic.stop()
      }
      do {
        // Words of the first part that come late, after somebody else was heard in it.
        let test = Pauses([])
        var last: String?
        test.mic.onLive = { if $0.isLast { last = $0.text } }
        test.mic.receive(Pauses.sound(1, 0.12))
        let id = test.mic.activeUtteranceIDForCheck ?? UUID()
        test.mic.simulateLiveUpdate(.init(utteranceID: id, text: "Compare train tickets", heardSeconds: 1, minConfidence: 0.9, isLast: false))
        test.mic.updateUtterance(id) { $0.hasBackgroundVoice = true }
        test.mic.receive(Pauses.sound(1.5, 0.0005) + Pauses.sound(0.5, 0.12))
        check(test.mic.isSpeaking && test.mic.activeUtteranceIDForCheck != id, "R8 the next phrase began")
        test.mic.simulateLiveUpdate(.init(utteranceID: id, text: "Compare train tickets are you coming", heardSeconds: 2, minConfidence: 0.9, isLast: true))
        check(last == "Compare train tickets", "R8 words of others stay out after the next phrase began")
        test.mic.stop()
      }
      for broken in [nil, ""] as [String?] {
        let test = Pauses(["Compare train tickets", broken])
        test.mic.simulatePhrases([test.phrase("Compare train tickets"), test.phrase("for next Friday")])
        await test.waitFor(1)
        check(test.delivered == ["Compare train tickets"], "R8 the first part counts if the rest can't be read")
        test.mic.stop()
      }

      print("PASS all voice-order checks")
      exit(0)
    }
  }
#endif
