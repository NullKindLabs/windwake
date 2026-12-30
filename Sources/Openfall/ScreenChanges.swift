import AppKit
import ApplicationServices

/// Hears when an app says that something on its screen changed, so that nothing has to wait a fixed
/// time to find out. Observes Accessibility notification metadata only (no pixel capture and no
/// content logging); the callback discards the element and payload. Apps that say nothing are still
/// read on a timer; see `DesktopWorld.observe`.
@MainActor final class ScreenChanges {
  let pid: pid_t
  /// Changes heard so far.
  private(set) var count = 0
  /// Timestamp of the most recent notification (or init time before any arrived).
  private(set) var last = ContinuousClock.now
  /// True when an AX observer was created and at least one notification registered.
  private(set) var observerInstalled = false
  /// True once this app has actually delivered at least one AX notification.
  var hasEverChanged: Bool { count > 0 }
  /// Told about each one, while somebody wants to know.
  var onChange: (() -> Void)?
  private var observer: AXObserver?

  private struct Waiter {
    let continuation: CheckedContinuation<Bool, Never>
    let timeoutTask: Task<Void, Never>
  }
  private var waiters: [UUID: Waiter] = [:]

  private static let names = [
    kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
    kAXWindowCreatedNotification, kAXFocusedUIElementChangedNotification,
    kAXValueChangedNotification, kAXTitleChangedNotification, kAXCreatedNotification,
    kAXUIElementDestroyedNotification, kAXLayoutChangedNotification,
    kAXSelectedRowsChangedNotification, kAXSelectedChildrenChangedNotification,
    kAXRowCountChangedNotification, "AXLoadComplete", "AXLayoutComplete", "AXExpandedChanged",
  ]

  init(pid: pid_t) {
    self.pid = pid
    var made: AXObserver?
    let heard: AXObserverCallback = { _, _, _, context in
      guard let context else { return }
      let changes = Unmanaged<ScreenChanges>.fromOpaque(context).takeUnretainedValue()
      // The source is on the main run loop.
      MainActor.assumeIsolated { changes.heard() }
    }
    guard AXObserverCreate(pid, heard, &made) == .success, let made else { return }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    let context = Unmanaged.passUnretained(self).toOpaque()
    var registered = 0
    for name in Self.names {
      if AXObserverAddNotification(made, app, name as CFString, context) == .success {
        registered += 1
      }
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(made), .commonModes)
    observer = made
    observerInstalled = registered > 0
  }

  isolated deinit { stop() }

  /// The callback holds no reference, so nothing may be heard after this object is gone.
  func stop() {
    if let observer {
      CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer))
      self.observer = nil
    }
    observerInstalled = false
    resumeAllWaiters(with: false)
  }

  private func heard() {
    count += 1
    last = .now
    resumeAllWaiters(with: true)
    onChange?()
  }

  private func resumeWaiter(id: UUID, with value: Bool) {
    guard let waiter = waiters.removeValue(forKey: id) else { return }
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(returning: value)
  }

  private func resumeAllWaiters(with value: Bool) {
    guard !waiters.isEmpty else { return }
    let pending = waiters
    waiters.removeAll()
    for waiter in pending.values {
      waiter.timeoutTask.cancel()
      waiter.continuation.resume(returning: value)
    }
  }

  /// Returns once nothing has changed for `rest`, or at `end` for a screen that never rests.
  func settle(for rest: Duration, until end: ContinuousClock.Instant) async throws {
    while true {
      let now = ContinuousClock.now
      let ready = min(last + rest, end)
      if now >= ready { return }
      try await Task.sleep(until: ready, clock: .continuous)
    }
  }

  /// Returns at the next change after `mark`, or at `end` when there is none.
  func change(after mark: Int, until end: ContinuousClock.Instant) async throws {
    _ = try await waitForChange(after: mark, until: end)
  }

  /// Event-driven wait for a change after `mark`, returning `true` if a notification arrived
  /// and `false` on timeout or stop. Throws `CancellationError` if the caller task was cancelled.
  func waitForChange(after mark: Int, until end: ContinuousClock.Instant) async throws -> Bool {
    try Task.checkCancellation()
    if count != mark { return true }
    if observer == nil {
      let now = ContinuousClock.now
      if now < end { try await Task.sleep(until: end, clock: .continuous) }
      return count != mark
    }
    if ContinuousClock.now >= end { return false }
    let id = UUID()
    let arrived = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        if Task.isCancelled || observer == nil {
          continuation.resume(returning: false)
          return
        }
        if count != mark {
          continuation.resume(returning: true)
          return
        }
        let timeoutTask = Task { @MainActor [weak self] in
          do {
            try await Task.sleep(until: end, clock: .continuous)
          } catch {
            return
          }
          self?.resumeWaiter(id: id, with: false)
        }
        waiters[id] = Waiter(continuation: continuation, timeoutTask: timeoutTask)
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.resumeWaiter(id: id, with: false)
      }
    }
    try Task.checkCancellation()
    return arrived || count != mark
  }
}
