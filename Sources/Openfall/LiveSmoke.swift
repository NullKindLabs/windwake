#if DEBUG
  import AVFoundation
  import Foundation
  import OpenfallCore

  /// `--hear-wav FILE…`: plays recordings in real time into the real microphone code, with the real
  /// recognizers, and prints both a readable timeline and one JSON line per recording. Nothing is
  /// opened, no window is shown, and no microphone is used. A file "x.wav" may have "x.txt" beside
  /// it with the second each part of the sentence ends.
  /// `--room=FILE@-45`: plays the sound of a room at that many decibels under it, before, during and
  /// long after the words. Nobody speaks in a silent room.
  @MainActor enum LiveSmoke {
    private static let sampleRate = 16_000
    private static let preRollSamples = sampleRate / 2  // 0.5 s quiet before words start
    private static let stepSamples = sampleRate / 10  // 100 ms chunks

    private static var room: [Float] = []
    private static var roomName = "silent"
    private static var roomDb: Double?

    static func runIfAsked() async {
      guard let flag = CommandLine.arguments.firstIndex(of: "--hear-wav") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      let options = Array(CommandLine.arguments[(flag + 1)...])
      let usesWhisperOnly = options.contains("--whisper-only")
      let tailSeconds = doubleOption(in: options, prefix: "--tail=") ?? 2.0
      let maxWaitSeconds = doubleOption(in: options, prefix: "--max-wait=") ?? 8.0

      if let roomArg = options.first(where: { $0.hasPrefix("--room=") }) {
        let spec = String(roomArg.dropFirst(7))
        room = samples(ofRoom: spec)
      }

      let suite = "Windwake.VoiceReplay." + UUID().uuidString
      let defaults = UserDefaults(suiteName: suite)!
      let speech = LocalSpeechService(userDefaults: defaults)
      await speech.refresh()
      if options.contains("--parakeet") {
        guard let model = speech.compatibleInstalledModels.first(where: {
          $0.engine == .parakeet && $0.runtimeName == SpeechRuntimeKind.parakeetGGML.binaryName
        }) ?? speech.compatibleInstalledModels.first(where: { $0.engine == .parakeet }),
          speech.selectModel(model.id)
        else {
          print("No installed Parakeet model", speech.installedModels.map { $0.displayName })
          exit(3)
        }
      }
      if let code = options.first(where: { $0.hasPrefix("--tiny=") })?.dropFirst(7) {
        guard speech.tinyPacks.contains(where: { $0.languages.contains(String(code)) }) else { exit(3) }
        speech.tinyLanguage = String(code)
      }
      guard speech.isReady else {
        print("SKIPPED: speech not ready (\(speech.readiness.statusLabel))")
        exit(3)
      }
      print("speech ready:", speech.isReady, speech.selectedModel?.displayName ?? "-")
      let coldMs = await warmSpeechModel(speech)
      print("coldMs:", coldMs)
      for path in options where !path.hasPrefix("--") {
        await hear(
          URL(filePath: path),
          speech: speech, predictive: options.contains("--predictive"),
          isWhisperOnly: usesWhisperOnly,
          tailSeconds: max(2.0, tailSeconds),
          maxWaitSeconds: max(4.0, maxWaitSeconds)
        )
      }
      defaults.removePersistentDomain(forName: suite)
      exit(0)
    }

    /// Runs one short transcription before the first case so model loading is reported separately
    /// instead of inflating the first recording of each room batch.
    private static func warmSpeechModel(_ speech: LocalSpeechService) async -> Int {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("windwake-warm-\(getpid())-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wav = dir.appendingPathComponent("warm.wav")
        let count = sampleRate  // 1.0 s
        var pcm = Data(capacity: count * 2)
        for i in 0..<count {
          let sample = Int16(sin(2.0 * .pi * 440.0 * Double(i) / Double(sampleRate)) * 200.0)
          var le = sample.littleEndian
          withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        let header = wavHeader(dataBytes: pcm.count, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
        try (header + pcm).write(to: wav)
        let t0 = ContinuousClock.now
        do { _ = try await speech.transcribe(wav, timeout: .seconds(30)) }
        catch SpeechError.noSpeech { /* The calibration tone contains no speech. */ }
        let elapsedMs = (ContinuousClock.now - t0) / .milliseconds(1)
        return max(0, Int(elapsedMs.rounded()))
      } catch {
        print("coldMsError:", error.localizedDescription)
        return 0
      }
    }

    private static func wavHeader(
      dataBytes: Int, sampleRate: Int, channels: Int, bitsPerSample: Int
    ) -> Data {
      var data = Data()
      func appendU32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
      }
      func appendU16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
      }
      let byteRate = sampleRate * channels * (bitsPerSample / 8)
      let blockAlign = channels * (bitsPerSample / 8)
      data.append(contentsOf: Array("RIFF".utf8))
      appendU32(UInt32(36 + dataBytes))
      data.append(contentsOf: Array("WAVEfmt ".utf8))
      appendU32(16)
      appendU16(1)
      appendU16(UInt16(channels))
      appendU32(UInt32(sampleRate))
      appendU32(UInt32(byteRate))
      appendU16(UInt16(blockAlign))
      appendU16(UInt16(bitsPerSample))
      data.append(contentsOf: Array("data".utf8))
      appendU32(UInt32(dataBytes))
      return data
    }

    private static func doubleOption(in options: [String], prefix: String) -> Double? {
      guard let arg = options.first(where: { $0.hasPrefix(prefix) }) else { return nil }
      return Double(arg.dropFirst(prefix.count))
    }

    private static func samples(ofRoom text: String) -> [Float] {
      let parts = text.split(separator: "@")
      guard parts.count == 2, let wanted = Float(parts[1]),
        var sound = read(URL(filePath: String(parts[0]))), !sound.isEmpty
      else {
        print("FAIL cannot read the room")
        exit(1)
      }
      let power = sound.reduce(Float(0)) { $0 + $1 * $1 } / Float(sound.count)
      guard power > 1e-12 else {
        print("FAIL room audio is silent")
        exit(1)
      }
      let gain = pow(10, (wanted - 10 * log10(power)) / 20)
      for index in sound.indices { sound[index] *= gain }
      roomName = URL(filePath: String(parts[0])).deletingPathExtension().lastPathComponent
      roomDb = Double(wanted)
      return sound
    }

    private static func read(_ file: URL) -> [Float]? {
      guard let audio = try? AVAudioFile(forReading: file),
        audio.processingFormat.sampleRate == Double(sampleRate),
        let buffer = AVAudioPCMBuffer(
          pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)),
        (try? audio.read(into: buffer)) != nil, let data = buffer.floatChannelData?[0]
      else { return nil }
      return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    /// Finds where spoken sound actually ends so trailing silence from `say` never skews timing.
    static func lastWordEnd(in words: [Float]) -> Double {
      guard !words.isEmpty else { return 0 }
      let peak = words.reduce(Float(0)) { max($0, abs($1)) }
      let threshold = max(Float(0.0025), peak * 0.04)
      let window = sampleRate / 100  // 10 ms
      var end = words.count
      while end > 0 {
        let start = max(0, end - window)
        let count = end - start
        let sumSq = words[start..<end].reduce(Float(0)) { $0 + $1 * $1 }
        let rms = sqrt(sumSq / Float(count))
        if rms >= threshold { return Double(end) / Double(sampleRate) }
        end = start
      }
      return 0
    }

    private static func memoryMB() -> Int? {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
      let size = Int(count)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: size) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : nil
    }

    private static func round3(_ value: Double) -> Double {
      (value * 1000).rounded() / 1000
    }

    private static func formatTime(_ seconds: Double) -> String {
      String(format: "%6.2f s", seconds)
    }

    private static func isNoticeMessage(_ message: String) -> Bool {
      let lowered = message.lowercased()
      if lowered.isEmpty { return false }
      let needles = [
        "not sure",
        "didn’t catch",
        "didn't catch",
        "couldn’t",
        "couldn't",
        "no installed app",
        "off limits",
        "blocked",
        "failed",
        "error",
        "stopped",
        "please say",
      ]
      return needles.contains { lowered.contains($0) }
    }

    private static func barNoticeLabel(_ notice: QuickBar.BarNotice) -> String {
      switch notice {
      case .none: ""
      case .transcribing: "transcribing"
      case .finishing: "finishing"
      case .audioProblem: "audioProblem"
      }
    }

    private static func visibleStatusText(bar: QuickBar) -> String {
      var parts: [String] = []
      if !bar.message.isEmpty { parts.append(bar.message) }
      if !bar.busyNotice.isEmpty, bar.busyNotice != bar.message { parts.append(bar.busyNotice) }
      let notice = barNoticeLabel(bar.barNotice)
      if !notice.isEmpty { parts.append("notice:\(notice)") }
      if bar.drawer != .none {
        let heard = bar.heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if bar.drawer == .heard, !heard.isEmpty {
          parts.append("heard:\(heard)")
        } else if bar.drawer == .answer || bar.drawer == .stopped || bar.drawer == .question {
          parts.append("drawer:\(bar.drawer)")
        }
      }
      return parts.joined(separator: " | ")
    }

    private static func waitingReasons(bar: QuickBar, openUtterances: Set<UUID>) -> [String] {
      var reasons: [String] = []
      if bar.mic.isSpeaking { reasons.append("speaking") }
      if bar.mic.isTranscribing { reasons.append("transcribing") }
      if bar.isStarting { reasons.append("starting") }
      if bar.isTakingWords { reasons.append("takingWords") }
      if !openUtterances.isEmpty { reasons.append("openPhrase") }
      return reasons
    }

    private static func hear(
      _ file: URL,
      speech: LocalSpeechService, predictive: Bool, isWhisperOnly: Bool,
      tailSeconds: Double,
      maxWaitSeconds: Double
    ) async {
      let wallStart = ContinuousClock.now
      guard let words = read(file) else {
        print("FAIL cannot read", file.lastPathComponent)
        return
      }
      let quiet = [Float](repeating: 0.0002, count: preRollSamples)
      let samples = quiet + words
      let fileLength = Double(words.count) / Double(sampleRate)
      let lastWord = lastWordEnd(in: words)

      print("words end at", String(format: "%.2f s", lastWord), "(file \(String(format: "%.2f s", fileLength)))")
      print("\n——", file.lastPathComponent)
      if let marks = try? String(
        contentsOf: file.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)
      {
        print(marks.trimmingCharacters(in: .newlines))
      }

      let bar = QuickBar(isCheck: true, speech: speech)
      bar.localPredictionEnabled = predictive
      bar.mic.live.isOn = !isWhisperOnly
      var start = ContinuousClock.now
      func elapsed() -> Double {
        // The half second of quiet before the first word does not count.
        (ContinuousClock.now - start) / .seconds(1) - 0.5
      }

      let activeTaskGoal = (try? String(
        contentsOf: file.deletingPathExtension().appendingPathExtension("task"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      var hasTask = activeTaskGoal != nil && !activeTaskGoal!.isEmpty
      var actions: [[String: Any]] = []
      var tasks: [[String: Any]] = []
      var stops: [[String: Any]] = []
      var steers: [[String: Any]] = []
      var liveTexts: [[String: Any]] = []
      var finalTexts: [[String: Any]] = []
      var phraseEnds: [Double] = []
      var statuses: [[String: Any]] = []
      var notices: [[String: Any]] = []
      var drafts: [[String: Any]] = []
      var heldEvents: [[String: Any]] = []
      var terminalEvents: [[String: Any]] = []
      var openUtterances: Set<UUID> = []
      var problems: [String] = []
      var sawTerminal = false

      bar.isAgentActive = { hasTask }
      bar.stopAgent = {
        let t = elapsed()
        print(formatTime(t), "STOPPED task")
        stops.append(["at": round3(t)])
        hasTask = false
        sawTerminal = true
      }
      bar.steerAgentWithSource = { instruction, _, source in
        let t = elapsed()
        print(formatTime(t), "STEER", instruction)
        steers.append(["text": instruction, "source": String(describing: source), "at": round3(t)])
        return nil
      }
      bar.perform = { route, _ in
        let t = elapsed()
        var entry: [String: Any] = ["at": round3(t)]
        switch route {
        case .open(let app):
          let label = "sent open \(app)"
          print(formatTime(t), "SENT open", app)
          entry["kind"] = "open"
          entry["target"] = app
          entry["label"] = label
        case .search(let query):
          let label = "sent search the web: \(query)"
          print(formatTime(t), "SENT search the web:", query)
          entry["kind"] = "search"
          entry["target"] = query
          entry["label"] = label
        case .site(let site):
          let label = "sent go to \(site.url.absoluteString) in \(site.browser ?? "-")"
          print(formatTime(t), "SENT go to", site.url.absoluteString, "in", site.browser ?? "-")
          entry["kind"] = "site"
          entry["target"] = site.url.absoluteString
          entry["browser"] = site.browser ?? ""
          entry["label"] = label
        case .quick(let command):
          let target = String(describing: command)
          let label = "sent quick \(target)"
          print(formatTime(t), "SENT quick", target)
          entry["kind"] = "quick"
          entry["target"] = target
          entry["label"] = label
        case .result(let result):
          let label = "sent result \(result)"
          print(formatTime(t), "SENT result", result)
          entry["kind"] = "result"
          entry["target"] = result
          entry["label"] = label
        case .agent:
          entry["kind"] = "agent"
          entry["target"] = ""
          entry["label"] = "sent agent"
        }
        actions.append(entry)
        try await Task.sleep(for: .milliseconds(150))
      }
      bar.startAgent = { goal, _ in
        let t = elapsed()
        print(formatTime(t), "TASK", goal)
        tasks.append(["kind": "agent", "goal": goal, "already": [String](), "at": round3(t)])
        hasTask = true
        return nil
      }
      // Like the real agent: once it has the whole request, it does not listen for more.
      var isHearing = false
      bar.startEarlyAgent = { goal, _, already in
        let t = elapsed()
        print(formatTime(t), "TASK early:", goal, "· done:", already)
        isHearing = true
        tasks.append(["kind": "early", "goal": goal, "already": already, "at": round3(t)])
        hasTask = true
        return nil
      }
      bar.hearMore = { goal, isComplete, _ in
        guard isHearing else { return false }
        if isComplete { isHearing = false }
        let t = elapsed()
        print(formatTime(t), "TASK hears", isComplete ? "all:" : "more:", goal)
        tasks.append([
          "kind": isComplete ? "all" : "more",
          "goal": goal,
          "already": [String](),
          "at": round3(t),
        ])
        return true
      }

      bar.open()
      bar.listen()
      bar.mic.startWithoutMicrophone()
      if isWhisperOnly {
        try? await Task.sleep(for: .milliseconds(100))
      } else {
        for _ in 0..<28 where !bar.mic.live.isReady {
          try? await Task.sleep(for: .milliseconds(25))
        }
      }

      let follow = bar.mic.onLive
      var lastLiveLine = ""
      bar.mic.onLive = { live in
        let t = elapsed()
        let line = live.text + (live.isLast ? " ■" : live.quietSeconds > 0 ? " …" : "")
        if line != lastLiveLine {
          print(formatTime(t), "     ", line)
          liveTexts.append([
            "text": live.text,
            "quiet": round3(live.quietSeconds),
            "steady": round3(live.steadySeconds),
            "isLast": live.isLast,
            "at": round3(t),
          ])
        }
        lastLiveLine = line
        if live.isLast {
          openUtterances.remove(live.utteranceID)
        } else {
          openUtterances.insert(live.utteranceID)
        }
        follow?(live)
      }

      let ahead = bar.mic.onEarlyText
      bar.mic.onEarlyText = { id, text in
        print(formatTime(elapsed()), "PAUSE", text)
        ahead?(id, text)
      }

      let final = bar.mic.onFinalOutcome
      var lastPhraseEndedAt: ContinuousClock.Instant?
      bar.mic.onFinalOutcome = { outcome in
        let t = elapsed()
        let endedLabel = phraseEnds.last.map { formatTime($0) } ?? "-"
        let text = outcome.final?.text ?? ""
        print(formatTime(t), "FINAL", text.isEmpty ? "-" : text, "· phrase ended", endedLabel)
        if let id = outcome.final?.utteranceID { openUtterances.remove(id) }
        finalTexts.append(["text": text, "at": round3(t)])
        terminalEvents.append(["kind": "final", "at": round3(t)])
        sawTerminal = true
        final?(outcome)
      }

      let oldOver = bar.mic.onOver
      bar.mic.onOver = { id in
        let t = elapsed()
        openUtterances.remove(id)
        terminalEvents.append(["kind": "over", "at": round3(t)])
        sawTerminal = true
        oldOver?(id)
      }

      let oldNothing = bar.mic.onNothing
      bar.mic.onNothing = {
        let t = elapsed()
        openUtterances.removeAll()
        terminalEvents.append(["kind": "nothing", "at": round3(t)])
        sawTerminal = true
        oldNothing?()
      }

      let oldProblem = bar.mic.onProblem
      bar.mic.onProblem = { message in
        let t = elapsed()
        problems.append(message)
        notices.append(["kind": "problem", "message": message, "at": round3(t)])
        openUtterances.removeAll()
        terminalEvents.append(["kind": "problem", "at": round3(t)])
        sawTerminal = true
        oldProblem?(message)
      }

      var lastMessage = bar.message
      var lastVisible = visibleStatusText(bar: bar)
      var lastBarNotice = bar.barNotice
      var lastDraft = bar.text
      var lastBusyNotice = bar.busyNotice
      var lastShowsNotice = bar.showsNotice
      var lastHasFailed = bar.hasFailedAtOnce
      var lastIsStarting = bar.isStarting
      statuses.append([
        "message": lastVisible,
        "rawMessage": lastMessage,
        "barNotice": barNoticeLabel(lastBarNotice),
        "drawer": String(describing: bar.drawer),
        "heardWords": bar.heardWords,
        "at": 0.0,
      ])
      if !lastDraft.isEmpty { drafts.append(["text": lastDraft, "at": 0.0]) }

      var resolvedAtSample: Int?

      start = .now
      let first = start
      let tailSamples = Int((tailSeconds * Double(sampleRate)).rounded())
      let maxTotalSamples = samples.count + Int((maxWaitSeconds * Double(sampleRate)).rounded())
      var at = 0

      while at < maxTotalSamples {
        var part: [Float]
        if at < samples.count {
          let end = min(at + stepSamples, samples.count)
          part = Array(samples[at..<end])
          if part.count < stepSamples {
            part.append(contentsOf: repeatElement(0.0002, count: stepSamples - part.count))
          }
        } else {
          part = [Float](repeating: 0.0002, count: stepSamples)
        }
        if !room.isEmpty {
          for index in part.indices { part[index] += room[(at + index) % room.count] }
        }
        bar.mic.receive(part)
        let t = elapsed()

        if let endedAt = bar.mic.phraseEndedAt, endedAt != lastPhraseEndedAt {
          lastPhraseEndedAt = endedAt
          phraseEnds.append(round3(t))
        }
        let visible = visibleStatusText(bar: bar)
        if bar.message != lastMessage || visible != lastVisible || bar.barNotice != lastBarNotice {
          if bar.message != lastMessage {
            lastMessage = bar.message
            if isNoticeMessage(lastMessage) {
              notices.append(["kind": "message", "message": lastMessage, "at": round3(t)])
            }
          }
          if bar.barNotice != lastBarNotice {
            lastBarNotice = bar.barNotice
            if lastBarNotice == .audioProblem {
              notices.append(["kind": "barNotice", "message": "audioProblem", "at": round3(t)])
            }
          }
          lastVisible = visible
          statuses.append([
            "message": visible,
            "rawMessage": lastMessage,
            "barNotice": barNoticeLabel(lastBarNotice),
            "drawer": String(describing: bar.drawer),
            "heardWords": bar.heardWords,
            "at": round3(t),
          ])
        }
        if bar.text != lastDraft {
          lastDraft = bar.text
          drafts.append(["text": lastDraft, "at": round3(t)])
        }
        if bar.busyNotice != lastBusyNotice {
          lastBusyNotice = bar.busyNotice
          if !lastBusyNotice.isEmpty {
            notices.append(["kind": "busyNotice", "message": lastBusyNotice, "at": round3(t)])
          }
        }
        if bar.showsNotice != lastShowsNotice {
          lastShowsNotice = bar.showsNotice
          if lastShowsNotice {
            notices.append(["kind": "showsNotice", "message": bar.message, "at": round3(t)])
          }
        }
        if bar.hasFailedAtOnce != lastHasFailed {
          lastHasFailed = bar.hasFailedAtOnce
          if lastHasFailed {
            notices.append(["kind": "failedAtOnce", "message": bar.message, "at": round3(t)])
          }
        }
        if bar.isStarting != lastIsStarting {
          lastIsStarting = bar.isStarting
          if lastIsStarting {
            heldEvents.append(["at": round3(t), "text": bar.text])
          }
        }

        at += stepSamples

        // Once the input audio is done and a final/terminal outcome arrived with nothing transcribing
        // or starting, stop `tailSeconds` later even if background noise starts a new phrase.
        // Any real fault from that noise (action, task, notice, held request, draft) is still caught.
        let doneWithAudio = at >= samples.count
        let requestFinished = sawTerminal && !bar.mic.isTranscribing && !bar.isStarting
        if doneWithAudio && requestFinished {
          if resolvedAtSample == nil { resolvedAtSample = at }
        }
        if let resolvedAtSample, at >= resolvedAtSample + tailSamples {
          break
        }
        try? await Task.sleep(until: first + .milliseconds(at / 16))
      }

      let listenedUntil = elapsed()
      let wallElapsed = (ContinuousClock.now - wallStart) / .seconds(1)
      let reasons = waitingReasons(bar: bar, openUtterances: openUtterances)
      let stillWaiting = !reasons.isEmpty
      let mem = memoryMB()
      let memText = mem.map { "\($0) MB" } ?? "?"
      print("        bar says:", bar.message, "· draft:", bar.text.isEmpty ? "-" : bar.text, "· memory", memText)

      let finalText = finalTexts.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }.joined(separator: " ")
      var record: [String: Any] = [
        "file": file.lastPathComponent,
        "room": roomName,
        "lastWord": round3(lastWord),
        "earlyStarts": bar.mic.earlyFinalStartsForCheck,
        "earlyDrops": bar.mic.earlyFinalsDroppedForCheck,
        "predictive": predictive,
        "fileLength": round3(fileLength),
        "phraseEnds": phraseEnds,
        "finalText": finalText,
        "finalTexts": finalTexts,
        "actions": actions,
        "tasks": tasks,
        "stops": stops,
        "steers": steers,
        "activeTask": activeTaskGoal ?? "",
        "liveTexts": liveTexts,
        "statuses": statuses,
        "notices": notices,
        "drafts": drafts,
        "heldEvents": heldEvents,
        "terminalEvents": terminalEvents,
        "problems": problems,
        "message": bar.message,
        "visibleStatus": visibleStatusText(bar: bar),
        "barNotice": barNoticeLabel(bar.barNotice),
        "drawer": String(describing: bar.drawer),
        "heardWords": bar.heardWords,
        "hint": bar.hint,
        "draft": bar.text,
        "showsNotice": bar.showsNotice,
        "busyNotice": bar.busyNotice,
        "hasFailedAtOnce": bar.hasFailedAtOnce,
        "isStarting": bar.isStarting,
        "stillWaiting": stillWaiting,
        "waitingReasons": reasons,
        "listenedUntil": round3(listenedUntil),
        "elapsedS": round3(wallElapsed),
      ]
      if let roomDb { record["roomDb"] = roomDb }
      if let firstEnd = phraseEnds.first {
        record["phraseEnded"] = firstEnd
      } else {
        record["phraseEnded"] = NSNull()
      }
      if let mem { record["memoryMB"] = mem }

      if let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
        let line = String(data: data, encoding: .utf8)
      {
        print(line)
      }

      bar.mic.stop()
      hasTask = false
      bar.close()
    }
  }
#endif
