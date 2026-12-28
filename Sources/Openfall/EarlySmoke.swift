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
        bar.perform = { [weak self] route, _ in self?.routes.append(route) }
        bar.startAgent = { [weak self] goal, _ in
          self?.late.append(goal)
          self?.loop.start(goal: goal, granted: ["Microsoft Teams"], brain: Brain())
          return nil
        }
        bar.startEarlyAgent = { [weak self] goal, _, already in
          self?.early.append((goal, already))
          self?.loop.start(
            goal: goal, granted: ["Microsoft Teams"], brain: Brain(), isHearing: true,
            already: already)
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

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--early-speech") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      let typed = AgentStep.type(id: 2, text: "Hi", submit: false)
      let whole = "Go to Teams and find the chat with Sam and then say hi to him"
      func check(_ ok: Bool, _ what: String, _ stage: Stage) {
        guard !ok else { return print("ok", what) }
        print(
          "FAIL", what, "· early", stage.early, "· late", stage.late, "· did", stage.world.performed,
          "· state", stage.loop.state, "· goal", stage.loop.goal, "· text", stage.bar.text, "·",
          stage.bar.message)
        exit(1)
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
        stage.loop.isHearing && !stage.world.performed.contains(typed) && stage.bar.text == whole,
        "unclear words wait for Return", stage)
      stage.bar.submit()
      check(await stage.wait { stage.world.performed.contains(typed) }, "Return goes on", stage)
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

      print("PASS early speech")
      exit(0)
    }
  }
#endif
