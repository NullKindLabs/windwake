import Foundation

/// The accessibility opt-in an embedded Chromium engine understands.
enum AXPageEngine: String, Equatable, Sendable {
  /// Browser/WebView2/CEF apps: Chromium reads `AXEnhancedUserInterface` on the app element.
  case chromium
  /// Electron apps: Electron reads `AXManualAccessibility`.
  case electron

  var flag: String {
    switch self {
    case .chromium: AXSupport.enhancedInterfaceFlag
    case .electron: AXSupport.manualAccessibilityFlag
    }
  }
}

/// Pure, testable decisions behind the macOS accessibility initialization, limitation messages
/// and verified search-navigation fallback in `DesktopWorld`/`Desktop`.
enum AXSupport {
  static let enhancedInterfaceFlag = "AXEnhancedUserInterface"
  static let manualAccessibilityFlag = "AXManualAccessibility"
  static let messagingTimeout: Float = 1.0

  static let browserBundleIDs: Set<String> = [
    "com.apple.safari", "com.google.chrome", "com.brave.browser", "com.microsoft.edgemac",
    "org.chromium.chromium", "company.thebrowser.browser", "com.vivaldi.vivaldi",
    "com.operasoftware.opera", "org.mozilla.firefox", "app.zen-browser.zen",
  ]

  static let webView2BundleIDs: Set<String> = [
    "com.microsoft.teams2",
  ]

  static let electronFrameworkName = "Electron Framework.framework"
  static let webView2FrameworkNames: Set<String> = [
    "MSWebView2.framework",
    "Microsoft Edge Framework.framework",
    "WebView2.framework",
    "Chromium Embedded Framework.framework",
    "Chromium.framework",
  ]

  /// Bounds for scanning an app bundle. Real bundles have a handful of frameworks; the walk never
  /// leaves Contents/Frameworks and Contents/Helpers/*.app/Contents/Frameworks.
  static let maximumFrameworkEntries = 128
  static let maximumHelperApps = 32

  static func isBrowser(_ id: String?) -> Bool {
    browserBundleIDs.contains(id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
  }

  static func isExcludedFromAutomaticFlag(_ id: String?) -> Bool {
    let value = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return value == "com.apple.safari" || value.hasPrefix("org.mozilla")
      || value.hasPrefix("app.zen")
  }

  /// Finds Chromium/Electron engines in the regular, helper-app and WebView2 bundle layouts.
  static func pageEngine(bundleIdentifier: String?, bundleURL: URL?) -> AXPageEngine? {
    let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard !isExcludedFromAutomaticFlag(id) else { return nil }
    if isBrowser(id) { return .chromium }
    if let bundleURL {
      let names = frameworkNames(in: bundleURL)
      if names.contains(where: { $0.caseInsensitiveCompare(electronFrameworkName) == .orderedSame }) {
        return .electron
      }
      if names.contains(where: { name in
        webView2FrameworkNames.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
      }) {
        return .chromium
      }
    }
    if webView2BundleIDs.contains(id) { return .chromium }
    return nil
  }

  /// Returns framework directory names under `Contents/Frameworks` and each direct
  /// `Contents/Helpers/*.app/Contents/Frameworks`, in bounded sorted order.
  static func frameworkNames(in bundleURL: URL) -> [String] {
    let fileManager = FileManager.default
    var names: [String] = []

    func entries(_ directory: URL) -> [URL] {
      guard
        let isDirectory = try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory,
        isDirectory == true,
        let items = try? fileManager.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey],
          options: [.skipsHiddenFiles])
      else { return [] }
      return items.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func appendFrameworks(in directory: URL) {
      guard names.count < maximumFrameworkEntries else { return }
      for item in entries(directory) {
        guard names.count < maximumFrameworkEntries else { return }
        let name = item.lastPathComponent
        guard name.lowercased().hasSuffix(".framework") else { continue }
        names.append(name)
      }
    }

    let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
    appendFrameworks(in: contents.appendingPathComponent("Frameworks", isDirectory: true))

    let helpers = contents.appendingPathComponent("Helpers", isDirectory: true)
    var helperCount = 0
    for helper in entries(helpers) {
      guard helperCount < maximumHelperApps, names.count < maximumFrameworkEntries else { break }
      guard helper.pathExtension.lowercased() == "app" else { continue }
      let isSymlink =
        (try? helper.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
      guard !isSymlink else { continue }
      helperCount += 1
      appendFrameworks(
        in: helper.appendingPathComponent("Contents/Frameworks", isDirectory: true))
    }
    return names
  }

  /// Picks the page opt-in from a detected engine, or from an attribute the app advertises.
  static func selectPageFlag(
    engine: AXPageEngine?, advertisedFlags: Set<String>, bundleIdentifier: String?
  ) -> String? {
    if let engine { return engine.flag }
    let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard !isExcludedFromAutomaticFlag(id) else { return nil }
    if advertisedFlags.contains(enhancedInterfaceFlag) { return enhancedInterfaceFlag }
    if advertisedFlags.contains(manualAccessibilityFlag) { return manualAccessibilityFlag }
    return nil
  }

  static func isEmbeddedWebApp(engine: AXPageEngine?, bundleIdentifier: String?) -> Bool {
    guard engine != nil else { return false }
    return !isBrowser(bundleIdentifier)
  }

  // MARK: - Bounded initialization / reinspection

  static func observationNotice(
    appName: String, flag: String?, attempts: Int, hasWebArea: Bool, hasSearchField: Bool,
    fallbackAvailable: Bool
  ) -> String? {
    guard !hasWebArea, !hasSearchField else { return nil }
    let steps: String
    if let flag {
      let count = attempts > 0 ? " (\(attempts) attempt\(attempts == 1 ? "" : "s"))" : ""
      steps = "after bounded \(flag) initialization/reinspection\(count)"
    } else {
      steps = "with no supported page accessibility opt-in"
    }
    var notice =
      "(Accessibility limitation: \(appName) WebView exposed no search field or web area \(steps). "
      + "Nothing was typed or sent."
    if fallbackAvailable {
      notice += " Verified search fallback checks focus before typing; never presses Return or sends."
    } else {
      notice += " Ask the user to open search or the page manually, or stop."
    }
    return notice + ")"
  }

  static func missingSearchFieldNotice(appName: String) -> String {
    "(Accessibility limitation: \(appName) exposed no search field. Nothing was typed or sent; "
      + "ask the user to open Search or stop.)"
  }

  static func searchFallbackNotice(appName: String, shortcutLabel: String) -> String {
    "(Accessibility note: \(appName) search uses \(shortcutLabel) only after verifying focus is on a search field; "
      + "nothing is typed or sent before that check.)"
  }

  static func searchFallbackFailure(appName: String, reason: String) -> String {
    "Search navigation in \(appName) could not verify a focused search field: \(reason) "
      + "Nothing was typed or sent; ask the user to open Search manually or stop."
  }

  static func searchFallbackSubmitRefusal(appName: String) -> String {
    "Search navigation fallback in \(appName) only fills a verified search field and never presses Return or sends. "
      + "Review the field or submit separately."
  }

  static func searchFallbackNewlineRefusal(appName: String) -> String {
    "Search navigation fallback in \(appName) only enters a single-line query and never presses Return or sends."
  }
}

// MARK: - Accessibility initialization budget

/// Hard bounds for enabling an app's page accessibility tree and re-inspecting it.
struct AXInitializationPolicy: Equatable, Sendable {
  var maximumAttemptsPerCycle: Int
  var maximumLifetimeAttempts: Int
  var retryDelayMilliseconds: Int
  var verificationWindowMilliseconds: Int
  var maximumVerificationReads: Int
  var reactivationCooldownMilliseconds: Int

  static let `default` = AXInitializationPolicy(
    maximumAttemptsPerCycle: 2,
    maximumLifetimeAttempts: 3,
    retryDelayMilliseconds: 750,
    verificationWindowMilliseconds: 6_000,
    maximumVerificationReads: 20,
    reactivationCooldownMilliseconds: 5_000)
}

enum AXActivationDecision: Equatable, Sendable {
  /// The opt-in is already on (for example because VoiceOver enabled it).
  case alreadyEnabled
  /// Setting this flag is due now; the setter's return code is not authoritative.
  case set(flag: String)
  /// Keep re-inspecting; the next activation attempt or verification deadline is not due yet.
  case wait(milliseconds: Int)
  /// Bounded attempts/reads were used; stop waiting and report the limitation.
  case exhausted
}

enum AXVerificationDecision: Equatable, Sendable {
  case materialized
  case pending
  case exhausted
}

/// Tracks bounded activation attempts and tree reinspection for one app process.
struct AXInitializationTracker: Equatable, Sendable {
  let flag: String
  let policy: AXInitializationPolicy

  private(set) var cycleAttempts = 0
  private(set) var totalAttempts = 0
  private(set) var verificationReads = 0
  private(set) var cycleStartedAtMilliseconds: Int?
  private(set) var lastAttemptAtMilliseconds: Int?
  private(set) var isMaterialized = false
  private(set) var isExhausted = false

  init(flag: String, policy: AXInitializationPolicy = .default) {
    self.flag = flag
    self.policy = policy
  }

  /// Decides whether to set the opt-in now. `flagIsOn` is the value read before any set; nil means
  /// the app did not return a value even though it advertises/needs the flag.
  mutating func activation(nowMilliseconds: Int, flagIsOn: Bool?) -> AXActivationDecision {
    if flagIsOn == true {
      if cycleStartedAtMilliseconds == nil { cycleStartedAtMilliseconds = nowMilliseconds }
      isExhausted = false
      return .alreadyEnabled
    }

    if isMaterialized {
      // The previously working opt-in was dropped. Allow a bounded reinitialization only if the
      // lifetime write budget is not spent.
      isMaterialized = false
      isExhausted = false
      cycleAttempts = 0
      verificationReads = 0
      cycleStartedAtMilliseconds = nowMilliseconds
    }

    if isExhausted {
      guard totalAttempts < policy.maximumLifetimeAttempts,
        let started = cycleStartedAtMilliseconds,
        nowMilliseconds - started >= policy.reactivationCooldownMilliseconds
      else { return .exhausted }
      isExhausted = false
      cycleAttempts = 0
      verificationReads = 0
      cycleStartedAtMilliseconds = nowMilliseconds
    }

    if cycleStartedAtMilliseconds == nil { cycleStartedAtMilliseconds = nowMilliseconds }

    if cycleAttempts >= policy.maximumAttemptsPerCycle {
      let elapsed = nowMilliseconds - (cycleStartedAtMilliseconds ?? nowMilliseconds)
      if elapsed >= policy.verificationWindowMilliseconds
        || verificationReads >= policy.maximumVerificationReads
      {
        isExhausted = true
        return .exhausted
      }
      return .wait(milliseconds: max(0, policy.verificationWindowMilliseconds - elapsed))
    }

    if let last = lastAttemptAtMilliseconds, cycleAttempts > 0 {
      let elapsed = nowMilliseconds - last
      if elapsed < policy.retryDelayMilliseconds {
        return .wait(milliseconds: policy.retryDelayMilliseconds - elapsed)
      }
    }

    guard totalAttempts < policy.maximumLifetimeAttempts else {
      isExhausted = true
      return .exhausted
    }
    cycleAttempts += 1
    totalAttempts += 1
    lastAttemptAtMilliseconds = nowMilliseconds
    return .set(flag: flag)
  }

  /// Records one fresh tree read after activation. `materialized` is true when a web area or a
  /// search field was actually exposed.
  mutating func recordRead(
    nowMilliseconds: Int, materialized: Bool
  ) -> AXVerificationDecision {
    verificationReads += 1
    if materialized {
      isMaterialized = true
      isExhausted = false
      return .materialized
    }
    if isMaterialized { return .pending }
    guard let started = cycleStartedAtMilliseconds else { return .pending }
    let elapsed = nowMilliseconds - started
    if elapsed >= policy.verificationWindowMilliseconds
      || verificationReads >= policy.maximumVerificationReads
    {
      isExhausted = true
      return .exhausted
    }
    return .pending
  }
}

// MARK: - Verified search navigation fallback

struct AXSearchShortcut: Equatable, Sendable {
  let bundleIdentifier: String
  let keyCode: UInt16
  let usesCommand: Bool
  let label: String
}

enum AXSearchNavigation {
  static let focusPollIntervalMilliseconds = 100
  static let maximumFocusChecks = 12
  static let focusTimeoutMilliseconds = 1_400

  /// New Microsoft Teams (WebView2, com.microsoft.teams2) opens global Search with Command-E.
  static let teams = AXSearchShortcut(
    bundleIdentifier: "com.microsoft.teams2", keyCode: 14, usesCommand: true, label: "Command-E")

  static func shortcut(forBundleIdentifier id: String?) -> AXSearchShortcut? {
    let normalized = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return normalized == teams.bundleIdentifier ? teams : nil
  }

  static func supportsNavigation(bundleIdentifier id: String?) -> Bool {
    shortcut(forBundleIdentifier: id) != nil
  }
}

/// Everything needed to judge the currently focused control without reading its value.
struct AXFocusedControl: Equatable, Sendable {
  let pid: Int32
  let role: String
  let subrole: String
  let title: String
  let detail: String
  let placeholder: String
  let identifier: String
  let isEnabled: Bool
  let isSecure: Bool

  init(
    pid: Int32, role: String, subrole: String, title: String = "", detail: String = "",
    placeholder: String = "", identifier: String = "", isEnabled: Bool = true,
    isSecure: Bool = false
  ) {
    self.pid = pid
    self.role = role
    self.subrole = subrole
    self.title = title
    self.detail = detail
    self.placeholder = placeholder
    self.identifier = identifier
    self.isEnabled = isEnabled
    self.isSecure = isSecure
  }
}

enum AXFocusVerdict: Equatable, Sendable {
  case verifiedSearchField
  case rejected(String)

  var isVerified: Bool { self == .verifiedSearchField }
}

enum AXFocusValidator {
  static let textFieldRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox"]
  static let searchRoleNames: Set<String> = ["AXSearchField"]
  static let searchTokens: [String] = ["search", "find", "filter", "lookup", "query"]

  static func looksLikeSearch(
    role: String, subrole: String, label: String
  ) -> Bool {
    looksLikeSearch(
      role: role, subrole: subrole, title: label, detail: "", placeholder: "",
      identifier: "")
  }

  static func looksLikeSearch(
    role: String, subrole: String, title: String, detail: String, placeholder: String,
    identifier: String
  ) -> Bool {
    if searchRoleNames.contains(role) || searchRoleNames.contains(subrole) { return true }
    let joined = [title, detail, placeholder, identifier].joined(separator: " ")
    let tokens = joined.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    return tokens.contains { token in
      searchTokens.contains { token == $0 || token.hasPrefix($0) }
    }
  }

  static func isSearchRole(role: String, subrole: String) -> Bool {
    searchRoleNames.contains(role) || searchRoleNames.contains(subrole)
  }

  static func validate(
    _ focused: AXFocusedControl?, expectedPID: Int32, appName: String
  ) -> AXFocusVerdict {
    guard let focused else { return .rejected("No control has focus in \(appName).") }
    guard focused.pid == expectedPID else {
      return .rejected("Focus moved outside \(appName).")
    }
    guard !focused.isSecure, focused.role != "AXSecureTextField",
      focused.subrole != "AXSecureTextField"
    else {
      return .rejected("Password fields are off limits.")
    }
    guard focused.isEnabled else {
      return .rejected("The focused control is unavailable.")
    }
    guard textFieldRoles.contains(focused.role) else {
      return .rejected("Focus is not on a text field in \(appName).")
    }
    guard
      looksLikeSearch(
        role: focused.role, subrole: focused.subrole, title: focused.title,
        detail: focused.detail, placeholder: focused.placeholder, identifier: focused.identifier)
    else {
      return .rejected("The focused field is not identified as search.")
    }
    return .verifiedSearchField
  }
}
