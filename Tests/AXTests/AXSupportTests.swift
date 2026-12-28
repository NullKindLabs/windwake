import Foundation

@MainActor @main
struct AXSupportTests {
  private static var passed = 0
  private static var failed = 0

  private static func check(
    _ condition: Bool, _ label: String, file: StaticString = #file, line: UInt = #line
  ) {
    if condition {
      passed += 1
    } else {
      failed += 1
      print("FAIL [\(file):\(line)] \(label)")
    }
  }

  private static func mkdir(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  private static func makeBundle(_ root: URL, named name: String) throws -> URL {
    let app = root.appendingPathComponent("\(name).app", isDirectory: true)
    try mkdir(app.appendingPathComponent("Contents", isDirectory: true))
    return app
  }

  static func main() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("windwake-ax-tests-\(UUID().uuidString)", isDirectory: true)
    try mkdir(temp)
    defer { try? FileManager.default.removeItem(at: temp) }

    // 1. Teams 2 / MSWebView2 is recognized as Chromium/WebView2, not Electron.
    do {
      let teams = try makeBundle(temp, named: "Microsoft Teams")
      try mkdir(
        teams.appendingPathComponent(
          "Contents/Frameworks/MSWebView2.framework", isDirectory: true))
      let names = AXSupport.frameworkNames(in: teams)
      check(names.contains("MSWebView2.framework"), "framework scan finds MSWebView2.framework")
      check(
        AXSupport.pageEngine(bundleIdentifier: "com.microsoft.teams2", bundleURL: teams)
          == .chromium, "Teams with MSWebView2 uses Chromium/Enhanced UI")
      check(
        AXSupport.pageEngine(bundleIdentifier: "com.microsoft.teams2", bundleURL: teams)?.flag
          == "AXEnhancedUserInterface", "Teams page flag is AXEnhancedUserInterface")
      check(
        AXSupport.isEmbeddedWebApp(
          engine: .chromium, bundleIdentifier: "com.microsoft.teams2"),
        "Teams is treated as an embedded web app")
      check(
        AXSupport.selectPageFlag(
          engine: .chromium, advertisedFlags: ["AXEnhancedUserInterface"],
          bundleIdentifier: "com.microsoft.teams2") == "AXEnhancedUserInterface",
        "advertised AXEnhancedUserInterface selects Enhanced UI")
    }

    // 2. Nested WebView helper bundle (Microsoft Edge Framework.framework) is recognized.
    do {
      let teams = try makeBundle(temp, named: "Teams Nested")
      let helper = teams.appendingPathComponent(
        "Contents/Helpers/Microsoft Teams WebView.app", isDirectory: true)
      try mkdir(
        helper.appendingPathComponent(
          "Contents/Frameworks/Microsoft Edge Framework.framework", isDirectory: true))
      let names = AXSupport.frameworkNames(in: teams)
      check(
        names.contains("Microsoft Edge Framework.framework"),
        "framework scan finds nested helper Microsoft Edge Framework.framework")
      check(
        AXSupport.pageEngine(bundleIdentifier: "com.microsoft.teams2", bundleURL: teams)
          == .chromium, "nested Teams WebView helper is Chromium")
    }

    // 3. Electron still uses AXManualAccessibility, including for an arbitrary bundle id.
    do {
      let electron = try makeBundle(temp, named: "Electron App")
      try mkdir(
        electron.appendingPathComponent(
          "Contents/Frameworks/Electron Framework.framework", isDirectory: true))
      check(
        AXSupport.pageEngine(bundleIdentifier: "com.example.electron", bundleURL: electron)
          == .electron, "Electron Framework.framework is detected")
      check(
        AXSupport.pageEngine(bundleIdentifier: "com.example.electron", bundleURL: electron)?.flag
          == "AXManualAccessibility", "Electron uses AXManualAccessibility")
    }

    // 4. Known browser ids, Safari/Firefox exclusions and advertised fallback.
    do {
      check(AXSupport.pageEngine(bundleIdentifier: "com.google.Chrome", bundleURL: nil) == .chromium, "Chrome is Chromium")
      check(AXSupport.pageEngine(bundleIdentifier: "com.apple.Safari", bundleURL: nil) == nil, "Safari does not get an automatic page flag")
      check(AXSupport.pageEngine(bundleIdentifier: "org.mozilla.firefox", bundleURL: nil) == nil, "Firefox does not get an automatic page flag")
      check(AXSupport.pageEngine(bundleIdentifier: "app.zen-browser.zen", bundleURL: nil) == nil, "Zen does not get an automatic page flag")
      check(
        AXSupport.pageEngine(bundleIdentifier: nil, bundleURL: nil) == nil,
        "unknown app without frameworks is not classified")
      check(
        AXSupport.selectPageFlag(
          engine: nil, advertisedFlags: ["AXEnhancedUserInterface"],
          bundleIdentifier: "com.microsoft.teams2") == "AXEnhancedUserInterface",
        "advertised AXEnhancedUserInterface is honored for Teams without framework scan")
      check(
        AXSupport.selectPageFlag(
          engine: nil, advertisedFlags: ["AXEnhancedUserInterface"],
          bundleIdentifier: "com.apple.Safari") == nil,
        "advertised flag does not opt Safari in")
      check(
        AXSupport.selectPageFlag(
          engine: nil, advertisedFlags: ["AXManualAccessibility"],
          bundleIdentifier: "com.example.app") == "AXManualAccessibility",
        "advertised AXManualAccessibility is honored for unknown apps")
      check(
        AXSupport.selectPageFlag(
          engine: .chromium, advertisedFlags: [], bundleIdentifier: "com.microsoft.teams2")
          == "AXEnhancedUserInterface",
        "engine detection wins even when the flag is not listed")
    }

    // 5. Framework scanning is bounded and ignores symlinked helper bundles.
    do {
      let crowded = try makeBundle(temp, named: "Crowded")
      let frameworks = crowded.appendingPathComponent("Contents/Frameworks", isDirectory: true)
      for index in 0..<180 {
        try mkdir(frameworks.appendingPathComponent("F\(index).framework", isDirectory: true))
      }
      let names = AXSupport.frameworkNames(in: crowded)
      check(names.count <= AXSupport.maximumFrameworkEntries, "framework scan count is bounded")
      check(names.count == AXSupport.maximumFrameworkEntries, "framework scan fills to its bound")

      let manyHelpers = try makeBundle(temp, named: "Many Helpers")
      let helpers = manyHelpers.appendingPathComponent("Contents/Helpers", isDirectory: true)
      for index in 0..<48 {
        try mkdir(
          helpers.appendingPathComponent(
            "Helper\(index).app/Contents/Frameworks/MSWebView2.framework",
            isDirectory: true))
      }
      let helperNames = AXSupport.frameworkNames(in: manyHelpers)
      check(
        helperNames.count <= AXSupport.maximumFrameworkEntries,
        "helper framework scan count is bounded")
    }

    // 6. Initialization tracker: bounded attempts, bounded reinspection, no endless writes.
    do {
      let policy = AXInitializationPolicy(
        maximumAttemptsPerCycle: 2, maximumLifetimeAttempts: 3, retryDelayMilliseconds: 750,
        verificationWindowMilliseconds: 6_000, maximumVerificationReads: 20,
        reactivationCooldownMilliseconds: 5_000)
      var tracker = AXInitializationTracker(flag: "AXEnhancedUserInterface", policy: policy)
      check(
        tracker.activation(nowMilliseconds: 0, flagIsOn: false) == .set(flag: "AXEnhancedUserInterface"),
        "first observation sets advertised flag")
      check(
        tracker.activation(nowMilliseconds: 100, flagIsOn: false)
          == .wait(milliseconds: 650),
        "second write waits for the bounded retry delay")
      check(
        tracker.activation(nowMilliseconds: 750, flagIsOn: false)
          == .set(flag: "AXEnhancedUserInterface"),
        "second write occurs after the retry delay")
      check(
        tracker.activation(nowMilliseconds: 1_500, flagIsOn: false)
          == .wait(milliseconds: 4_500),
        "no third write in the same cycle")
      check(
        tracker.activation(nowMilliseconds: 6_000, flagIsOn: false) == .exhausted,
        "cycle stops at verification deadline")
      check(tracker.isExhausted, "tracker reports exhausted")
      check(tracker.totalAttempts == 2, "per-cycle writes are bounded to two")

      var reads = AXInitializationTracker(flag: "AXEnhancedUserInterface", policy: policy)
      _ = reads.activation(nowMilliseconds: 0, flagIsOn: false)
      var lastDecision = AXVerificationDecision.pending
      for index in 0..<policy.maximumVerificationReads {
        lastDecision = reads.recordRead(nowMilliseconds: index, materialized: false)
      }
      check(lastDecision == .exhausted, "reinspection stops at maximum verification reads")
      check(
        reads.recordRead(nowMilliseconds: 1_000, materialized: true) == .materialized,
        "late materialization clears exhaustion")
      check(reads.isMaterialized && !reads.isExhausted, "materialized tree is recorded")
      check(
        reads.activation(nowMilliseconds: 1_100, flagIsOn: true) == .alreadyEnabled,
        "on flag is never rewritten while tree is materialized")

      // Lifetime write bound survives reactivation cooldown.
      var lifetime = AXInitializationTracker(flag: "AXEnhancedUserInterface", policy: policy)
      _ = lifetime.activation(nowMilliseconds: 0, flagIsOn: false)
      _ = lifetime.activation(nowMilliseconds: 750, flagIsOn: false)
      _ = lifetime.activation(nowMilliseconds: 6_000, flagIsOn: false)
      check(
        lifetime.activation(nowMilliseconds: 12_000, flagIsOn: false)
          == .set(flag: "AXEnhancedUserInterface"),
        "one bounded reactivation after cooldown")
      check(lifetime.totalAttempts == 3, "lifetime writes are capped at three")
      _ = lifetime.activation(nowMilliseconds: 12_750, flagIsOn: false)
      _ = lifetime.activation(nowMilliseconds: 18_000, flagIsOn: false)
      check(
        lifetime.activation(nowMilliseconds: 60_000, flagIsOn: false) == .exhausted,
        "no reactivation after lifetime write cap")
      check(lifetime.totalAttempts == 3, "lifetime cap is never exceeded")

      // Materialized flag later dropped: bounded reinitialization, not a hot loop.
      var dropped = AXInitializationTracker(flag: "AXEnhancedUserInterface", policy: policy)
      check(
        dropped.activation(nowMilliseconds: 0, flagIsOn: false)
          == .set(flag: "AXEnhancedUserInterface"), "initial write")
      _ = dropped.recordRead(nowMilliseconds: 100, materialized: true)
      check(dropped.isMaterialized, "first tree ready")
      let redo = dropped.activation(nowMilliseconds: 2_000, flagIsOn: false)
      check(redo == .set(flag: "AXEnhancedUserInterface"), "dropped opt-in is reinitialized once")
      check(dropped.totalAttempts == 2, "reinitialization consumes lifetime budget")
    }

    // 7. Focus validation refuses non-search, secure, disabled and foreign controls.
    do {
      let pid: Int32 = 4242
      let search = AXFocusedControl(
        pid: pid, role: "AXTextField", subrole: "AXTextField", title: "Search")
      check(
        AXFocusValidator.validate(search, expectedPID: pid, appName: "Microsoft Teams")
          == .verifiedSearchField, "labeled search field is verified")
      let roleSearch = AXFocusedControl(
        pid: pid, role: "AXSearchField", subrole: "AXSearchField", title: "Buscar")
      check(
        AXFocusValidator.validate(roleSearch, expectedPID: pid, appName: "Microsoft Teams")
          == .verifiedSearchField, "AXSearchField role is verified")
      let placeholderSearch = AXFocusedControl(
        pid: pid, role: "AXTextField", subrole: "AXTextField", placeholder: "Search or type")
      check(
        AXFocusValidator.validate(placeholderSearch, expectedPID: pid, appName: "Microsoft Teams")
          == .verifiedSearchField, "search placeholder is verified")
      let identifierSearch = AXFocusedControl(
        pid: pid, role: "AXTextField", subrole: "AXTextField", identifier: "searchbox")
      check(
        AXFocusValidator.validate(identifierSearch, expectedPID: pid, appName: "Microsoft Teams")
          == .verifiedSearchField, "search identifier is verified")

      let compose = AXFocusedControl(
        pid: pid, role: "AXTextArea", subrole: "AXTextArea", title: "Type a message")
      check(
        !AXFocusValidator.validate(compose, expectedPID: pid, appName: "Microsoft Teams").isVerified,
        "message compose area is refused")
      let plainTextField = AXFocusedControl(
        pid: pid, role: "AXTextField", subrole: "AXTextField", title: "Research notes")
      check(
        !AXFocusValidator.validate(plainTextField, expectedPID: pid, appName: "Microsoft Teams")
          .isVerified, "research field is not mistaken for search")
      let secure = AXFocusedControl(
        pid: pid, role: "AXTextField", subrole: "AXSecureTextField", title: "Search password",
        isSecure: true)
      if case .rejected(let reason) = AXFocusValidator.validate(
        secure, expectedPID: pid, appName: "Microsoft Teams")
      {
        check(reason.contains("Password fields are off limits"), "secure field refusal is clear")
      } else {
        check(false, "secure field must be rejected")
      }
      let disabled = AXFocusedControl(
        pid: pid, role: "AXSearchField", subrole: "AXSearchField", isEnabled: false)
      check(
        !AXFocusValidator.validate(disabled, expectedPID: pid, appName: "Microsoft Teams")
          .isVerified, "disabled search field is refused")
      let foreign = AXFocusedControl(pid: pid + 1, role: "AXSearchField", subrole: "AXSearchField")
      if case .rejected(let reason) = AXFocusValidator.validate(
        foreign, expectedPID: pid, appName: "Microsoft Teams")
      {
        check(reason.contains("Focus moved outside"), "foreign focus refusal is clear")
      } else {
        check(false, "foreign pid must be rejected")
      }
      check(
        !AXFocusValidator.validate(nil, expectedPID: pid, appName: "Microsoft Teams").isVerified,
        "missing focus is refused")
    }

    // 8. Search navigation shortcut is only enabled for Teams, and is bounded.
    do {
      let shortcut = AXSearchNavigation.shortcut(forBundleIdentifier: "COM.MICROSOFT.TEAMS2")
      check(shortcut == AXSearchNavigation.teams, "Teams shortcut matches case-insensitively")
      check(shortcut?.keyCode == 14 && shortcut?.usesCommand == true, "Teams shortcut is Command-E")
      check(
        AXSearchNavigation.shortcut(forBundleIdentifier: "com.apple.Safari") == nil,
        "no search navigation shortcut for arbitrary apps")
      check(
        AXSearchNavigation.focusPollIntervalMilliseconds > 0
          && AXSearchNavigation.maximumFocusChecks > 0
          && AXSearchNavigation.focusTimeoutMilliseconds > 0,
        "focus verification polling is bounded")
    }

    // 9. Limitation and fallback messages are explicit and never promise blind input.
    do {
      let missing = AXSupport.observationNotice(
        appName: "Microsoft Teams", flag: "AXEnhancedUserInterface", attempts: 2,
        hasWebArea: false, hasSearchField: false, fallbackAvailable: true)
      check(missing?.contains("no search field or web area") == true, "missing-page notice names search and web area")
      check(missing?.contains("AXEnhancedUserInterface") == true, "notice names the attempted flag")
      check(missing?.contains("bounded") == true, "notice says initialization is bounded")
      check(missing?.contains("Nothing was typed or sent") == true, "notice promises no input/send")
      check(missing?.contains("Verified search fallback") == true, "notice documents fallback")
      check(missing?.count ?? 999 < 300, "notice stays readable in one rendered line")
      check(
        AXSupport.observationNotice(
          appName: "Teams", flag: nil, attempts: 0, hasWebArea: false, hasSearchField: false,
          fallbackAvailable: false)?.contains("Ask the user") == true,
        "notice without fallback asks the user")
      check(
        AXSupport.observationNotice(
          appName: "Teams", flag: "AXEnhancedUserInterface", attempts: 1, hasWebArea: true,
          hasSearchField: false, fallbackAvailable: true) == nil,
        "observation notice is only for missing search and web area")
      let fallback = AXSupport.searchFallbackNotice(
        appName: "Microsoft Teams", shortcutLabel: "Command-E")
      check(fallback.contains("Command-E"), "fallback note names the shortcut")
      check(fallback.contains("verifying focus"), "fallback note explains focus verification")
      check(fallback.contains("nothing is typed or sent"), "fallback note promises no blind input")
      check(
        AXSupport.searchFallbackFailure(appName: "Microsoft Teams", reason: "Focus stayed on a message box.")
          .contains("Nothing was typed or sent"), "fallback failure promises no input")
      check(
        AXSupport.searchFallbackSubmitRefusal(appName: "Microsoft Teams")
          .contains("never presses Return or sends"), "submit refusal is explicit")
      check(
        AXSupport.searchFallbackNewlineRefusal(appName: "Microsoft Teams")
          .contains("never presses Return or sends"), "newline refusal is explicit")
      check(
        AXSupport.missingSearchFieldNotice(appName: "Microsoft Teams")
          .contains("exposed no search field"), "missing-search notice names the limitation")
      check(
        AXSupport.missingSearchFieldNotice(appName: "Microsoft Teams")
          .contains("Nothing was typed or sent"), "missing-search notice promises no input")
    }

    print("AXSupportTests: \(passed) passed, \(failed) failed")
    if failed > 0 { exit(1) }
  }
}
