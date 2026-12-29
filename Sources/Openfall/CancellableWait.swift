import Foundation
import os

/// Resumes a checked continuation at most once across any threads.
final class OnceResume<T: Sendable>: Sendable {
  private let lock: OSAllocatedUnfairLock<CheckedContinuation<T, Never>?>

  init(_ continuation: CheckedContinuation<T, Never>) {
    self.lock = OSAllocatedUnfairLock(initialState: continuation)
  }

  @discardableResult
  func resume(_ value: T) -> Bool {
    let pending = lock.withLock { state -> CheckedContinuation<T, Never>? in
      let current = state
      state = nil
      return current
    }
    guard let pending else { return false }
    pending.resume(returning: value)
    return true
  }
}

/// Outcome of racing an operation against a timeout and task cancellation.
enum WaitResult<T: Sendable>: Sendable {
  case finished(T)
  case timedOut
  case cancelled
}

extension WaitResult: Equatable where T: Equatable {}

/// One atomic helper for racing an operation, a timeout, and cancellation.
///
/// Registering the continuation and cancelling share one lock, so a cancel before registration
/// finishes immediately without hanging or starting the operation, the loser task is always
/// cancelled, and the continuation is resumed exactly once.
enum CancellableWait {
  private final class RaceState<T: Sendable>: Sendable {
    private enum Phase { case pending, finished, timedOut, cancelled }
    private struct Box {
      var phase: Phase = .pending
      var gate: OnceResume<WaitResult<T>>?
      var opTask: Task<Void, Never>?
      var timerTask: Task<Void, Never>?
    }
    private let lock = OSAllocatedUnfairLock<Box>(uncheckedState: Box())

    func register(gate: OnceResume<WaitResult<T>>) -> Bool {
      lock.withLock { box in
        guard box.phase == .pending else {
          gate.resume(box.phase == .timedOut ? .timedOut : .cancelled)
          return false
        }
        box.gate = gate
        return true
      }
    }

    func setTasks(op: Task<Void, Never>, timer: Task<Void, Never>) {
      let cancelNow = lock.withLock { box -> Bool in
        if box.phase == .pending {
          box.opTask = op
          box.timerTask = timer
          return false
        }
        return true
      }
      if cancelNow {
        op.cancel()
        timer.cancel()
      }
    }

    @discardableResult
    func finish(_ value: T) -> Bool {
      let (gate, timer) = lock.withLock { box -> (OnceResume<WaitResult<T>>?, Task<Void, Never>?) in
        guard box.phase == .pending else { return (nil, nil) }
        box.phase = .finished
        let g = box.gate; box.gate = nil
        let t = box.timerTask; box.timerTask = nil; box.opTask = nil
        return (g, t)
      }
      timer?.cancel()
      return gate?.resume(.finished(value)) ?? false
    }

    @discardableResult
    func timeout() -> Bool {
      let (gate, op) = lock.withLock { box -> (OnceResume<WaitResult<T>>?, Task<Void, Never>?) in
        guard box.phase == .pending else { return (nil, nil) }
        box.phase = .timedOut
        let g = box.gate; box.gate = nil
        let o = box.opTask; box.opTask = nil; box.timerTask = nil
        return (g, o)
      }
      op?.cancel()
      return gate?.resume(.timedOut) ?? false
    }

    @discardableResult
    func cancel() -> Bool {
      let (gate, op, timer) = lock.withLock {
        box -> (OnceResume<WaitResult<T>>?, Task<Void, Never>?, Task<Void, Never>?) in
        guard box.phase == .pending else { return (nil, nil, nil) }
        box.phase = .cancelled
        let g = box.gate; box.gate = nil
        let o = box.opTask; let t = box.timerTask
        box.opTask = nil; box.timerTask = nil
        return (g, o, t)
      }
      op?.cancel()
      timer?.cancel()
      return gate?.resume(.cancelled) ?? false
    }
  }

  /// Races `operation` against `timeout` (via injectable `sleep`) and task cancellation.
  /// If already cancelled before starting, `operation` is never invoked.
  @MainActor static func race<T: Sendable>(
    timeout: Duration,
    sleep: @escaping @MainActor (Duration) async -> Bool,
    operation: @escaping @MainActor () async -> T
  ) async -> WaitResult<T> {
    if Task.isCancelled { return .cancelled }
    let state = RaceState<T>()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        let gate = OnceResume<WaitResult<T>>(cont)
        guard state.register(gate: gate) else { return }
        if Task.isCancelled { _ = state.cancel(); return }
        let timer = Task { @MainActor in
          if await sleep(timeout) { state.timeout() }
        }
        let op = Task { @MainActor in
          if Task.isCancelled { state.cancel(); return }
          let value = await operation()
          state.finish(value)
        }
        state.setTasks(op: op, timer: timer)
      }
    } onCancel: {
      state.cancel()
    }
  }

  /// Atomic cancellable wait with an external resumer (used by FIFO queues and shared approvals).
  final class Ticket<T: Sendable>: Sendable {
    private struct Box {
      var settled = false
      var gate: OnceResume<T?>?
      var onCancel: (@Sendable () -> Void)?
    }
    private let lock = OSAllocatedUnfairLock<Box>(uncheckedState: Box())

    func register(_ gate: OnceResume<T?>, onCancel: @escaping @Sendable () -> Void) -> Bool {
      lock.withLock { box in
        if box.settled {
          gate.resume(nil)
          return false
        }
        box.gate = gate
        box.onCancel = onCancel
        return true
      }
    }

    @discardableResult
    func resolve(_ value: T) -> Bool {
      let gate = lock.withLock { box -> OnceResume<T?>? in
        guard !box.settled else { return nil }
        box.settled = true
        let g = box.gate; box.gate = nil; box.onCancel = nil
        return g
      }
      return gate?.resume(value) ?? false
    }

    @discardableResult
    func cancel() -> Bool {
      let (gate, callback) = lock.withLock { box -> (OnceResume<T?>?, (@Sendable () -> Void)?) in
        guard !box.settled else { return (nil, nil) }
        box.settled = true
        let g = box.gate; let cb = box.onCancel
        box.gate = nil; box.onCancel = nil
        return (g, cb)
      }
      callback?()
      return gate?.resume(nil) ?? false
    }
  }
}
