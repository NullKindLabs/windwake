#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore

  /// `--check-screen-switch`: the real capture controller with made-up pictures and defaults of its
  /// own. Shows that the switch decides alone. Takes no picture and opens no window.
  @MainActor enum ScreenSwitchSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-screen-switch")

    static func run() {
      NSApplication.shared.setActivationPolicy(.prohibited)
      Task { @MainActor in await runIfAsked() }
      NSApplication.shared.run()
    }

    private static func selection(_ provider: Provider, account: String) -> ModelSelection {
      let sees = ModelCapabilities(supportsImageInput: true, isVerified: true)
      let model = ModelDescriptor(
        id: "sees", displayName: "Sees", provider: provider, transport: provider.transport,
        capabilities: sees)
      return ModelSelection(
        account: ProviderAccountRef(provider: provider, accountID: account), model: model)
    }

    private static func picture(of app: String, _ bundleID: String, taskID: UUID) -> CapturedFrame {
      CapturedFrame(
        source: .still, targetAppName: app, targetBundleID: bundleID, targetWindowID: 7,
        targetScopeKey: "window:7:\(bundleID)", mimeType: "image/jpeg",
        imageData: Data(repeating: 1, count: 64), width: 64, height: 64, targetApproved: true,
        taskID: taskID)
    }

    static func runIfAsked() async {
      setvbuf(stdout, nil, _IOLBF, 0)
      var failed = false
      func check(_ ok: Bool, _ label: String) {
        print(ok ? "PASS" : "FAIL", label)
        if !ok { failed = true }
      }

      let suite = "windwake.check.screen-switch.\(UUID().uuidString)"
      guard let defaults = UserDefaults(suiteName: suite) else { exit(1) }
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
      // Four sign-ins of one person, as earlier versions stored them.
      let answers = ["hash-a": "yes", "hash-b": "yes", "hash-c": "yes", "hash-d": "yes"]
      defaults.set(answers, forKey: "windwake.capture.visualPermissionByPerson.v1")

      var hasPermission = true
      var chosen: ModelSelection? = selection(.chatGPT, account: "iss|first|sub")
      var said: [String] = []
      func makeController() -> ScreenCaptureController {
        let hooks = CaptureControllerTestHooks(
          preflightPermission: { hasPermission },
          isSecureInputActive: { false },
          resolveRunningApp: { ("test.\($0.lowercased())", nil) })
        let made = ScreenCaptureController(
          replayStore: ScreenReplayStore(rootURL: folder), defaults: defaults, testHooks: hooks)
        made.currentSelection = { chosen }
        made.onStatusMessage = { if !$0.isEmpty { said.append($0) } }
        return made
      }
      var capture = makeController()
      capture.policy.mode = .screenshot
      let screen = ScreenState(app: "Notes", window: "Chart", isBrowser: false, lines: [])
      let apps: Set<String> = ["Notes", "Terminal"]

      /// A new task whose made-up picture goes through the real gate and the last check before sending.
      func maySend(_ app: String = "Notes", _ bundleID: String = "test.notes") -> Bool {
        guard let model = chosen else { return false }
        let id = UUID()
        capture.beginTask(taskID: id, targetAppName: app, allowedApps: apps)
        let verdict = capture.authorizeFrameForTest(
          picture(of: app, bundleID, taskID: id), screen: screen, taskID: id, selection: model,
          allowedApps: apps)
        guard case .success(let frame) = verdict else { return false }
        let isAllowed = capture.confirmUploadStillAllowed(
          frame: frame, screen: screen, taskID: id, selection: model, allowedApps: apps)
        let mayLeave = capture.imageSendGuard(
          frame: frame, screen: screen, taskID: id, selection: model, allowedApps: apps)
        return isAllowed && mayLeave?() == true
      }
      /// What a turn of a task gets. Never called where a real picture could be taken.
      func turn() async -> VisualHookOutcome {
        let id = UUID()
        capture.beginTask(taskID: id, targetAppName: "Notes", allowedApps: apps)
        return await capture.prepareVisualContext(
          for: screen, goal: "look at this chart", taskID: id, selection: chosen, allowedApps: apps)
      }

      check(capture.seesScreen(.chatGPT), "four old yes answers switch ChatGPT on")
      check(!capture.seesScreen(.go), "OpenCode Go stays off")
      check(maySend(), "on: the picture may go to ChatGPT")
      check(!maySend("Terminal", "com.apple.Terminal"), "on: an excluded app is still refused")

      chosen = selection(.chatGPT, account: "iss|second|other")
      capture.invalidateVisualConsentAfterProviderSelectionChange()
      check(maySend(), "another ChatGPT account stays on without a question")
      capture = makeController()
      check(capture.seesScreen(.chatGPT) && maySend(), "a new start stays on")

      chosen = selection(.go, account: "default")
      capture.invalidateVisualConsentAfterProviderSelectionChange()
      check(!maySend(), "the switch of ChatGPT opens nothing for OpenCode Go")

      chosen = nil
      if case .none = await turn() { check(true, "This Mac only: nothing is taken") } else {
        check(false, "This Mac only: nothing is taken")
      }

      chosen = selection(.chatGPT, account: "iss|first|sub")
      let id = UUID()
      capture.beginTask(taskID: id, targetAppName: "Notes", allowedApps: apps)
      if let model = chosen, case .success(let frame) = capture.authorizeFrameForTest(
        picture(of: "Notes", "test.notes", taskID: id), screen: screen, taskID: id, selection: model,
        allowedApps: apps)
      {
        let mayLeave = capture.imageSendGuard(
          frame: frame, screen: screen, taskID: id, selection: model, allowedApps: apps)
        let before = mayLeave?()
        capture.setSeesScreen(false, for: .chatGPT)
        check(before == true && mayLeave?() == false, "switching off stops a picture on its way")
      } else {
        check(false, "switching off stops a picture on its way")
      }

      said = []
      for mode in [ObservationMode.screenshot, .live, .adaptive] {
        capture.policy.mode = mode
        let outcome = await turn()
        if case .none = outcome { check(true, "off: \(mode.title) takes nothing and notes nothing") } else {
          check(false, "off: \(mode.title) takes nothing and notes nothing")
        }
      }
      check(!maySend(), "off: a picture would be refused")
      hasPermission = false
      _ = await turn()
      check(said.isEmpty, "off: not a word about pictures or Screen Recording during a task")
      check(!capture.showsLocalPreview && capture.pendingPreviewFrame == nil, "no preview opens by itself")

      capture.policy.mode = .screenshot
      capture.setSeesScreen(true, for: .chatGPT)
      if case .noteOnly = await turn() { check(true, "on without Screen Recording: a note, the task goes on") } else {
        check(false, "on without Screen Recording: a note, the task goes on")
      }

      hasPermission = true
      _ = maySend()
      capture.revokeAllConsent()
      check(!capture.seesScreen(.chatGPT) && !maySend(), "Revoke switches off")
      capture = makeController()
      check(!capture.seesScreen(.chatGPT), "and stays off after a new start")

      capture.emergencyStop()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
      print(failed ? "FAILED" : "ALL PASSED")
      exit(failed ? 1 : 0)
    }
  }
#endif
