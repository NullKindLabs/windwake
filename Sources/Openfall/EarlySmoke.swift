#if DEBUG
  import AppKit
  import OpenfallCore

  /// `--early-speech`: says requests word by word to the real bar, speech tracker and agent loop, and
  /// checks what the task does before the last word. No microphone, apps, model or network.
  @MainActor enum EarlySmoke {
    @MainActor private final class ChatWorld: AgentWorld {
      var performed: [AgentStep] = []
      func resolveApp(_ name: String) -> String? { name }
      func observe() async throws -> ScreenState {
        ScreenState(
          app: "Microsoft Teams", window: "Chat",
          lines: [
            .control(ScreenControl(id: 1, kind: .item, label: "Sam")),
            .control(ScreenControl(id: 2, kind: .area, label: "Type a message")),
          ])
      }
      func perform(_ step: AgentStep, on screen: ScreenState) async throws { performed.append(step) }
    }

    private actor Brain: AgentBrain {
      private var replies = [
        #"{"do":"click","id":1}"#, #"{"do":"type","id":2,"text":"Hi"}"#,
        #"{"do":"type","id":2,"text":"Hi"}"#, #"{"do":"answer","text":"Done."}"#,
      ]
      func reply(system: String, user: String) async throws -> (String, tokens: Int) {
        // As a real model would, it says again what was not done.
        if user.contains("Type “Hi”") { return (replies[3], 1) }
        return (user.contains("Click") ? replies[1] : replies[0], 1)
      }
    }

    @MainActor private final class Stage {
      let world = ChatWorld()
      let loop: AgentLoop
      let bar = QuickBar(isCheck: true)
      var early: [(goal: String, already: [String])] = []
      var late: [String] = []
      var routes: [BarRoute] = []
      var failsToOpen = false
      /// "Safari" for an app, the host and query for a page.
      var did: [String] {
        routes.map {
          switch $0 {
          case .open(let app): return app
          case .search(let query): return "web " + query
          case .site(let site): return (site.url.host() ?? "") + (site.url.query().map { "?" + $0 } ?? "")
          default: return "\($0)"
          }
        }
      }
      private var tracker = SpeechIncrementalTracker()
      private var id = UUID()
      private var revision = 0

      init() {
        loop = AgentLoop(world: world)
        loop.approvals = { Approvals(everyday: false, serious: false) }
        bar.setVoiceTestState(
          readiness: .ready(
            installedCount: 1, activeModelID: "whisper-small-q5_1", modelDisplayName: "Whisper Small"))
        bar.task = loop
        bar.isAgentActive = { [loop] in loop.state.isActive }
        bar.perform = { [weak self] route, _ in
          self?.routes.append(route)
          if let self, self.failsToOpen { throw Problem("It did not open.") }
        }
        bar.startAgent = { [weak self] goal, _ in
          self?.late.append(goal)
          self?.loop.start(goal: goal, granted: ["Microsoft Teams"], brain: Brain())
          return nil
        }
        bar.startEarlyAgent = { [weak self] goal, _, already in
          self?.early.append((goal, already))
          self?.loop.start(
            goal: goal, granted: ["Microsoft Teams"], brain: Brain(), isHearing: true,
            already: already,
            isGuess: self?.bar.earlyIsGuess == true)
          return nil
        }
        bar.hearMore = { [weak self] goal, isComplete, isCorrected in
          self?.loop.hear(
            goal, isComplete: isComplete, isCorrected: isCorrected, granted: ["Microsoft Teams"])
            ?? false
        }
        bar.steerAgentWithSource = { [weak self] text, id, _ in
          self?.loop.appendClause(text, id: id)
          return nil
        }
        loop.onChange = { [weak self] in self?.bar.agentChanged($0) }
        bar.open()
        bar.listen()
      }

      /// The words arrive one after the other, as they do from the microphone.
      func say(_ words: String, upTo limit: Int = .max) async {
        id = UUID()
        revision = 0
        tracker.beginUtterance(id: id)
        let all = words.split(separator: " ")
        for count in 1...min(all.count, limit) {
          revision += 1
          bar.applyPartialOutcome(
            tracker.ingestPartial(
              all.prefix(count).joined(separator: " "), utteranceID: id, revision: revision,
              timestampSeconds: Double(revision) * 0.4))
          try? await Task.sleep(for: .milliseconds(15))
        }
      }

      /// Live words, growing one by one, the way `MicListener` tells them.
      func hearLive(_ words: String, ends: Bool = true) async {
        id = UUID()
        tracker.beginUtterance(id: id)
        let all = words.split(separator: " ")
        for count in 1...all.count {
          let text = all.prefix(count).joined(separator: " ")
          bar.followLive(.init(utteranceID: id, text: text, quietSeconds: 0, isLast: false))
          bar.applyPartialOutcome(
            tracker.ingestPartial(
              text, utteranceID: id, revision: count, timestampSeconds: Double(count) * 0.4))
          try? await Task.sleep(for: .milliseconds(8))
        }
        guard ends else { return }
        // Searches go out only for words that were heard clearly.
        bar.followLive(.init(utteranceID: id, text: words, quietSeconds: 0.5, isConfident: true, isLast: true))
        try? await Task.sleep(for: .milliseconds(60))
      }

      /// What the fast pass over the audio reads when the speaker pauses.
      func pause(_ words: String) async {
        id = UUID()
        tracker.beginUtterance(id: id)
        bar.thinkAhead(words, of: id)
        try? await Task.sleep(for: .milliseconds(60))
      }

      func end(_ words: String, uncertain: Bool = false, joined: String? = nil) {
        let outcome = tracker.ingestFinal(
          words, utteranceID: id, isUncertain: uncertain, timestampSeconds: 30)
        bar.applyFinalOutcome(outcome)
        bar.applyStableClauses(outcome.stableClauses)
        bar.heard(joined ?? words)
      }

      func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<150 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
      }
      func settle() async { try? await Task.sleep(for: .milliseconds(200)) }
      func close() {
        loop.stop()
        bar.close()
      }
    }

    /// Plain steps run while the sentence is still being said, each of them once.
    private static func steps(_ check: (Bool, String, Stage) -> Void) async throws {
      let wiki = "en.wikipedia.org"
      let all = "Hey open Safari and then go to Wikipedia and then search about cricket"

      var stage = Stage()
      await stage.hearLive("Hey open Safari and", ends: false)
      _ = await stage.wait { !stage.routes.isEmpty }
      check(stage.did == ["Safari"], "opens the app mid-sentence", stage)
      stage.close()

      stage = Stage()
      await stage.hearLive(all, ends: false)
      _ = await stage.wait { stage.routes.count == 2 }
      check(stage.did == ["Safari", wiki], "goes on, but waits for the end of a search", stage)
      stage.close()

      stage = Stage()
      await stage.hearLive(all)
      _ = await stage.wait { stage.routes.count == 3 }
      let done = ["Safari", wiki, wiki + "?search=cricket"]
      check(stage.did == done, "does all three", stage)
      // The other recognizer writes it differently.
      stage.end("Okay, open Safari. And then go to Wikipedia, and then search about crickets.")
      await stage.settle()
      check(stage.did == done && stage.early.isEmpty && stage.late.isEmpty, "nothing twice", stage)
      check(stage.bar.text.isEmpty && stage.bar.isListening, "ready for the next one", stage)
      // The next phrase goes on where this one ended.
      await stage.hearLive("Search for tennis")
      _ = await stage.wait { stage.routes.count == 4 }
      check(stage.did.last == wiki + "?search=tennis", "remembers the site", stage)
      stage.close()

      stage = Stage()
      await stage.hearLive("Open Safari and then go to Wikipedia")
      stage.end("Open Notes and then go to Wikipedia")
      await stage.settle()
      check(
        stage.did == ["Safari", wiki] && stage.bar.message.contains("Did you mean Notes"),
        "asks about what may have been misheard, and does not guess", stage)
      stage.close()

      stage = Stage()
      await stage.hearLive("Open Safari no open Notes")
      _ = await stage.wait { !stage.routes.isEmpty }
      stage.end("Open Safari, no, open Notes.")
      await stage.settle()
      check(stage.did == ["Notes"], "follows a change of mind", stage)
      stage.close()

      for words in ["Don't open Safari", "How do I open Safari", "Open Safari settings"] {
        stage = Stage()
        await stage.hearLive(words)
        await stage.settle()
        check(stage.routes.isEmpty, "leaves alone: " + words, stage)
        stage.close()
      }

      // The rest is for a task, which knows what was done.
      let whole = "Open Safari and then go to Wikipedia and tell me who founded it"
      stage = Stage()
      await stage.hearLive(whole)
      _ = await stage.wait { !stage.early.isEmpty }
      check(stage.did == ["Safari", wiki] && stage.early.count == 1, "one task for the rest", stage)
      check(
        stage.early[0].already == ["Opened Safari", "Opened Wikipedia (\(wiki)) in Safari"],
        "the task knows what was done", stage)
      stage.end(whole)
      await stage.settle()
      check(stage.did.count == 2 && stage.early.count == 1 && stage.late.isEmpty, "still one", stage)
      check(!stage.loop.isHearing, "the task got the last word", stage)
      stage.close()

      // What did not work is never told as done.
      stage = Stage()
      stage.failsToOpen = true
      await stage.hearLive("Open Safari and tell me what is new there")
      _ = await stage.wait { !stage.early.isEmpty }
      check(stage.early.first?.already == [], "a failed step is left to the task", stage)
      stage.close()

      stage = Stage()
      stage.bar.isPatient = true
      await stage.hearLive(all)
      await stage.settle()
      check(stage.routes.isEmpty, "patient mode waits for the end", stage)
      stage.close()
    }

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--early-speech") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      let typed = AgentStep.type(id: 2, text: "Hi", submit: false)
      let whole = "Go to Teams and find the chat with Sam and then say hi to him"
      var failures = 0
      func check(_ ok: Bool, _ what: String, _ stage: Stage) {
        guard !ok else { return print("ok", what) }
        print(
          "FAIL", what, "· early", stage.early, "· late", stage.late, "· did", stage.world.performed,
          "· state", stage.loop.state, "· goal", stage.loop.goal, "· text", stage.bar.text, "·",
          stage.bar.message)
        failures += 1
      }

      do {
        let local = Stage()
        local.bar.localPredictionEnabled = true
        await local.hearLive("Open Calculator")
        check(local.bar.localPredictor.prepared != nil && local.did == ["Calculator"] && local.early.isEmpty,
          "app dispatched before final without contacting a provider", local)
        local.end("Open calculator.")
        _ = await local.wait { !local.did.isEmpty }
        await local.settle()
        check(local.did == ["Calculator"] && local.late.isEmpty && local.early.isEmpty,
          "final transcript never repeats the app dispatch", local)
        local.close()

        let remote = Stage()
        remote.bar.localPredictionEnabled = true
        remote.bar.startsWhileSpeaking = false
        await remote.hearLive(whole)
        check(remote.early.isEmpty && remote.late.isEmpty && remote.did.isEmpty,
          "a partial compound command stays on device", remote)
        remote.end("Never mind")
        await remote.settle()
        check(remote.early.isEmpty && remote.late.isEmpty && remote.did.isEmpty,
          "withdrawn intent never leaves the bar", remote)
        remote.close()

        // The words at a pause let the task think, and only that.
        let ahead = Stage()
        ahead.bar.localPredictionEnabled = true
        await ahead.pause("Find the chat with Sam and say hi")
        _ = await ahead.wait { !ahead.early.isEmpty }
        await ahead.settle()
        check(ahead.early.count == 1 && ahead.world.performed.isEmpty && ahead.loop.isHearing,
          "thinks at a pause and does nothing", ahead)
        ahead.end("find the chat with Sam, and say hi.")
        check(await ahead.wait { ahead.world.performed.first == .click(1) }, "acts after the final text", ahead)
        check(ahead.late.isEmpty && ahead.loop.discardedPlanCount == 0, "other commas ask no model again", ahead)
        ahead.close()

        let changed = Stage()
        changed.bar.localPredictionEnabled = true
        await changed.pause("Find the chat with Sam and say hi")
        _ = await changed.wait { !changed.early.isEmpty }
        changed.end("Never mind")
        await changed.settle()
        check(changed.world.performed.isEmpty && !changed.loop.state.isActive, "never mind drops the guess", changed)
        changed.close()

        let risky = Stage()
        risky.bar.localPredictionEnabled = true
        await risky.pause("Find the chat with Sam and delete it")
        await risky.settle()
        check(risky.early.isEmpty, "risky words are not thought about early", risky)
        risky.close()
      }

      // The first step runs while the user speaks, the writing only after the last word.
      var stage = Stage()
      await stage.say(whole)
      check(stage.early.count == 1 && stage.late.isEmpty, "starts before the end", stage)
      _ = await stage.wait { !stage.world.performed.isEmpty }
      await stage.settle()
      check(stage.world.performed == [.click(1)], "works on, but writes nothing yet", stage)
      check(stage.bar.isListening && stage.loop.isHearing, "keeps listening", stage)
      stage.end(whole)
      check(await stage.wait { !stage.loop.state.isActive }, "ends by itself", stage)
      check(stage.world.performed == [.click(1), typed], "writes after the last word", stage)
      check(stage.loop.goal == whole && stage.late.isEmpty, "one task with the whole request", stage)
      check(stage.bar.early == nil && stage.bar.text.isEmpty, "leaves no draft", stage)
      stage.close()

      // Stop in the middle of a sentence is final.
      stage = Stage()
      await stage.say(whole)
      stage.bar.stopActiveTask()
      stage.end(whole)
      await stage.settle()
      check(
        !stage.loop.state.isActive && stage.late.isEmpty && !stage.bar.isStarting,
        "stop drops the rest of the sentence", stage)
      // … and only of that sentence.
      await stage.say("Go to Teams and find the chat with Sam", upTo: 4)
      stage.end("Go to Teams and find the chat with Sam")
      check(await stage.wait { stage.late.count + stage.early.count == 2 }, "the next one starts", stage)
      stage.close()

      // Taken back.
      stage = Stage()
      await stage.say(whole)
      stage.end("never mind")
      await stage.settle()
      check(!stage.loop.state.isActive && stage.late.isEmpty, "never mind stops it", stage)
      stage.close()

      // Unclear words are shown first; Return goes on with them.
      stage = Stage()
      await stage.say(whole)
      stage.end(whole, uncertain: true)
      await stage.settle()
      check(
        stage.loop.isHearing && !stage.world.performed.contains(typed)
          && (stage.bar.text == whole || stage.bar.pendingReview?.words == whole),
        "unclear words wait for a yes", stage)
      stage.bar.confirmPendingReview()
      check(await stage.wait { stage.world.performed.contains(typed) }, "a yes goes on", stage)
      stage.close()

      // A pause in the middle: the rest comes as a phrase of its own.
      stage = Stage()
      await stage.say("Go to Teams and find the chat with Sam and then open the")
      stage.end("Go to Teams and find the chat with Sam and then open the")
      await stage.settle()
      check(stage.loop.isHearing && stage.early.count == 1, "half a request goes on", stage)
      await stage.say("files tab")
      stage.end("files tab")
      check(await stage.wait { !stage.loop.isHearing }, "the rest completes it", stage)
      check(stage.loop.goal.hasSuffix("open the files tab"), "with all its words", stage)
      stage.close()

      // What the bar opened by itself is told to the task.
      stage = Stage()
      await stage.say("Search for weather in Paris and then find the chat with Sam and then say hi")
      check(stage.early.count <= 1, "at most one early task", stage)
      stage.close()

      // Risky from the start: nothing begins early.
      stage = Stage()
      await stage.say("Delete the last report and then go to Teams and find the chat with Sam")
      check(stage.early.isEmpty && stage.loop.state == .idle, "risky words start nothing early", stage)
      stage.close()

      // Patient mode waits for the end.
      stage = Stage()
      stage.bar.isPatient = true
      await stage.say(whole)
      check(stage.early.isEmpty, "patient mode starts nothing early", stage)
      stage.close()

      try? await steps(check)
      print(failures == 0 ? "PASS early speech" : "FAIL early speech (\(failures))")
      exit(failures == 0 ? 0 : 1)
    }
  }
#endif
