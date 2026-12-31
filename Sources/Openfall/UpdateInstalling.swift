import Foundation

/// What the app and the part that installs updates know of each other. That part, with Sparkle behind
/// it, is a library of its own, which is loaded only once the user starts an update.
@MainActor @objc(WindwakeUpdateInstalling) protocol UpdateInstalling {
  /// Downloads and checks the release that the signed list at `feed` offers, and gets it ready. `tell`
  /// is called on the main thread. Ends with "ready" or "failed".
  func begin(feed: String, version: String, tell: @escaping (UpdateNews, [Int]) -> Void)
  /// Puts it in place: macOS asks the app to quit, and opens the new one.
  func install()
}

@objc enum UpdateNews: Int {
  case downloaded, ready
  /// With the codes of what went wrong, the outermost first.
  case failed
}
