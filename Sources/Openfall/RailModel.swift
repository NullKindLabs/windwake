import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// What the strip at the edge of the screen says with its shape. Never by colour alone.
enum RailSignal: Equatable, Sendable {
  /// A straight thread: nothing is going on.
  case ready
  /// A broken line: open, but the microphone is off.
  case muted
  /// The thread swings with the voice.
  case listening
  /// A pulse runs along the thread.
  case working
  /// The strip is filled and the thread open in the middle.
  case needsYou
  /// A tick in the thread.
  case done
  /// The thread is cut.
  case stopped
}

/// What is open beside the strip. Most of the time nothing is, and the work stays in view.
enum RailDrawer: Equatable, Sendable {
  case none
  /// The field, because the user asked for it or a draft waits in it.
  case compose
  /// The words as they are heard, and a moment longer.
  case heard
  /// Something only the user can decide or tell.
  case question
  /// The user is shown what to do, and does it.
  case turn
  /// Windwake watches how the user does something.
  case lesson
  /// What is being done, for a user who looks.
  case details
  case answer
  case stopped
  /// A task in the background is done, or waits for the user.
  case background

  struct Facts: Equatable, Sendable {
    var asksUser = false
    var isPaused = false
    var hasKeyboard = false
    var hasDraft = false
    var hasNotice = false
    var isWorking = false
    var isFinished = false
    var isStopped = false
    /// The result was read, or put away.
    var isResultFolded = false
    /// The pointer is on the strip, or it was clicked.
    var isLookedAt = false
    var hearsWords = false
    var hasBackgroundNews = false
    var isShown = false
    var isWatching = false
  }

  static func resolve(_ facts: Facts) -> RailDrawer {
    if facts.asksUser || facts.isPaused { return .question }
    if facts.isWatching { return .lesson }
    if facts.isShown, !facts.hasKeyboard, !facts.hasDraft { return .turn }
    if facts.isWorking {
      if facts.hasKeyboard || facts.hasDraft || facts.isLookedAt { return .details }
      return facts.hearsWords ? .heard : .none
    }
    if facts.hasDraft { return .compose }
    let isUnread = !facts.isResultFolded || facts.isLookedAt
    if facts.isFinished, isUnread, !facts.hearsWords { return .answer }
    if facts.isStopped, isUnread, !facts.hearsWords { return .stopped }
    if facts.hasBackgroundNews, !facts.hearsWords { return .background }
    if facts.hasKeyboard || facts.hasNotice || facts.isLookedAt { return .compose }
    return facts.hearsWords ? .heard : .none
  }

  /// How long a result stays open by itself: long enough to read it, or until it is put away.
  static func readingSeconds(_ text: String) -> Double? {
    let words = text.split(whereSeparator: \.isWhitespace).count
    return words > 45 || text.count > 320 ? nil : 3.5 + Double(words) * 0.3
  }
}

/// Where the strip hangs: at which edge, and how far up. It is kept as a part of the height, so it
/// fits every screen.
struct RailPlace: Equatable, Sendable {
  enum Edge: String, Sendable { case left, right }
  var edge = Edge.left
  /// 0 at the bottom, 1 at the top.
  var height = 0.5
  static let strip = CGSize(width: 14, height: 124)
  static let gap: CGFloat = 3

  init(edge: Edge = .left, height: Double = 0.5) {
    self.edge = edge
    self.height = height.isFinite ? min(1, max(0, height)) : 0.5
  }
  init?(saved: String) {
    let parts = saved.split(separator: " ")
    guard parts.count == 2, let edge = Edge(rawValue: String(parts[0])), let height = Double(parts[1])
    else { return nil }
    self.init(edge: edge, height: height)
  }
  var saved: String { "\(edge.rawValue) \(height)" }

  /// The nearest place to a strip that was let go at `frame`.
  init(nearest frame: CGRect, in area: CGRect) {
    self.init(
      edge: frame.midX < area.midX ? .left : .right,
      height: Double((frame.minY - area.minY) / max(1, area.height - Self.strip.height)))
  }

  func strip(in area: CGRect) -> CGRect {
    let x = edge == .left ? area.minX + Self.gap : area.maxX - Self.gap - Self.strip.width
    let y = area.minY + (area.height - Self.strip.height) * height
    return CGRect(origin: CGPoint(x: x, y: y), size: Self.strip)
  }

  /// The drawer grows to where there is more room, and the strip stays where it is.
  func growsDown(in area: CGRect) -> Bool { strip(in: area).midY >= area.midY - 1 }

  /// The window around the strip and what is open beside it.
  func window(_ size: CGSize, in area: CGRect) -> CGRect {
    let strip = strip(in: area)
    let (width, height) = (max(size.width, strip.width), min(max(size.height, strip.height), area.height))
    let x = edge == .left ? strip.minX : strip.maxX - width
    let y = growsDown(in: area) ? strip.maxY - height : strip.minY
    return CGRect(
      x: x, y: min(max(y, area.minY), area.maxY - height), width: width, height: height)
  }

  /// Another place at the same edge that leaves `spot` free.
  func away(from spot: CGPoint, in area: CGRect) -> RailPlace {
    let strip = strip(in: area)
    guard strip.insetBy(dx: -10, dy: -14).contains(spot) else { return self }
    let step = Double((Self.strip.height + 40) / max(1, area.height - Self.strip.height))
    let up = spot.y < strip.midY
    let next = height + (up ? step : -step)
    return RailPlace(edge: edge, height: (0...1).contains(next) ? next : height + (up ? -step : step))
  }
}
