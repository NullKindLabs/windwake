import Foundation
import OpenfallCore

/// Offline contract tests for spoken directive classification and routing.
struct VoiceDirectiveIntentTests {
  private func expectIntent(
    _ text: String,
    _ expected: VoiceDirectiveIntent,
    isFinal: Bool = false,
    file: StaticString = #file,
    line: UInt = #line
  ) {
    let actual = VoiceDirectiveIntent.classify(text, isFinal: isFinal)
    if actual != expected {
      fatalError("classify(\(text.debugDescription)) == \(actual), expected \(expected)", file: file, line: line)
    }
    // Both stable and final pathways classify complete/local/hold intent identically except
    // possibly for the hold reason on a dangling (maybe unfinished) stable phrase.
    if case .hold(.ambiguous) = expected, isFinal == false {
      let finalActual = VoiceDirectiveIntent.classify(text, isFinal: true)
      if case .hold = finalActual {} else {
        fatalError("Final pathway did not hold \(text.debugDescription): \(finalActual)", file: file, line: line)
      }
    } else {
      expect(
        VoiceDirectiveIntent.classify(text, isFinal: true) == expected,
        "final pathway agrees for \(text.debugDescription)", file: file, line: line)
    }
  }

  func completeContinuationsAppendAndExplicitReplacementCorrects() {
    expectIntent("and then search for Devansh", .appendClause)
    expectIntent("and then search for Devansh", .appendClause, isFinal: true)
    expectIntent("search for Devansh", .appendClause)
    expectIntent("also open Notes", .appendClause)
    expectIntent("then check the weather", .appendClause)
    expectIntent("search for Devansh and then open Notes", .appendClause)

    expectIntent("actually search for Rahul instead", .correction)
    expectIntent("actually search for Rahul instead", .correction, isFinal: true)
    expectIntent("search for Rahul instead", .correction)
    expectIntent("search for Rahul instead of Devansh", .correction)
    expectIntent("I meant search for Rahul", .correction)
    expectIntent("wait, no, search for Rahul", .correction)
    expectIntent("wait no search for Rahul", .correction)
    expectIntent("sorry, I meant Rahul", .correction)
    expectIntent("scratch that, open Notes", .correction)
    expectIntent("change that to Rahul", .correction)
    expectIntent("make that Notes", .correction)
    expectIntent("wait, search for Rahul", .correction)
    expectIntent("no, search for Rahul", .correction)

    // A correction marker without replacement content is incomplete, not a correction.
    expectIntent("actually", .hold(.incomplete))
    expectIntent("instead", .hold(.incomplete))
    expectIntent("wait no", .hold(.incomplete))
    expectIntent("no wait", .hold(.incomplete))
    expectIntent("I meant", .hold(.incomplete))
    expectIntent("search for Rahul actually", .hold(.incomplete))
    expectIntent("and then search for", .hold(.incomplete))
    expectIntent("search for", .hold(.incomplete))
    expectIntent("open the", .hold(.incomplete))

    // "wait" alone is discourse, not a wait instruction or correction.
    expectIntent("wait", .hold(.ambiguous))
    expectIntent("Wait.", .hold(.ambiguous))
    expectIntent("hold on", .hold(.ambiguous))
    expectIntent("no", .hold(.ambiguous))
    expectIntent("sorry", .hold(.ambiguous))
    expectIntent("um", .hold(.empty))
    expectIntent("", .hold(.empty))
    expectIntent("   ", .hold(.empty))
    expectIntent("[BLANK_AUDIO]", .hold(.empty))

    // "wait for ..." remains a real instruction to wait for something.
    expectIntent("wait for the page", .appendClause)
    expectIntent("wait for the page to load", .appendClause)
  }

  /// Said in a hurry, "stop" comes with company. All of it must stop the task.
  func stopInOtherWords() {
    for text in [
      "stop stop", "Stop, stop, stop!", "stop that", "stop doing that", "stop right there",
      "stop what you're doing", "no stop", "no, stop", "wait, stop", "okay stop now", "just stop",
      "don't", "don't do that", "no, don't do that", "cancel this", "cancel everything", "abort",
    ] {
      expectIntent(text, .local(.stop))
      var buffer = VoiceTurnBuffer()
      expect(
        buffer.ingestFinal(text, isUncertain: false, busy: true).action == .stopped,
        "turn buffer stops on \(text)")
      expect(SpeechSegmenter.isFastStopPhrase(text), "ends promptly: \(text)")
    }
    for text in [
      "don't stop", "stop the music", "stop the video", "stop at the next page",
      "tell Sam to stop", "search for bus stop", "stop sharing my screen",
    ] {
      expect(!SpokenRequest.isStopCommand(text), "not a stop: \(text)")
      expect(VoiceDirectiveIntent.classify(text) != .local(.stop), "not a stop: \(text)")
    }
  }

  /// "Wait" holds the running task, but only once it is all that was said.
  func waitPausesARunningTask() {
    func intent(
      _ text: String, _ pathway: VoiceDirectivePathway = .finalTranscript,
      _ host: VoiceDirectiveHostState = .active
    ) -> VoiceDirectiveIntent {
      VoiceDirectiveIntent.resolve(text, pathway: pathway, host: host).intent
    }
    for text in ["wait", "Wait.", "hold on", "okay, hold on", "hang on a second", "one moment"] {
      expect(intent(text) == .local(.pause), "pauses: \(text)")
      expect(intent(text, .stableClause) == .hold(.ambiguous), "may go on: \(text)")
      expect(intent(text, .finalTranscript, .idle) == .hold(.ambiguous))
      expect(intent(text, .finalTranscript, .confirming) == .hold(.confirmationPending))
    }
    expect(intent("no") == .hold(.ambiguous))
    expect(intent("wait for the page to load") == .appendClause)
  }

  /// A correction throws away earlier follow-ups, so marker words inside content must not be one.
  func markerWordsInsideContentAreNotCorrections() {
    for text in [
      "also tell Sam to wait for me at the gate", "tell Sam to wait",
      "and tell Priya I would rather meet on Friday",
      "then write that I actually finished the report", "and make that text bold",
      "and open the wait list page", "then wait for the page and scroll down",
      "open the page, wait for it to load, then scroll", "wait 5 seconds",
      "tell her we use Figma instead of Sketch", "no problem, open Notes",
      "don't forget to add milk", "also don't use emojis",
    ] {
      expectIntent(text, .appendClause)
    }
    for text in [
      "open Notes, actually open Calendar", "search for Devansh no wait search for Rahul",
      "tell Sam I'm late, wait, tell him I'm early", "send it to Rahul instead",
      "okay, um, actually open Safari", "and actually open Safari",
      "search for Rahul rather than Devansh", "I'd rather you open Notes",
      "don't send that", "do not click the ad",
    ] {
      expectIntent(text, .correction)
    }
    for text in ["don't send that", "no, don't click the ad", "please do not buy it"] {
      expect(VoiceDirectiveIntent.forbids(text), "forbids: \(text)")
    }
    for text in ["don't forget the milk", "don't stop", "tell him don't go", "\"don't send that\""] {
      expect(!VoiceDirectiveIntent.forbids(text), "does not forbid: \(text)")
    }
  }

  func localControls() {
    for text in [
      "stop", "Stop.", "stop please", "please stop", "stop now", "stop it",
      "stop windwake", "windwake stop", "stop openfall", "cancel", "cancel that",
      "never mind", "nevermind", "halt",
    ] {
      expectIntent(text, .local(.stop))
    }
    expectIntent("stop the video", .appendClause)
    expectIntent("stop at the next page", .appendClause)
    expectIntent("cancel my subscription", .appendClause)
    expectIntent("never mind, search for Rahul", .correction)

    for text in [
      "pause", "Pause.", "pause please", "pause now", "pause it", "okay, pause",
      "pause windwake", "windwake pause", "pause the task", "pause openfall",
    ] {
      expectIntent(text, .local(.pause))
    }
    expectIntent("pause the video", .appendClause)
    expectIntent("pause at chapter two", .appendClause)

    for text in [
      "resume", "Resume please.", "resume it", "resume windwake", "windwake resume",
      "resume the task", "continue", "keep going", "carry on",
    ] {
      expectIntent(text, .local(.resume))
    }
    expectIntent("resume the download", .appendClause)
    expectIntent("continue the report", .appendClause)
    expectIntent("keep going until the end", .appendClause)

    for text in [
      "dismiss", "Dismiss.", "dismiss please", "close", "close it", "close windwake",
      "windwake close", "hide windwake", "go away", "goodbye", "bye",
      "that's all", "that is all", "i'm done", "stop listening", "close bar",
    ] {
      expectIntent(text, .local(.dismiss))
    }
    expectIntent("close the tab", .appendClause)
    expectIntent("close Brave", .appendClause)
    expectIntent("hide the sidebar", .appendClause)
  }

  func quotedSpeechIsPayload() {
    expectIntent("search for \"stop\"", .appendClause)
    expectIntent("search for \"actually search for Rahul instead\"", .appendClause)
    expectIntent("type \"wait\"", .appendClause)
    expectIntent("search for 'close'", .appendClause)
    expectIntent("search for “stop”", .appendClause)
    expectIntent("search for ‘wait’", .appendClause)
    expectIntent("search for `actually`", .appendClause)
    expectIntent("type \"don't stop\"", .appendClause)
    expectIntent("read \"I meant it\" aloud", .appendClause)
    expectIntent("search for \"no, wait\"", .appendClause)
    expectIntent("search for \"yes\"", .appendClause)
    expectIntent("search for \"wait\" and then open Notes", .appendClause)

    // Entirely quoted speech has no unquoted command to act on.
    expectIntent("\"stop\"", .hold(.ambiguous))
    expectIntent("\"actually search for Rahul instead\"", .hold(.ambiguous))
    // Approval words stay blocked even when typed by dictation with edge quotes.
    expectIntent("\"yes\"", .blocked(.approval))
  }

  func approvalAndUnsafeInputBlocked() {
    for text in [
      "yes", "Yes please.", "yep", "yeah", "ok", "okay", "allow", "allow once",
      "approve", "approve and run once", "run remaining steps", "confirm",
      "send", "send it", "go ahead", "do it", "do it now", "proceed",
      "yes go ahead", "okay do it", "yes please",
    ] {
      expectIntent(text, .blocked(.approval))
    }
    expectIntent("search for yes", .appendClause)
    expectIntent("type \"yes\"", .appendClause)
    expectIntent("approve and open Notes", .appendClause)

    expectIntent("search\nfor Devansh", .blocked(.unsafeInput))
    expectIntent("search\u{0007}now", .blocked(.unsafeInput))
    expectIntent("search\u{202E}now", .blocked(.unsafeInput))
    expectIntent(String(repeating: "a", count: 1001), .blocked(.unsafeInput))
  }

  func pendingPromptSafety() {
    let id = UUID()
    let confirmation = VoiceDirectiveHostState.confirming
    let question = VoiceDirectiveHostState.asking
    let consent = VoiceDirectiveHostState.visualConsent

    // Approvals are always refused and never resolve a prompt.
    for host in [confirmation, question, consent] {
      let approval = VoiceDirectiveIntent.resolve(
        "yes", id: id, source: .voice, pathway: .finalTranscript, host: host)
      expect(approval.intent == .blocked(.approval))
      expect(approval.id == id)
      expect(approval.directiveText == nil)
    }

    // Non-local instructions wait instead of superseding pending prompts.
    let heldConfirm = VoiceDirectiveIntent.resolve(
      "actually search for Rahul instead", id: id, source: .voice,
      pathway: .finalTranscript, host: confirmation)
    expect(heldConfirm.intent == .hold(.confirmationPending))
    expect(heldConfirm.id == id)

    let heldQuestion = VoiceDirectiveIntent.resolve(
      "and then search for Devansh", id: id, source: .voice,
      pathway: .stableClause, host: question)
    expect(heldQuestion.intent == .hold(.questionPending))

    let heldConsent = VoiceDirectiveIntent.resolve(
      "actually search for Rahul instead", id: id, source: .voice,
      pathway: .finalTranscript, host: consent)
    expect(heldConsent.intent == .hold(.visualConsentPending))

    // Local stop/pause/resume/dismiss stay local even with pending prompts; they neither approve
    // nor answer anything.
    for host in [confirmation, question, consent] {
      for (text, command) in [
        ("stop", VoiceLocalCommand.stop),
        ("pause", .pause),
        ("resume", .resume),
        ("dismiss", .dismiss),
      ] {
        let local = VoiceDirectiveIntent.resolve(
          text, id: id, source: .voice, pathway: .finalTranscript, host: host)
        expect(local.intent == .local(command))
        expect(local.directiveText == nil)
      }
    }
  }

  func stableAndFinalPathwaysPreserveStableIDs() {
    let id = UUID()
    let cases: [(String, VoiceDirectiveIntent)] = [
      ("and then search for Devansh", .appendClause),
      ("actually search for Rahul instead", .correction),
      ("stop", .local(.stop)),
      ("no", .hold(.ambiguous)),
      ("yes", .blocked(.approval)),
    ]
    for pathway in [VoiceDirectivePathway.stableClause, .finalTranscript] {
      for (text, intent) in cases {
        let decision = VoiceDirectiveIntent.resolve(
          "  \(text)  ", id: id, source: .voice, pathway: pathway, host: .active)
        expect(decision.id == id, "ID preserved for \(pathway.rawValue)")
        expect(decision.pathway == pathway)
        expect(decision.source == .voice)
        expect(decision.intent == intent)
        expect(decision.text == text)
        if case .appendClause = intent {
          expect(decision.directiveText == text)
          expect(decision.isModelDirective)
        } else if case .correction = intent {
          expect(decision.directiveText == text)
          expect(decision.isModelDirective)
        } else {
          expect(decision.directiveText == nil)
          expect(!decision.isModelDirective)
        }
      }
    }

    // Re-resolving the same stable clause ID yields an identical decision for dedup.
    let first = VoiceDirectiveIntent.resolve(
      "and then search for Devansh", id: id, source: .voice,
      pathway: .stableClause, host: .active)
    let second = VoiceDirectiveIntent.resolve(
      "and then search for Devansh", id: id, source: .voice,
      pathway: .stableClause, host: .active)
    expect(first == second)
    expect(first.localCommand == nil)
    expect(
      VoiceDirectiveIntent.resolve(
        "pause", id: id, source: .voice, pathway: .stableClause, host: .active
      ).localCommand == .pause)
  }

  func typedBehaviorPreserved() {
    let id = UUID()
    for text in [
      "and then search for Devansh", "actually search for Rahul instead", "stop",
      "wait", "pause", "yes", "search for",
    ] {
      let decision = VoiceDirectiveIntent.resolve(
        text, id: id, source: .typed, pathway: .typed, host: .active)
      expect(decision.intent == .correction, "typed input stays correction: \(text)")
      expect(decision.directiveText == text)
      expect(decision.id == id)
      expect(decision.source == .typed)
    }
  }

  func appModelRoutesBothPathwaysAndDocumentsQuickBarHooks() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let appModel = try String(
      contentsOf: root.appendingPathComponent("Sources/Openfall/AppModel.swift"),
      encoding: .utf8)
    let intentSource = try String(
      contentsOf: root.appendingPathComponent("Sources/OpenfallCore/VoiceDirectiveIntent.swift"),
      encoding: .utf8)

    for token in [
      "VoiceDirectiveIntent.resolve(",
      "pathway: .stableClause",
      "pathway: .finalTranscript",
      "decision.directiveText",
      "VoiceDirectiveHostState(",
      "private func submitVoiceDirective(",
      "private func performVoiceLocalCommand(",
      "private func claimVoiceLocalCommand(",
      "agent.appendClause(",
      "agent.correct(",
      "agent.pause(\"Paused by voice.\")",
      "agent.resume()",
      "stopActiveTask(reason: \"Stopped by voice.\")",
      "dismissOverlay()",
      "if source == .voice",
      "decision.id",
      "handledVoiceLocalIDs",
    ] {
      expect(appModel.contains(token), "AppModel routes \(token)")
    }

    // Stable and final pathways preserve the caller's stable ID.
    expect(appModel.contains("id: id, source: .voice, requireCompleteClause: true"))
    expect(appModel.contains("id: decision.id, source: .voice, requireCompleteClause: true"))
    expect(appModel.contains("id: id ?? UUID()"))

    // Typed directives still reach the original agent.correct path.
    expect(
      appModel.contains(
        "result = agent.correct(\n        instruction, source: source, requireCompleteClause: requireCompleteClause)"
      ))

    // Pending prompts remain gated before interpreting a spoken safe clause.
    expect(
      appModel.contains(
        "guard !self.bar.isConfirming, !self.bar.isAsking, !self.bar.isVisualConsentPending"))
    expect(appModel.contains("snapshot.pendingConfirmationID != nil"))
    expect(appModel.contains("snapshot.pendingQuestionID != nil"))
    expect(appModel.contains("snapshot.pendingVisualConsentID != nil"))

    // Later QuickBar wave's required integration hooks are documented in owned core.
    for token in [
      "QuickBar integration hooks",
      "QuickBar.heard(_:)",
      "QuickBar.applyStableClauses(_:)",
      "stable clause ID",
      "PendingBusyInstruction",
      "answerAgent",
      "Typed input remains untouched",
    ] {
      expect(intentSource.contains(token), "documented QuickBar hook: \(token)")
    }
  }

  func all() throws {
    completeContinuationsAppendAndExplicitReplacementCorrects()
    stopInOtherWords()
    waitPausesARunningTask()
    markerWordsInsideContentAreNotCorrections()
    localControls()
    quotedSpeechIsPayload()
    approvalAndUnsafeInputBlocked()
    pendingPromptSafety()
    stableAndFinalPathwaysPreserveStableIDs()
    typedBehaviorPreserved()
    try appModelRoutesBothPathwaysAndDocumentsQuickBarHooks()
  }
}
