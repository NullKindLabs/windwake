#if DEBUG
  import AVFoundation
  import OpenfallCore

  /// `--hear-wav FILE…`: plays recordings in real time into the real microphone code, with the real
  /// recognizers, and prints when each step runs. Nothing is opened, and no model or microphone is
  /// used. A file "x.wav" may have "x.txt" beside it with the second each part of the sentence ends.
  @MainActor enum LiveSmoke {
    static func runIfAsked() async {
      guard let flag = CommandLine.arguments.firstIndex(of: "--hear-wav") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      let options = CommandLine.arguments[(flag + 1)...]
      let usesWhisperOnly = options.contains("--whisper-only")
      let speech = LocalSpeechService.shared
      await speech.refresh()
      print("speech ready:", speech.isReady, speech.selectedModel?.displayName ?? "-")
      for path in options where !path.hasPrefix("--") {
        await hear(URL(filePath: path), isWhisperOnly: usesWhisperOnly)
      }
      exit(0)
    }

    private static func memory() -> String {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
      let size = Int(count)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: size) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      return result == KERN_SUCCESS ? "\(info.phys_footprint / 1_048_576) MB" : "?"
    }

    private static func hear(_ file: URL, isWhisperOnly: Bool) async {
      guard let audio = try? AVAudioFile(forReading: file), audio.processingFormat.sampleRate == 16_000,
        let buffer = AVAudioPCMBuffer(
          pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)),
        (try? audio.read(into: buffer)) != nil, let data = buffer.floatChannelData?[0]
      else { return print("FAIL cannot read", file.lastPathComponent) }
      let quiet = [Float](repeating: 0.0002, count: 16_000 / 2)
      let samples = quiet + Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
      print("\n——", file.lastPathComponent)
      if let marks = try? String(
        contentsOf: file.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)
      {
        print(marks.trimmingCharacters(in: .newlines))
      }

      let bar = QuickBar(isCheck: true)
      bar.mic.live.isOn = !isWhisperOnly
      var start = ContinuousClock.now
      func now() -> String {
        // The half second of quiet before the first word does not count.
        String(format: "%6.2f s", (ContinuousClock.now - start) / .seconds(1) - 0.5)
      }
      var hasTask = false
      bar.isAgentActive = { hasTask }
      bar.perform = { route, _ in
        switch route {
        case .open(let app): print(now(), "DID  open", app)
        case .search(let query): print(now(), "DID  search the web:", query)
        case .site(let site): print(now(), "DID  go to", site.url.absoluteString, "in", site.browser ?? "-")
        default: break
        }
        try await Task.sleep(for: .milliseconds(150))
      }
      bar.startAgent = { goal, _ in
        print(now(), "TASK", goal)
        hasTask = true
        return nil
      }
      bar.startEarlyAgent = { goal, _, already in
        print(now(), "TASK early:", goal, "· done:", already)
        hasTask = true
        return nil
      }
      bar.hearMore = { goal, isComplete, _ in
        print(now(), "TASK hears", isComplete ? "all:" : "more:", goal)
        return true
      }
      bar.open()
      bar.listen()
      bar.mic.startWithoutMicrophone()
      try? await Task.sleep(for: .milliseconds(700))
      let follow = bar.mic.onLive
      var last = ""
      bar.mic.onLive = { live in
        let line = live.text + (live.isLast ? " ■" : live.quietSeconds > 0 ? " …" : "")
        if line != last { print(now(), "     ", line) }
        last = line
        follow?(live)
      }
      let final = bar.mic.onFinalOutcome
      bar.mic.onFinalOutcome = { outcome in
        print(now(), "FINAL", outcome.final?.text ?? "-")
        final?(outcome)
      }
      start = .now
      let first = start
      let step = 1_600
      var at = 0
      while at < samples.count + 16_000 * 4 {
        let part = at < samples.count
          ? Array(samples[at..<min(at + step, samples.count)])
          : [Float](repeating: 0.0002, count: step)
        bar.mic.receive(part)
        at += step
        try? await Task.sleep(until: first + .milliseconds(at / 16))
      }
      print("        bar says:", bar.message, "· draft:", bar.text.isEmpty ? "-" : bar.text, "· memory", memory())
      bar.mic.stop()
      hasTask = false
      bar.close()
    }
  }
#endif
