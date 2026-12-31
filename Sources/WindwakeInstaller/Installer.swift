import Foundation
import Sparkle

/// Built by scripts/build-app.sh into a library of its own, together with UpdateInstalling.swift.
/// Shows nothing: Sparkle downloads, checks the signature, swaps the app and opens the new one.
@MainActor private final class Installer: NSObject, UpdateInstalling, SPUUpdaterDelegate {
  private var updater: SPUUpdater?
  private var feed = ""
  private var version = ""
  private var tell: ((UpdateNews, [Int]) -> Void)?
  private var putInPlace: (() -> Void)?

  func begin(feed: String, version: String, tell: @escaping (UpdateNews, [Int]) -> Void) {
    (self.feed, self.version, self.tell, putInPlace) = (feed, version, tell, nil)
    // Sparkle's downloads use the shared cookies. Windwake keeps none.
    HTTPCookieStorage.shared.cookieAcceptPolicy = .never
    let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
    // Says neither which version runs nor in which language.
    updater.userAgentString = "Windwake"
    updater.httpHeaders = ["Accept-Language": "en"]
    self.updater = updater
    do { try updater.start() } catch { return fail(error) }
    updater.checkForUpdatesInBackground()
  }

  func install() { putInPlace?() }

  private func say(_ news: UpdateNews, _ codes: [Int] = []) {
    let tell = tell
    // Only the first failure counts; what Sparkle says after it is about the same one.
    if news == .failed { self.tell = nil }
    tell?(news, codes)
  }
  private func fail(_ error: any Error) {
    var codes: [Int] = []
    var next: NSError? = error as NSError
    while let error = next, codes.count < 8 {
      codes.append(error.code)
      next = error.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    say(.failed, codes)
  }

  // MARK: What Sparkle asks

  func feedURLString(for updater: SPUUpdater) -> String? { feed }
  func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }
  func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }
  func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool { false }

  /// Only what the user was shown.
  func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
    guard item.displayVersionString == version else { throw NSError(domain: SUSparkleErrorDomain, code: 1002) }
  }
  func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
    request.httpShouldHandleCookies = false
  }
  func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { say(.downloaded) }

  /// Everything is checked and unpacked. It goes in place when the app says so, or when it quits.
  func updater(
    _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void
  ) -> Bool {
    putInPlace = install
    say(.ready)
    return true
  }
  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
    if let error { fail(error) } else if putInPlace == nil { say(.failed) }
  }
}

/// Sparkle turns to its user interface only to go on with an update that an earlier start left behind.
/// The user has agreed to it already, so each question has its answer.
extension Installer: SPUUserDriver {
  func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
    SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false)
  }
  func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
    item.displayVersionString == version ? .install : .dismiss
  }
  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    putInPlace = { reply(.install) }
    say(.ready)
  }
  func showDownloadDidStartExtractingUpdate() { say(.downloaded) }
  func showUpdaterError(_ error: any Error) async { fail(error) }
  func showUpdateNotFoundWithError(_ error: any Error) async { fail(error) }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
  func showUpdateReleaseNotes(with data: SPUDownloadData) {}
  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
  func showDownloadInitiated(cancellation: @escaping () -> Void) {}
  func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {}
  func showDownloadDidReceiveData(ofLength length: UInt64) {}
  func showExtractionReceivedProgress(_ progress: Double) {}
  func showInstallingUpdate(withApplicationTerminated isTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
  func showUpdateInstalledAndRelaunched(_ isRelaunched: Bool) async {}
  func dismissUpdateInstallation() {}
}

/// The one thing the app looks up in this library.
@MainActor @_cdecl("windwakeUpdateInstaller") public func windwakeUpdateInstaller() -> UnsafeMutableRawPointer {
  Unmanaged.passRetained(Installer()).toOpaque()
}
