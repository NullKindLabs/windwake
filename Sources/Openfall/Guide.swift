import AppKit
import ApplicationServices
import OpenfallCore

/// Shows the user one thing to do and waits until they have done it. It hears of clicks, keys and
/// changes and never looks by itself, so waiting costs nothing.
@MainActor final class Guide {
  enum End: Equatable {
    /// They did it.
    case done
    /// They say that it is done.
    case next
    /// It went away before they did it.
    case gone
    /// They want something else.
    case left
    /// They did nothing at all for a long time.
    case idle
  }
  struct Place: Sendable, Equatable {
    let rect: CGRect
    /// The user is where the step ends: false while a menu on the way to it is still closed.
    var isLast = true
    /// The cursor is in this field.
    var isFocused = false
  }
  static let longest = Duration.seconds(300)

  private let app: NSRunningApplication
  private let text: String
  /// A field is done when they leave it, not when they click into it.
  private let takesText: Bool
  private let look: @Sendable () -> Place?
  private var place: Place?
  private var hasPressed = false
  /// A ring that is hidden asks for nothing, so nothing done there counts.
  private var isShown = false
  /// What they type goes into the field that is shown. Only the app itself knows that, not a click.
  private var isInField = false
  private var typed = 0
  private var misses = 0
  private var monitor: Any?
  private var observers: [NSObjectProtocol] = []
  private var looking: Task<Void, Never>?
  private var isLooking = false
  private var pausing: Task<Void, Never>?
  private var ending: CheckedContinuation<End, Never>?
  private var ended: End?
  private var lastInput = ContinuousClock.now

  init(app: NSRunningApplication, text: String, takesText: Bool, look: @escaping @Sendable () -> Place?) {
    self.app = app
    self.text = text
    self.takesText = takesText
    self.look = look
  }

  func wait(from first: Place) async -> End {
    (place, isInField) = (first, first.isFocused)
    listen()
    if isInFront { show(first.rect) }
    defer { stop() }
    let clock = Task { [weak self] in
      while let self, !Task.isCancelled {
        let rest = Self.longest - (ContinuousClock.now - self.lastInput)
        guard rest > .zero else { return self.finish(.idle) }
        try? await Task.sleep(for: rest, tolerance: .seconds(5))
      }
    }
    defer { clock.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { waiting in
        if let ended { waiting.resume(returning: ended) } else { ending = waiting }
      }
    } onCancel: {
      Task { @MainActor in self.finish(.left) }
    }
  }

  func finish(_ end: End) {
    guard ended == nil else { return }
    ended = end
    ending?.resume(returning: end)
    ending = nil
    Marks.shared.remove()
  }

  private func show(_ rect: CGRect, isNew: Bool = false) {
    isShown = true
    Marks.shared.show(at: rect, saying: text, isNew: isNew)
  }
  private func hide() {
    isShown = false
    Marks.shared.hide()
  }

  private func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    observers = []
    looking?.cancel()
    pausing?.cancel()
    Marks.shared.remove()
  }

  private func listen() {
    monitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseUp, .mouseMoved, .scrollWheel, .keyDown]
    ) { [weak self] event in
      let spot = event.cgEvent?.location ?? .zero
      MainActor.assumeIsolated { self?.heard(event, at: spot) }
    }
    for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
      observers.append(
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.frontChanged() }
        })
    }
  }

  /// A ring over another app would point at the wrong thing.
  private func frontChanged() {
    let front = NSWorkspace.shared.frontmostApplication
    if front == app || front == .current { lookAgain(after: .milliseconds(150)) } else { hide() }
  }
  private var isInFront: Bool {
    let front = NSWorkspace.shared.frontmostApplication
    return front == app || front == .current
  }

  /// Something in the app changed.
  func screenChanged() { lookAgain(after: .milliseconds(120)) }

  private func heard(_ event: NSEvent, at spot: CGPoint) {
    if event.type != .mouseMoved { lastInput = .now }
    // Keys and clicks for another app say nothing about this one.
    guard isInFront else { return hasPressed = false }
    let isOnIt = isShown && place?.rect.insetBy(dx: -4, dy: -4).contains(spot) == true
    switch event.type {
    case .leftMouseDown:
      hasPressed = isOnIt
      // They went on to the next thing after typing.
      if takesText, typed > 0, isShown, !isOnIt { return finish(.done) }
    case .leftMouseUp:
      // A menu can also be opened, and its command chosen, in one long press.
      let isChosen = isOnIt && place?.isLast == true && (hasPressed || isMenu)
      if isChosen, !takesText { return finish(.done) }
      hasPressed = false
      lookAgain(after: .milliseconds(80), isMoved: true)
    case .leftMouseDragged:
      if !hasPressed { lookAgain(after: .milliseconds(120)) }
    case .mouseMoved:
      // Submenus open under the pointer.
      if place?.isLast == false { lookAgain(after: .milliseconds(80)) }
    case .scrollWheel:
      hide()
      lookAgain(after: .milliseconds(140), isMoved: true)
    case .keyDown:
      guard takesText, isInField, isShown else { return lookAgain(after: .milliseconds(120)) }
      if [36, 76, 48].contains(event.keyCode) { return finish(.done) }
      // Copying from it or closing its window fills in nothing. Pasting does.
      if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() != "v" {
        return lookAgain(after: .milliseconds(120))
      }
      typed += 1
      pausing?.cancel()
      pausing = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(2500))
        if !Task.isCancelled, let self, self.isInField, self.isShown, self.isInFront { self.finish(.done) }
      }
    default: lookAgain(after: .milliseconds(150))
    }
  }
  private var isMenu: Bool { place?.isLast == true && startedInMenu }
  private var startedInMenu = false

  /// Reads once where it is now, however many reasons there are. With `isMoved` it waits for the last of
  /// them, as for the end of a scroll.
  private func lookAgain(after pause: Duration, isMoved: Bool = false) {
    if ended != nil || (isLooking && !isMoved) { return }
    looking?.cancel()
    isLooking = true
    let look = look
    looking = Task { [weak self] in
      try? await Task.sleep(for: pause)
      guard !Task.isCancelled else { return }
      let now = await Task.detached(priority: .userInitiated) { look() }.value
      guard !Task.isCancelled, let self, self.ended == nil else { return }
      self.isLooking = false
      self.found(now)
    }
  }

  private func found(_ now: Place?) {
    guard let now else {
      hide()
      misses += 1
      // What was pressed is gone, as a menu is once something was chosen in it.
      if hasPressed { return finish(.done) }
      if misses >= 3 { return finish(.gone) }
      return lookAgain(after: .milliseconds(400), isMoved: true)
    }
    misses = 0
    let isNew = place?.isLast != now.isLast
    if place?.isLast == false { startedInMenu = true }
    place = now
    if takesText {
      // They filled it in and went on.
      if isInField, !now.isFocused, typed > 0, isInFront { return finish(.done) }
      isInField = now.isFocused
    }
    guard isInFront else { return hide() }
    show(now.rect, isNew: isNew)
  }
}
