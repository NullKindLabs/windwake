import Foundation

/// Decides when the user has taken the mouse or keyboard back from a running task.
///
/// Clicks, keys and scrolling count at once. Pointer movement counts only when it is clearly
/// deliberate, so that a bumped desk does not interrupt a task.
public struct UserTakeoverDetector: Sendable {
  public enum Input: Equatable, Sendable {
    /// Distance in points since the previous pointer event.
    case pointerMoved(distance: Double)
    case click
    /// Momentum goes on by itself after the fingers have left the trackpad.
    case scroll(isMomentum: Bool)
    /// Escape stops the task instead; it is never a takeover.
    case key(isEscape: Bool)
  }

  /// Movement needed within `movementWindow` seconds.
  public static let movementThreshold = 60.0
  public static let movementWindow = 0.5
  /// The pointer still travels after pressing Run or Resume.
  public static let movementGrace = 1.5
  /// A posted click can move the pointer itself.
  public static let ownEventGrace = 0.3

  private var moves: [(at: Double, distance: Double)] = []
  private var ignoresMovementUntil = -Double.infinity

  public init() {}

  /// Call when the task starts or goes on. `now` is any steady clock in seconds.
  public mutating func begin(at now: Double) {
    moves = []
    ignoresMovementUntil = now + Self.movementGrace
  }

  /// Returns true when `input` means that the user is using the Mac now.
  public mutating func register(_ input: Input, isOwn: Bool, at now: Double) -> Bool {
    if isOwn {
      moves = []
      ignoresMovementUntil = max(ignoresMovementUntil, now + Self.ownEventGrace)
      return false
    }
    switch input {
    case .click: return true
    case .key(let isEscape): return !isEscape
    case .scroll(let isMomentum): return !isMomentum
    case .pointerMoved(let distance):
      guard now >= ignoresMovementUntil, distance.isFinite, distance > 0 else { return false }
      moves.append((now, distance))
      moves.removeAll { now - $0.at > Self.movementWindow }
      guard moves.reduce(0, { $0 + $1.distance }) >= Self.movementThreshold else { return false }
      moves = []
      return true
    }
  }
}

/// When a task may go on by itself after the user used the Mac. A nudge of the pointer or one click
/// should not leave it waiting for a button; work of the user's own should not be interrupted.
public struct TakeoverReturn: Equatable, Sendable {
  /// Quiet needed after the pointer only moved, and after clicks, scrolling or typing.
  public static let afterMovement = 1.2
  public static let afterWork = 3.5

  private var lastInput: Double
  private var hasWorked: Bool

  public init(_ input: UserTakeoverDetector.Input, at now: Double) {
    lastInput = now
    hasWorked = false
    note(input, at: now)
  }

  public mutating func note(_ input: UserTakeoverDetector.Input, at now: Double) {
    lastInput = max(lastInput, now)
    if case .pointerMoved = input { return }
    hasWorked = true
  }

  /// `isAtTask`: the app the task works in is still in front, or the one it was in when the user came.
  public func mayGoOn(at now: Double, isAtTask: Bool, isPressing: Bool = false) -> Bool {
    guard isAtTask, !isPressing else { return false }
    return now - lastInput >= (hasWorked ? Self.afterWork : Self.afterMovement)
  }
}
