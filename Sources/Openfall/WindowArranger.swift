import AppKit
import ApplicationServices
import Foundation
import OpenfallCore

// MARK: - Window backend protocol (used by real Accessibility and by WindowSmoke fakes)

struct WindowRef: Hashable, Sendable {
  let pid: pid_t
  let appName: String
  let bundleID: String?
  let windowIndex: Int
  let title: String
  let windowID: CGWindowID?

  init(
    pid: pid_t,
    appName: String,
    bundleID: String? = nil,
    windowIndex: Int = 0,
    title: String = "",
    windowID: CGWindowID? = nil
  ) {
    self.pid = pid
    self.appName = appName
    self.bundleID = bundleID
    self.windowIndex = windowIndex
    self.title = title
    self.windowID = windowID
  }
}

struct WindowSnapshot: Sendable, Equatable {
  let ref: WindowRef
  let frame: CGRect
  let isMinimized: Bool
  let isFullScreen: Bool
  let minimumSize: CGSize?

  init(
    ref: WindowRef,
    frame: CGRect,
    isMinimized: Bool = false,
    isFullScreen: Bool = false,
    minimumSize: CGSize? = nil
  ) {
    self.ref = ref
    self.frame = frame
    self.isMinimized = isMinimized
    self.isFullScreen = isFullScreen
    self.minimumSize = minimumSize
  }
}

struct WindowDisplay: Equatable, Sendable {
  /// Full display bounds in Accessibility coordinates (origin top-left of primary screen).
  let frame: CGRect
  /// Usable area excluding menu bar and Dock in Accessibility coordinates.
  let visibleFrame: CGRect
}

enum WindowApplyOutcome: Equatable, Sendable {
  case moved(CGRect)
  case vanished
  case failed
}

protocol WindowSystem: Sendable {
  func activeDisplay() async -> WindowDisplay?
  func frontmostApp() async -> (name: String, bundleID: String?)?
  /// Reads only the frontmost allowed window without querying every visible app.
  func frontmostWindow(in display: WindowDisplay, deadline: ContinuousClock.Instant?) async -> WindowSnapshot?
  func resolveAppName(_ raw: String) async -> String?
  func isAppRunning(_ appName: String) async -> Bool
  func openApp(_ appName: String) async throws
  func windows(for appName: String, deadline: ContinuousClock.Instant?) async -> [WindowSnapshot]
  func visibleWindowsOnActiveScreen(
    in display: WindowDisplay, limit: Int, deadline: ContinuousClock.Instant?
  ) async -> [WindowSnapshot]
  func unminimize(_ ref: WindowRef) async -> Bool
  func exitFullScreen(_ ref: WindowRef) async -> Bool
  func readWindow(_ ref: WindowRef) async -> WindowSnapshot?
  /// Sets size, position, size and reads the resulting frame back.
  func setFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome
  /// Restores a window strictly by its saved undo identity; never guesses by index or title.
  func restoreFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome
  func raiseAndFocus(_ refs: [WindowRef], focusLast: WindowRef?) async
  func isBlocked(appName: String, bundleID: String?) -> Bool
  /// True when two refs identify the same real window (e.g. via CFEqual or CGWindowID).
  func isSameWindow(_ lhs: WindowRef, _ rhs: WindowRef) -> Bool
  func beginArrangement()
  func commitUndoElements(_ refs: Set<WindowRef>)
}

extension WindowSystem {
  func frontmostWindow(in display: WindowDisplay, deadline: ContinuousClock.Instant?) async -> WindowSnapshot? {
    await visibleWindowsOnActiveScreen(in: display, limit: 1, deadline: deadline).first
  }
  func restoreFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome {
    await setFrame(ref, to: target)
  }
  func isSameWindow(_ lhs: WindowRef, _ rhs: WindowRef) -> Bool {
    if let a = lhs.windowID, let b = rhs.windowID { return a == b }
    return lhs == rhs
  }
  func beginArrangement() {}
  func commitUndoElements(_ refs: Set<WindowRef>) {}
}

// MARK: - WindowArranger

/// Puts windows in their places and reads back where they really stand.
@MainActor final class WindowArranger {
  static let shared = WindowArranger()


  private let system: any WindowSystem
  private let fullScreenTimeout: Duration
  private let fullScreenPoll: Duration
  private let minimizeTimeout: Duration
  private let minimizePoll: Duration
  private let launchTimeout: Duration
  private let launchPoll: Duration
  private let arrangementTimeout: Duration
  private let sleeper: @Sendable (Duration) async -> Void
  private let clock: @Sendable () -> ContinuousClock.Instant

  private var lastFrames: [(ref: WindowRef, frame: CGRect)] = []
  private var lastOrder: Task<ScreenToolResult, Never>?

  var hasUndo: Bool { !lastFrames.isEmpty }

  init(
    system: any WindowSystem = SystemWindowBackend(),
    fullScreenTimeout: Duration = .milliseconds(1500),
    fullScreenPoll: Duration = .milliseconds(60),
    minimizeTimeout: Duration = .milliseconds(400),
    minimizePoll: Duration = .milliseconds(40),
    launchTimeout: Duration = .milliseconds(2500),
    launchPoll: Duration = .milliseconds(80),
    arrangementTimeout: Duration = .seconds(4),
    sleeper: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
    clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
  ) {
    self.system = system
    self.fullScreenTimeout = fullScreenTimeout
    self.fullScreenPoll = fullScreenPoll
    self.minimizeTimeout = minimizeTimeout
    self.minimizePoll = minimizePoll
    self.launchTimeout = launchTimeout
    self.launchPoll = launchPoll
    self.arrangementTimeout = arrangementTimeout
    self.sleeper = sleeper
    self.clock = clock
  }

  /// Arranges the requested windows or all visible windows on the active screen.
  /// All calls run strictly one after the other.
  func arrange(_ arrangement: WindowArrangement) async -> ScreenToolResult {
    await runSerial { await self.performArrange(arrangement) }
  }

  /// Puts windows back where they stood before the last arrangement that moved something.
  func restore() async -> ScreenToolResult {
    await runSerial { await self.performRestore() }
  }

  // MARK: - Serial queue

  /// One order after the other. None replaces another: "Notes left" and then "Safari right" both happen.
  private func runSerial(
    _ operation: @escaping @MainActor () async -> ScreenToolResult
  ) async -> ScreenToolResult {
    let previous = lastOrder
    let task = Task { @MainActor in
      _ = await previous?.value
      guard !Task.isCancelled else { return ScreenToolResult(isDone: false, text: "Stopped.") }
      return await operation()
    }
    lastOrder = task
    let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    if lastOrder == task { lastOrder = nil }
    return result
  }

  // MARK: - Core arrangement

  private func performArrange(
    _ arrangement: WindowArrangement
  ) async -> ScreenToolResult {
    let deadline = clock().advanced(by: arrangementTimeout)
    system.beginArrangement()

    guard let display = await system.activeDisplay() else {
      return ScreenToolResult(isDone: false, text: "No screen is available.")
    }
    if Task.isCancelled || clock() >= deadline {
      return ScreenToolResult(isDone: false, text: "Cancelled.")
    }

    switch arrangement {
    case .all(let pattern):
      let windows = await system.visibleWindowsOnActiveScreen(
        in: display, limit: 9, deadline: deadline)
      guard !windows.isEmpty else {
        return ScreenToolResult(isDone: false, text: "No windows can be arranged on this screen.")
      }
      let targets = WindowPlaces.patternFrames(
        count: windows.count, pattern: pattern, in: display.visibleFrame)
      let items = zip(windows, targets).map { TargetItem(snapshot: $0.0, target: $0.1) }
      return await apply(
        items: items, in: display.visibleFrame, notes: [], focusLast: windows.last?.ref,
        deadline: deadline)

    case .these(let placements):
      guard !placements.isEmpty else {
        return ScreenToolResult(isDone: false, text: "No windows were named.")
      }
      return await arrangeSpecific(
        placements, in: display, deadline: deadline)
    }
  }

  private func performRestore() async -> ScreenToolResult {
    let saved = lastFrames
    guard !saved.isEmpty else {
      return ScreenToolResult(isDone: false, text: "There is no previous arrangement to restore.")
    }
    let deadline = clock().advanced(by: arrangementTimeout)
    lastFrames = []

    // Group by PID so distinct apps restore in parallel while one app's windows stay ordered.
    let byPID = Dictionary(grouping: saved, by: { $0.ref.pid })
    let system = self.system
    let sleeper = self.sleeper
    let clock = self.clock

    let outcomes = await withTaskGroup(of: [(WindowRef, RestoreState)].self) { group in
      for (_, entries) in byPID {
        group.addTask {
          var results: [(WindowRef, RestoreState)] = []
          for entry in entries {
            if Task.isCancelled || clock() >= deadline {
              results.append((entry.ref, .failed))
              continue
            }
            guard !system.isBlocked(appName: entry.ref.appName, bundleID: entry.ref.bundleID) else {
              results.append((entry.ref, .blocked))
              continue
            }
            var outcome = await system.restoreFrame(entry.ref, to: entry.frame)
            if case .moved(let actual) = outcome,
              !WindowPlaces.matches(actual, entry.frame),
              !Task.isCancelled, clock() < deadline
            {
              await sleeper(.milliseconds(20))
              if !Task.isCancelled, clock() < deadline {
                outcome = await system.restoreFrame(entry.ref, to: entry.frame)
              }
            }
            switch outcome {
            case .moved(let actual):
              results.append(
                (entry.ref, WindowPlaces.matches(actual, entry.frame) ? .restored : .refused))
            case .vanished:
              results.append((entry.ref, .vanished))
            case .failed:
              results.append((entry.ref, .failed))
            }
          }
          return results
        }
      }
      var all: [(WindowRef, RestoreState)] = []
      for await batch in group { all.append(contentsOf: batch) }
      return all
    }

    let restored = outcomes.filter { $0.1 == .restored }
    let refused = outcomes.filter { $0.1 != .restored }
    if !restored.isEmpty {
      await system.raiseAndFocus(restored.map(\.0), focusLast: restored.last?.0)
    }
    system.commitUndoElements([])
    if refused.isEmpty {
      let count = restored.count
      return ScreenToolResult(
        isDone: true,
        text: count == 1 ? "Restored \(restored[0].0.appName)." : "Restored \(count) windows.")
    }
    let notes = refused.map { ref, state -> String in
      switch state {
      case .blocked: "\(ref.appName) is off limits."
      case .vanished: "\(ref.appName) closed before restoring."
      case .refused: "\(ref.appName) could not be moved back."
      case .failed: "Could not restore \(ref.appName)."
      case .restored: ""
      }
    }
    return ScreenToolResult(
      isDone: false,
      text: (restored.isEmpty ? "" : "Restored \(restored.count). ") + notes.joined(separator: " "))
  }

  // MARK: - Resolving specific placements

  private struct TargetItem: Sendable {
    let snapshot: WindowSnapshot
    var target: CGRect
  }

  private enum RestoreState: Sendable {
    case restored, blocked, vanished, refused, failed
  }

  private enum MoveStatus: Sendable {
    case placed(WindowRef, actual: CGRect)
    case widerThanTarget(WindowRef, actual: CGRect)
    case wrongPlace(WindowRef, actual: CGRect)
    case stuckUnmoved(WindowRef)
    case stuckMinimized(WindowRef)
    case stuckFullScreen(WindowRef)
    case vanished(WindowRef)
    case timedOut(WindowRef)
    case cancelled(WindowRef)
    case failed(WindowRef)
  }

  private func arrangeSpecific(
    _ placements: [WindowPlacement],
    in display: WindowDisplay,
    deadline: ContinuousClock.Instant
  ) async -> ScreenToolResult {
    var notes: [String] = []
    var appNamesForLookup: [String] = []
    var resolvedPlacements: [(index: Int, placement: WindowPlacement, appName: String?)] = []
    var needsFrontWindow = false

    for (index, placement) in placements.enumerated() {
      if let rawApp = placement.app {
        if system.isBlocked(appName: rawApp, bundleID: nil) {
          notes.append("\(rawApp) is off limits.")
          continue
        }
        let resolved = await system.resolveAppName(rawApp)
        guard let appName = resolved else {
          notes.append("Could not find \(rawApp).")
          continue
        }
        if system.isBlocked(appName: appName, bundleID: nil) {
          notes.append("\(appName) is off limits.")
          continue
        }
        resolvedPlacements.append((index, placement, appName))
        if !appNamesForLookup.contains(appName) { appNamesForLookup.append(appName) }
      } else {
        needsFrontWindow = true
        resolvedPlacements.append((index, placement, nil))
      }
    }

    // Capture the front window BEFORE opening or raising any app so "this window left and Safari
    // right" always means the window that was in front when the user spoke.
    var frontWindow: WindowSnapshot?
    var frontBlockedName: String?
    if needsFrontWindow {
      if let front = await system.frontmostApp(),
        system.isBlocked(appName: front.name, bundleID: front.bundleID)
      {
        frontBlockedName = front.name
      } else {
        frontWindow = await system.frontmostWindow(in: display, deadline: deadline)
      }
    }

    if Task.isCancelled || clock() >= deadline {
      return ScreenToolResult(isDone: false, text: "Cancelled.")
    }

    // Fetch running windows for all distinct named apps in parallel, opening closed/windowless ones.
    let windowsByApp = await fetchWindows(for: appNamesForLookup, deadline: deadline)

    var usedRefs: [WindowRef] = []
    var items: [TargetItem] = []

    for entry in resolvedPlacements {
      let targetFrame = WindowPlaces.frame(for: entry.placement.place, in: display.visibleFrame)
      if let appName = entry.appName {
        guard let appResult = windowsByApp[appName] else {
          notes.append("Could not reach \(appName).")
          continue
        }
        switch appResult {
        case .blocked:
          notes.append("\(appName) is off limits.")
          continue
        case .failedOpen(let reason):
          notes.append(reason)
          continue
        case .windows(let list):
          let unused = list.filter { candidate in
            !usedRefs.contains(where: { system.isSameWindow($0, candidate.ref) })
          }
          let chosen: WindowSnapshot?
          if let titlePiece = entry.placement.window, !titlePiece.isEmpty {
            chosen = unused.first {
              $0.ref.title.localizedCaseInsensitiveContains(titlePiece)
            }
            if chosen == nil {
              notes.append("No window matching \"\(titlePiece)\" in \(appName).")
              continue
            }
          } else {
            chosen = unused.first
            if chosen == nil {
              notes.append(
                list.isEmpty
                  ? "\(appName) has no open window."
                  : "Only \(list.count == 1 ? "one window is" : "\(list.count) windows are") open in \(appName).")
              continue
            }
          }
          if let chosen {
            if system.isBlocked(appName: chosen.ref.appName, bundleID: chosen.ref.bundleID) {
              notes.append("\(chosen.ref.appName) is off limits.")
              continue
            }
            usedRefs.append(chosen.ref)
            items.append(TargetItem(snapshot: chosen, target: targetFrame))
          }
        }
      } else {
        if let frontBlockedName {
          notes.append("\(frontBlockedName) is off limits.")
          continue
        }
        guard let front = frontWindow,
          !usedRefs.contains(where: { system.isSameWindow($0, front.ref) })
        else {
          notes.append("No window is in front.")
          continue
        }
        if system.isBlocked(appName: front.ref.appName, bundleID: front.ref.bundleID) {
          notes.append("\(front.ref.appName) is off limits.")
          continue
        }
        usedRefs.append(front.ref)
        items.append(TargetItem(snapshot: front, target: targetFrame))
      }
    }

    guard !items.isEmpty else {
      return ScreenToolResult(
        isDone: false,
        text: notes.isEmpty ? "No matching windows were found." : notes.joined(separator: " "))
    }

    return await apply(
      items: items, in: display.visibleFrame, notes: notes, focusLast: items.last?.snapshot.ref,
      deadline: deadline)
  }

  private enum AppLookupResult: Sendable {
    case windows([WindowSnapshot])
    case blocked
    case failedOpen(String)
  }

  private func fetchWindows(
    for appNames: [String],
    deadline: ContinuousClock.Instant
  ) async -> [String: AppLookupResult] {
    guard !appNames.isEmpty else { return [:] }
    let system = self.system
    let launchTimeout = self.launchTimeout
    let launchPoll = self.launchPoll
    let sleeper = self.sleeper
    let clock = self.clock

    return await withTaskGroup(of: (String, AppLookupResult).self) { group in
      for appName in appNames {
        group.addTask {
          if Task.isCancelled || clock() >= deadline {
            return (appName, .failedOpen("Timed out waiting for \(appName)."))
          }
          if system.isBlocked(appName: appName, bundleID: nil) {
            return (appName, .blocked)
          }
          let existing = await system.windows(for: appName, deadline: deadline)
          if !existing.isEmpty { return (appName, .windows(existing)) }
          if Task.isCancelled || clock() >= deadline {
            return (appName, .failedOpen("Timed out waiting for \(appName)."))
          }
          // Closed, or running with zero windows: ask macOS to show one and wait until deadline.
          do {
            try await system.openApp(appName)
          } catch {
            return (appName, .failedOpen("Could not open \(appName)."))
          }
          let launchDeadline = min(deadline, clock().advanced(by: launchTimeout))
          while !Task.isCancelled && clock() < launchDeadline {
            let found = await system.windows(for: appName, deadline: launchDeadline)
            if !found.isEmpty { return (appName, .windows(found)) }
            await sleeper(launchPoll)
          }
          let found = await system.windows(for: appName, deadline: deadline)
          return (appName, .windows(found))
        }
      }
      var results: [String: AppLookupResult] = [:]
      for await (name, result) in group { results[name] = result }
      return results
    }
  }

  // MARK: - Applying frames side by side

  private func apply(
    items: [TargetItem],
    in area: CGRect,
    notes: [String],
    focusLast: WindowRef?,
    deadline: ContinuousClock.Instant
  ) async -> ScreenToolResult {
    if Task.isCancelled {
      return ScreenToolResult(isDone: false, text: "Cancelled.")
    }

    let targets = items.map(\.target)
    let minSizes = items.map { $0.snapshot.minimumSize ?? .zero }
    var adjusted = WindowPlaces.resolveMinimumSizes(
      targets: targets, minimumSizes: minSizes, in: area)

    var planned: [TargetItem] = items
    for index in planned.indices {
      planned[index].target = adjusted.frames[index]
    }

    let system = self.system
    let fullScreenTimeout = self.fullScreenTimeout
    let fullScreenPoll = self.fullScreenPoll
    let minimizeTimeout = self.minimizeTimeout
    let minimizePoll = self.minimizePoll
    let sleeper = self.sleeper
    let clock = self.clock

    var statusByRef = await Self.moveBatch(
      planned,
      system: system,
      fullScreenTimeout: fullScreenTimeout,
      fullScreenPoll: fullScreenPoll,
      minimizeTimeout: minimizeTimeout,
      minimizePoll: minimizePoll,
      deadline: deadline,
      sleeper: sleeper,
      clock: clock)

    // Pass 2: most apps omit AXMinimumSize. Reflow using observed sizes for windows that actually
    // moved/resized into place wider or taller than their slot.
    var wideApps: [String] = []
    var observedMins = minSizes
    var actualFrames: [WindowRef: CGRect] = [:]
    var touchedRefs: Set<WindowRef> = []

    for (index, item) in planned.enumerated() {
      let ref = item.snapshot.ref
      guard let status = statusByRef[ref] else { continue }
      switch status {
      case .placed(_, let actual):
        actualFrames[ref] = actual
        touchedRefs.insert(ref)
      case .widerThanTarget(_, let actual):
        actualFrames[ref] = actual
        touchedRefs.insert(ref)
        let widthNeeded = actual.width > item.target.width + 12 ? actual.width : observedMins[index].width
        let heightNeeded = actual.height > item.target.height + 12 ? actual.height : observedMins[index].height
        observedMins[index] = CGSize(
          width: max(observedMins[index].width, widthNeeded),
          height: max(observedMins[index].height, heightNeeded))
        if !wideApps.contains(ref.appName) { wideApps.append(ref.appName) }
      case .wrongPlace(_, let actual):
        actualFrames[ref] = actual
        touchedRefs.insert(ref)
      default:
        break
      }
    }

    if !wideApps.isEmpty && !Task.isCancelled && clock() < deadline {
      let reflowed = WindowPlaces.resolveMinimumSizes(
        targets: targets, minimumSizes: observedMins, in: area)
      adjusted = reflowed
      var toReflow: [TargetItem] = []
      for (index, item) in planned.enumerated() {
        let ref = item.snapshot.ref
        planned[index].target = reflowed.frames[index]
        guard let currentActual = actualFrames[ref] else { continue }
        if !WindowPlaces.matches(currentActual, reflowed.frames[index]) {
          toReflow.append(TargetItem(snapshot: item.snapshot, target: reflowed.frames[index]))
        }
      }
      if !toReflow.isEmpty {
        let reflowStatuses = await Self.moveBatch(
          toReflow,
          system: system,
          fullScreenTimeout: fullScreenTimeout,
          fullScreenPoll: fullScreenPoll,
          minimizeTimeout: minimizeTimeout,
          minimizePoll: minimizePoll,
          deadline: deadline,
          sleeper: sleeper,
          clock: clock,
          skipPreparation: true)
        for (ref, status) in reflowStatuses {
          switch status {
          case .placed(_, let actual):
            actualFrames[ref] = actual
            touchedRefs.insert(ref)
            statusByRef[ref] = .placed(ref, actual: actual)
          case .widerThanTarget(_, let actual), .wrongPlace(_, let actual):
            actualFrames[ref] = actual
            touchedRefs.insert(ref)
            statusByRef[ref] = .wrongPlace(ref, actual: actual)
          case .stuckUnmoved:
            // Preserve the pass-1 read-back frame for strict final verification below.
            if let firstActual = actualFrames[ref] {
              statusByRef[ref] = .wrongPlace(ref, actual: firstActual)
            } else {
              statusByRef[ref] = status
            }
          default:
            statusByRef[ref] = status
          }
        }
      }
    }

    // Strict final check: a window counts as placed only when its final read-back frame matches
    // its (adjusted) target within tolerance.
    var verifiedPlaced: [WindowRef] = []
    var failureNotes = notes
    for item in planned {
      let ref = item.snapshot.ref
      guard let status = statusByRef[ref] else { continue }
      switch status {
      case .placed, .widerThanTarget, .wrongPlace:
        if let finalActual = actualFrames[ref], WindowPlaces.matches(finalActual, item.target) {
          verifiedPlaced.append(ref)
        } else {
          failureNotes.append("\(ref.appName) could not be moved there.")
        }
      case .stuckUnmoved:
        failureNotes.append("\(ref.appName) did not move.")
      case .stuckMinimized:
        failureNotes.append("\(ref.appName) could not be opened.")
      case .stuckFullScreen:
        failureNotes.append("\(ref.appName) stayed in full screen.")
      case .vanished:
        failureNotes.append("\(ref.appName) closed while moving.")
      case .timedOut:
        failureNotes.append("\(ref.appName) took too long.")
      case .cancelled:
        failureNotes.append("Cancelled.")
      case .failed:
        failureNotes.append("Could not move \(ref.appName).")
      }
    }

    // Keep undo frames for every window that actually responded/moved, even if placement was partial,
    // and replace the previous undo set only when something was actually moved.
    let undoEntries = planned.filter { touchedRefs.contains($0.snapshot.ref) }
    if !undoEntries.isEmpty {
      lastFrames = undoEntries.map { ($0.snapshot.ref, $0.snapshot.frame) }
      system.commitUndoElements(Set(undoEntries.map(\.snapshot.ref)))
    }

    let orderedRaise = planned.map(\.snapshot.ref).filter { touchedRefs.contains($0) }
    if !orderedRaise.isEmpty {
      let chosenFocus =
        focusLast.flatMap { orderedRaise.contains($0) ? $0 : nil } ?? orderedRaise.last
      await system.raiseAndFocus(orderedRaise, focusLast: chosenFocus)
    }

    let roomNote: String? = {
      guard !wideApps.isEmpty else { return nil }
      let who = Self.joinNames(wideApps)
      let verb = wideApps.count == 1 ? "needs" : "need"
      if adjusted.overlaps {
        return "\(who) \(verb) more room, so it overlaps a little."
      }
      if planned.count > wideApps.count {
        return "\(who) \(verb) more room, so the others are narrower."
      }
      return "\(who) kept its larger minimum size."
    }()

    if failureNotes.isEmpty {
      return ScreenToolResult(isDone: true, text: roomNote ?? Self.placedSummary(verifiedPlaced))
    }

    var parts: [String] = []
    if !verifiedPlaced.isEmpty {
      parts.append(roomNote ?? Self.placedSummary(verifiedPlaced))
    }
    parts.append(contentsOf: failureNotes)
    return ScreenToolResult(isDone: false, text: parts.joined(separator: " "))
  }

  private static func moveBatch(
    _ planned: [TargetItem],
    system: any WindowSystem,
    fullScreenTimeout: Duration,
    fullScreenPoll: Duration,
    minimizeTimeout: Duration,
    minimizePoll: Duration,
    deadline: ContinuousClock.Instant,
    sleeper: @escaping @Sendable (Duration) async -> Void,
    clock: @escaping @Sendable () -> ContinuousClock.Instant,
    skipPreparation: Bool = false
  ) async -> [WindowRef: MoveStatus] {
    let byPID = Dictionary(grouping: planned, by: { $0.snapshot.ref.pid })
    return await withTaskGroup(of: [(WindowRef, MoveStatus)].self) { group in
      for (_, batch) in byPID {
        group.addTask {
          var results: [(WindowRef, MoveStatus)] = []
          for item in batch {
            let status = await Self.moveOne(
              item,
              system: system,
              fullScreenTimeout: fullScreenTimeout,
              fullScreenPoll: fullScreenPoll,
              minimizeTimeout: minimizeTimeout,
              minimizePoll: minimizePoll,
              deadline: deadline,
              sleeper: sleeper,
              clock: clock,
              skipPreparation: skipPreparation)
            results.append((item.snapshot.ref, status))
          }
          return results
        }
      }
      var all: [WindowRef: MoveStatus] = [:]
      for await batch in group {
        for (ref, status) in batch { all[ref] = status }
      }
      return all
    }
  }

  private static func moveOne(
    _ item: TargetItem,
    system: any WindowSystem,
    fullScreenTimeout: Duration,
    fullScreenPoll: Duration,
    minimizeTimeout: Duration,
    minimizePoll: Duration,
    deadline: ContinuousClock.Instant,
    sleeper: @escaping @Sendable (Duration) async -> Void,
    clock: @escaping @Sendable () -> ContinuousClock.Instant,
    skipPreparation: Bool = false
  ) async -> MoveStatus {
    let ref = item.snapshot.ref
    if Task.isCancelled { return .cancelled(ref) }
    if clock() >= deadline { return .timedOut(ref) }
    if system.isBlocked(appName: ref.appName, bundleID: ref.bundleID) {
      return .failed(ref)
    }

    if !skipPreparation {
      if item.snapshot.isMinimized {
        guard await system.unminimize(ref) else { return .stuckMinimized(ref) }
        let minDeadline = min(deadline, clock().advanced(by: minimizeTimeout))
        var restored = false
        while !Task.isCancelled && clock() < minDeadline {
          guard let current = await system.readWindow(ref) else { return .vanished(ref) }
          if !current.isMinimized {
            restored = true
            break
          }
          await sleeper(minimizePoll)
        }
        if Task.isCancelled { return .cancelled(ref) }
        if !restored { return .stuckMinimized(ref) }
      }

      if item.snapshot.isFullScreen {
        guard await system.exitFullScreen(ref) else { return .stuckFullScreen(ref) }
        let fsDeadline = min(deadline, clock().advanced(by: fullScreenTimeout))
        var left = false
        while !Task.isCancelled && clock() < fsDeadline {
          guard let current = await system.readWindow(ref) else { return .vanished(ref) }
          if !current.isFullScreen {
            left = true
            break
          }
          await sleeper(fullScreenPoll)
        }
        if Task.isCancelled { return .cancelled(ref) }
        if !left { return .stuckFullScreen(ref) }
      }
    }

    if Task.isCancelled { return .cancelled(ref) }
    if clock() >= deadline { return .timedOut(ref) }

    var outcome = await system.setFrame(ref, to: item.target)
    if case .moved(let actual) = outcome,
      !WindowPlaces.matches(actual, item.target),
      !Task.isCancelled, clock() < deadline
    {
      await sleeper(.milliseconds(20))
      if !Task.isCancelled, clock() < deadline {
        outcome = await system.setFrame(ref, to: item.target)
      }
    }

    switch outcome {
    case .moved(let actual):
      if WindowPlaces.matches(actual, item.target) {
        return .placed(ref, actual: actual)
      }
      let unmoved =
        WindowPlaces.matches(actual, item.snapshot.frame, tolerance: 2)
        && !WindowPlaces.matches(item.snapshot.frame, item.target)
      if unmoved {
        return .stuckUnmoved(ref)
      }
      if actual.width > item.target.width + 12 || actual.height > item.target.height + 12 {
        return .widerThanTarget(ref, actual: actual)
      }
      return .wrongPlace(ref, actual: actual)
    case .vanished:
      return .vanished(ref)
    case .failed:
      return .failed(ref)
    }
  }

  private static func joinNames(_ names: [String]) -> String {
    switch names.count {
    case 0: ""
    case 1: names[0]
    case 2: "\(names[0]) and \(names[1])"
    default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
  }

  private static func placedSummary(_ refs: [WindowRef]) -> String {
    let uniqueNames = refs.reduce(into: [String]()) { acc, ref in
      if !acc.contains(ref.appName) { acc.append(ref.appName) }
    }
    if refs.count == 1 { return "Placed \(refs[0].appName)." }
    if uniqueNames.count == 2 && refs.count == 2 {
      return "Placed \(uniqueNames[0]) and \(uniqueNames[1])."
    }
    return "Placed \(refs.count) windows."
  }
}

// MARK: - Real macOS Accessibility backend

final class SystemWindowBackend: WindowSystem {
  private static let axTimeout: Float = 0.4
  private static let ownPID = ProcessInfo.processInfo.processIdentifier

  /// Keeps working handles separate from undo handles so a failing arrangement never wipes the
  /// exact `AXUIElement` identities needed to undo the previous arrangement.
  /// `AXUIElement` is a CoreFoundation handle accessed strictly under `lock` and via AX IPC.
  private final class ElementStore: @unchecked Sendable {
    private let lock = NSLock()
    private var working: [WindowRef: AXUIElement] = [:]
    private var undo: [WindowRef: AXUIElement] = [:]

    func storeWorking(_ element: AXUIElement, for ref: WindowRef) {
      lock.withLock { working[ref] = element }
    }

    func workingElement(_ ref: WindowRef) -> AXUIElement? {
      lock.withLock { working[ref] }
    }

    func undoElement(_ ref: WindowRef) -> AXUIElement? {
      lock.withLock { undo[ref] }
    }

    func removeWorking(_ ref: WindowRef) {
      lock.withLock { _ = working.removeValue(forKey: ref) }
    }

    func removeUndo(_ ref: WindowRef) {
      lock.withLock { _ = undo.removeValue(forKey: ref) }
    }

    func clearWorking() {
      lock.withLock { working.removeAll() }
    }

    func commitUndo(_ refs: Set<WindowRef>) {
      lock.withLock {
        var next: [WindowRef: AXUIElement] = [:]
        for ref in refs {
          if let element = working[ref] {
            next[ref] = element
          } else if let existing = undo[ref] {
            next[ref] = existing
          }
        }
        undo = next
      }
    }

    func sameElement(_ lhs: WindowRef, _ rhs: WindowRef) -> Bool {
      lock.withLock {
        guard let a = working[lhs] ?? undo[lhs], let b = working[rhs] ?? undo[rhs] else {
          return false
        }
        return CFEqual(a, b)
      }
    }
  }

  private let elements = ElementStore()

  func beginArrangement() {
    elements.clearWorking()
  }

  func commitUndoElements(_ refs: Set<WindowRef>) {
    elements.commitUndo(refs)
  }

  func isSameWindow(_ lhs: WindowRef, _ rhs: WindowRef) -> Bool {
    if elements.sameElement(lhs, rhs) { return true }
    if let a = lhs.windowID, let b = rhs.windowID { return a == b }
    return lhs == rhs
  }

  func isBlocked(appName: String, bundleID: String?) -> Bool {
    AgentPolicy.isBlocked(app: appName) || AgentPolicy.isBlocked(bundleID: bundleID)
  }

  func activeDisplay() async -> WindowDisplay? {
    await MainActor.run {
      guard let primary = NSScreen.screens.first else { return nil }
      let primaryHeight = primary.frame.height
      let screen = Self.screenOfFrontWindow(primaryHeight: primaryHeight) ?? NSScreen.main ?? primary
      let axFrame = WindowPlaces.areaRect(
        fromVisibleFrame: screen.frame, primaryHeight: primaryHeight)
      let axVisible = WindowPlaces.areaRect(
        fromVisibleFrame: screen.visibleFrame, primaryHeight: primaryHeight)
      return WindowDisplay(frame: axFrame, visibleFrame: axVisible)
    }
  }

  func frontmostApp() async -> (name: String, bundleID: String?)? {
    await MainActor.run {
      let own = ProcessInfo.processInfo.processIdentifier
      if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own {
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        return (name, app.bundleIdentifier)
      }
      let list =
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
      for entry in list {
        guard entry[kCGWindowLayer as String] as? Int == 0,
          let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
          pid != own,
          let app = NSRunningApplication(processIdentifier: pid)
        else { continue }
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        return (name, app.bundleIdentifier)
      }
      return nil
    }
  }

  func frontmostWindow(in display: WindowDisplay, deadline: ContinuousClock.Instant?) async -> WindowSnapshot? {
    let target = await MainActor.run { () -> (pid_t, String, String?)? in
      let own = ProcessInfo.processInfo.processIdentifier
      if let app = NSWorkspace.shared.frontmostApplication,
        app.processIdentifier != own,
        app.activationPolicy == .regular
      {
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        return (app.processIdentifier, name, app.bundleIdentifier)
      }
      let list =
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
      for entry in list {
        guard entry[kCGWindowLayer as String] as? Int == 0,
          let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
          pid != own,
          let app = NSRunningApplication(processIdentifier: pid),
          app.activationPolicy == .regular
        else { continue }
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        return (pid, name, app.bundleIdentifier)
      }
      return nil
    }
    guard let (pid, name, bundleID) = target,
      !isBlocked(appName: name, bundleID: bundleID)
    else { return nil }

    return await Task.detached(priority: .userInitiated) {
      Self.readFrontmostWindow(
        pid: pid, appName: name, bundleID: bundleID, display: display, store: self.elements, deadline: deadline)
    }.value
  }

  /// Picks the frontmost window with preference: focused -> main -> first usable on active screen.
  static func pickFrontmostWindow<W>(
    focused: W?,
    main: W?,
    listed: [W],
    isUsable: (W) -> Bool,
    isOnDisplay: (W) -> Bool
  ) -> W? {
    if let focused, isUsable(focused) { return focused }
    if let main, isUsable(main), isOnDisplay(main) { return main }
    return listed.first { isUsable($0) && isOnDisplay($0) }
  }

  private static func readFrontmostWindow(
    pid: pid_t, appName: String, bundleID: String?, display: WindowDisplay, store: ElementStore,
    deadline: ContinuousClock.Instant?
  ) -> WindowSnapshot? {
    guard AXIsProcessTrusted() else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, axTimeout)

    func copyWindow(attribute: String, index: Int) -> WindowSnapshot? {
      var raw: CFTypeRef?
      guard AXUIElementCopyAttributeValue(app, attribute as CFString, &raw) == .success,
        let raw, CFGetTypeID(raw) == AXUIElementGetTypeID()
      else { return nil }
      let element = raw as! AXUIElement
      return readSingleWindow(
        element: element, pid: pid, appName: appName, bundleID: bundleID, windowIndex: index,
        store: store)
    }

    let focused = copyWindow(attribute: kAXFocusedWindowAttribute, index: -1)
    if let focused, !focused.isMinimized { return focused }
    let main = copyWindow(attribute: kAXMainWindowAttribute, index: -2)
    if let main, !main.isMinimized, mostlyInside(main.frame, display.frame) { return main }
    let listed = readWindows(pid: pid, appName: appName, bundleID: bundleID, store: store, deadline: deadline)
    return pickFrontmostWindow(
      focused: focused,
      main: main,
      listed: listed,
      isUsable: { !$0.isMinimized },
      isOnDisplay: { mostlyInside($0.frame, display.frame) })
  }

  func resolveAppName(_ raw: String) async -> String? {
    await MainActor.run {
      let installed = Array(Desktop.apps.keys)
      if let match = AppNames.openTarget(raw, installedApps: installed) { return match }
      let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !wanted.isEmpty else { return nil }
      for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        if app.localizedName?.lowercased() == wanted {
          return app.localizedName
        }
      }
      return nil
    }
  }

  func isAppRunning(_ appName: String) async -> Bool {
    await MainActor.run { Self.runningApp(named: appName) != nil }
  }

  func openApp(_ appName: String) async throws {
    guard !isBlocked(appName: appName, bundleID: nil) else {
      throw Problem("\(appName) is off limits.")
    }
    _ = try await Desktop.openApp(appName)
  }

  func windows(
    for appName: String, deadline: ContinuousClock.Instant?
  ) async -> [WindowSnapshot] {
    if let deadline, ContinuousClock.now >= deadline { return [] }
    guard !isBlocked(appName: appName, bundleID: nil) else { return [] }
    let target = await MainActor.run { () -> (pid_t, String, String?)? in
      guard let app = Self.runningApp(named: appName) else { return nil }
      let displayName = app.localizedName ?? appName
      return (app.processIdentifier, displayName, app.bundleIdentifier)
    }
    if let deadline, ContinuousClock.now >= deadline { return [] }
    guard let (pid, displayName, bundleID) = target,
      !isBlocked(appName: displayName, bundleID: bundleID),
      pid != Self.ownPID
    else { return [] }

    return await Task.detached(priority: .userInitiated) {
      Self.readWindows(
        pid: pid, appName: displayName, bundleID: bundleID, store: self.elements, deadline: deadline)
    }.value
  }

  func visibleWindowsOnActiveScreen(
    in display: WindowDisplay, limit: Int, deadline: ContinuousClock.Instant?
  ) async -> [WindowSnapshot] {
    if let deadline, ContinuousClock.now >= deadline { return [] }
    let candidates = await MainActor.run { () -> [(pid: pid_t, name: String, bundleID: String?, id: CGWindowID, bounds: CGRect)] in
      let list =
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
      var found: [(pid_t, String, String?, CGWindowID, CGRect)] = []
      for entry in list {
        if let deadline, ContinuousClock.now >= deadline { break }
        guard entry[kCGWindowLayer as String] as? Int == 0,
          let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
          pid != Self.ownPID,
          let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0.1,
          let dict = entry[kCGWindowBounds as String] as? NSDictionary,
          let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
          bounds.width >= 60, bounds.height >= 60,
          Self.mostlyInside(bounds, display.frame),
          let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
          let app = NSRunningApplication(processIdentifier: pid),
          app.activationPolicy == .regular
        else { continue }
        let name = app.localizedName ?? ""
        guard !AgentPolicy.isBlocked(app: name), !AgentPolicy.isBlocked(bundleID: app.bundleIdentifier)
        else { continue }
        found.append((pid, name, app.bundleIdentifier, windowID, bounds))
      }
      return found
    }

    guard !candidates.isEmpty else { return [] }
    if let deadline, ContinuousClock.now >= deadline { return [] }

    // Read each candidate app's AX windows in parallel off the main thread.
    let distinctPIDs = Array(Set(candidates.map(\.pid)))
    let axByPID = await withTaskGroup(of: (pid_t, [WindowSnapshot]).self) { group in
      for pid in distinctPIDs {
        if let deadline, ContinuousClock.now >= deadline { break }
        guard let sample = candidates.first(where: { $0.pid == pid }) else { continue }
        group.addTask {
          if let deadline, ContinuousClock.now >= deadline { return (pid, []) }
          let list = Self.readWindows(
            pid: pid, appName: sample.name, bundleID: sample.bundleID, store: self.elements,
            deadline: deadline)
          return (pid, list)
        }
      }
      var result: [pid_t: [WindowSnapshot]] = [:]
      for await (pid, list) in group { result[pid] = list }
      return result
    }

    var matched: [WindowSnapshot] = []
    var claimed: Set<WindowRef> = []
    for candidate in candidates {
      if let deadline, ContinuousClock.now >= deadline { break }
      guard matched.count < limit else { break }
      let axList = (axByPID[candidate.pid] ?? []).filter { !claimed.contains($0.ref) && !$0.isMinimized }
      if let hit = axList.first(where: { Self.boundsMatch($0.frame, candidate.bounds) }) {
        let withID = WindowRef(
          pid: hit.ref.pid,
          appName: hit.ref.appName,
          bundleID: hit.ref.bundleID,
          windowIndex: hit.ref.windowIndex,
          title: hit.ref.title,
          windowID: candidate.id)
        if let element = elements.workingElement(hit.ref) {
          elements.storeWorking(element, for: withID)
        }
        claimed.insert(hit.ref)
        matched.append(
          WindowSnapshot(
            ref: withID,
            frame: hit.frame,
            isMinimized: hit.isMinimized,
            isFullScreen: hit.isFullScreen,
            minimumSize: hit.minimumSize))
      }
    }
    return matched
  }

  func unminimize(_ ref: WindowRef) async -> Bool {
    guard !isBlocked(appName: ref.appName, bundleID: ref.bundleID) else { return false }
    return await Task.detached(priority: .userInitiated) {
      guard let element = self.elements.workingElement(ref) else { return false }
      AXUIElementSetMessagingTimeout(element, Self.axTimeout)
      return AXUIElementSetAttributeValue(
        element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
    }.value
  }

  func exitFullScreen(_ ref: WindowRef) async -> Bool {
    guard !isBlocked(appName: ref.appName, bundleID: ref.bundleID) else { return false }
    return await Task.detached(priority: .userInitiated) {
      guard let element = self.elements.workingElement(ref) else { return false }
      AXUIElementSetMessagingTimeout(element, Self.axTimeout)
      return AXUIElementSetAttributeValue(
        element, "AXFullScreen" as CFString, kCFBooleanFalse) == .success
    }.value
  }

  func readWindow(_ ref: WindowRef) async -> WindowSnapshot? {
    guard !isBlocked(appName: ref.appName, bundleID: ref.bundleID) else { return nil }
    return await Task.detached(priority: .userInitiated) {
      guard let element = self.elements.workingElement(ref) else { return nil }
      guard let snap = Self.readSnapshotBatch(element: element, ref: ref) else {
        self.elements.removeWorking(ref)
        return nil
      }
      return snap
    }.value
  }

  func setFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome {
    guard !isBlocked(appName: ref.appName, bundleID: ref.bundleID) else { return .failed }
    return await Task.detached(priority: .userInitiated) {
      guard let element = self.elements.workingElement(ref) else { return .vanished }
      let outcome = Self.applyFrame(element, to: target)
      if outcome == .vanished { self.elements.removeWorking(ref) }
      return outcome
    }.value
  }

  func restoreFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome {
    guard !isBlocked(appName: ref.appName, bundleID: ref.bundleID) else { return .failed }
    return await Task.detached(priority: .userInitiated) {
      // Never guess a different window by index or title on undo.
      guard let element = self.elements.undoElement(ref) else { return .vanished }
      let outcome = Self.applyFrame(element, to: target)
      if outcome == .vanished { self.elements.removeUndo(ref) }
      return outcome
    }.value
  }

  func raiseAndFocus(_ refs: [WindowRef], focusLast: WindowRef?) async {
    let allowed = refs.filter { !isBlocked(appName: $0.appName, bundleID: $0.bundleID) }
    guard !allowed.isEmpty else { return }

    await Task.detached(priority: .userInitiated) {
      for ref in allowed {
        if let element = self.elements.workingElement(ref) ?? self.elements.undoElement(ref) {
          AXUIElementSetMessagingTimeout(element, Self.axTimeout)
          _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
      }
    }.value

    guard let focusLast, !isBlocked(appName: focusLast.appName, bundleID: focusLast.bundleID) else {
      return
    }
    await MainActor.run {
      if let app = NSRunningApplication(processIdentifier: focusLast.pid) {
        DesktopWorld.bringForward(app)
      }
    }
  }

  // MARK: - Private AX helpers

  private static func applyFrame(_ element: AXUIElement, to target: CGRect) -> WindowApplyOutcome {
    AXUIElementSetMessagingTimeout(element, axTimeout)
    var size = target.size
    if let value = AXValueCreate(.cgSize, &size) {
      if AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .invalidUIElement {
        return .vanished
      }
    }
    var origin = target.origin
    if let value = AXValueCreate(.cgPoint, &origin) {
      if AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .invalidUIElement {
        return .vanished
      }
    }
    size = target.size
    if let value = AXValueCreate(.cgSize, &size) {
      if AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .invalidUIElement {
        return .vanished
      }
    }
    guard let actual = readFrameBatch(element) else { return .vanished }
    return .moved(actual)
  }

  @MainActor private static func screenOfFrontWindow(primaryHeight: CGFloat) -> NSScreen? {
    let list =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    for entry in list {
      guard entry[kCGWindowLayer as String] as? Int == 0,
        let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
        pid != ownPID,
        let dict = entry[kCGWindowBounds as String] as? NSDictionary,
        let axBounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
        axBounds.width >= 60, axBounds.height >= 60
      else { continue }
      let cocoaRect = CGRect(
        x: axBounds.minX,
        y: primaryHeight - axBounds.maxY,
        width: axBounds.width,
        height: axBounds.height)
      if let best = NSScreen.screens.max(by: {
        overlapArea($0.frame, cocoaRect) < overlapArea($1.frame, cocoaRect)
      }), overlapArea(best.frame, cocoaRect) > 0 {
        return best
      }
    }
    return nil
  }

  @MainActor private static func runningApp(named appName: String) -> NSRunningApplication? {
    if let direct = Desktop.running(appName) { return direct }
    let wanted = appName.lowercased()
    return NSWorkspace.shared.runningApplications.first { app in
      app.activationPolicy == .regular
        && app.processIdentifier != ownPID
        && (app.localizedName?.lowercased() == wanted
          || app.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == wanted)
    }
  }

  private static let windowBatchKeys: [String] = [
    kAXRoleAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXMinimizedAttribute,
    "AXFullScreen",
    "AXMinimumSize",
  ]

  private static let snapshotBatchKeys: [String] = [
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXMinimizedAttribute,
    "AXFullScreen",
    "AXMinimumSize",
  ]

  private static let frameBatchKeys: [String] = [
    kAXPositionAttribute,
    kAXSizeAttribute,
  ]

  private static func copyMultiple(_ element: AXUIElement, _ keys: [String]) -> [String: CFTypeRef]? {
    AXUIElementSetMessagingTimeout(element, axTimeout)
    var rawValues: CFArray?
    let status = AXUIElementCopyMultipleAttributeValues(
      element, keys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues)
    guard status == .success, let values = rawValues as? [AnyObject], values.count == keys.count else {
      return nil
    }
    var dict: [String: CFTypeRef] = [:]
    dict.reserveCapacity(keys.count)
    for (key, value) in zip(keys, values) {
      if CFGetTypeID(value) != AXValueGetTypeID() || !isAXErrorValue(value) {
        dict[key] = value
      }
    }
    return dict
  }

  private static func isAXErrorValue(_ value: AnyObject) -> Bool {
    guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
    let axValue = value as! AXValue
    return AXValueGetType(axValue) == .axError
  }

  /// Walks items until the deadline is reached; exposed for deterministic smoke testing.
  static func readItemsUntilDeadline<T, R>(
    _ items: [T],
    deadline: ContinuousClock.Instant?,
    clock: () -> ContinuousClock.Instant = { .now },
    transform: (Int, T) -> R?
  ) -> [R] {
    var out: [R] = []
    for (index, item) in items.enumerated() {
      if let deadline, clock() >= deadline { break }
      if let value = transform(index, item) { out.append(value) }
    }
    return out
  }

  private static func readSingleWindow(
    element: AXUIElement, pid: pid_t, appName: String, bundleID: String?, windowIndex: Int,
    store: ElementStore
  ) -> WindowSnapshot? {
    guard let attrs = copyMultiple(element, windowBatchKeys) else { return nil }
    let role = attrs[kAXRoleAttribute] as? String ?? ""
    guard role == kAXWindowRole else { return nil }
    let subrole = attrs[kAXSubroleAttribute] as? String ?? ""
    guard subrole == kAXStandardWindowSubrole else { return nil }
    guard let origin = point(from: attrs[kAXPositionAttribute]),
      let winSize = size(from: attrs[kAXSizeAttribute]),
      winSize.width > 0, winSize.height > 0
    else { return nil }
    let title = attrs[kAXTitleAttribute] as? String ?? ""
    let minimized = attrs[kAXMinimizedAttribute] as? Bool ?? false
    let fullScreen = attrs["AXFullScreen"] as? Bool ?? false
    let minSize = size(from: attrs["AXMinimumSize"])
    let ref = WindowRef(
      pid: pid, appName: appName, bundleID: bundleID, windowIndex: windowIndex, title: title)
    store.storeWorking(element, for: ref)
    return WindowSnapshot(
      ref: ref,
      frame: CGRect(origin: origin, size: winSize),
      isMinimized: minimized,
      isFullScreen: fullScreen,
      minimumSize: minSize)
  }

  private static func readWindows(
    pid: pid_t, appName: String, bundleID: String?, store: ElementStore,
    deadline: ContinuousClock.Instant? = nil
  ) -> [WindowSnapshot] {
    guard AXIsProcessTrusted() else { return [] }
    if let deadline, ContinuousClock.now >= deadline { return [] }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, axTimeout)
    var rawValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawValue) == .success,
      let raw = rawValue as? [AXUIElement]
    else { return [] }

    return readItemsUntilDeadline(raw, deadline: deadline) { index, element in
      readSingleWindow(
        element: element, pid: pid, appName: appName, bundleID: bundleID, windowIndex: index,
        store: store)
    }
  }

  private static func readSnapshotBatch(element: AXUIElement, ref: WindowRef) -> WindowSnapshot? {
    guard let attrs = copyMultiple(element, snapshotBatchKeys),
      let origin = point(from: attrs[kAXPositionAttribute]),
      let winSize = size(from: attrs[kAXSizeAttribute]),
      winSize.width > 0, winSize.height > 0
    else { return nil }
    let minimized = attrs[kAXMinimizedAttribute] as? Bool ?? false
    let fullScreen = attrs["AXFullScreen"] as? Bool ?? false
    let minSize = size(from: attrs["AXMinimumSize"])
    return WindowSnapshot(
      ref: ref,
      frame: CGRect(origin: origin, size: winSize),
      isMinimized: minimized,
      isFullScreen: fullScreen,
      minimumSize: minSize)
  }

  private static func readFrameBatch(_ element: AXUIElement) -> CGRect? {
    guard let attrs = copyMultiple(element, frameBatchKeys),
      let origin = point(from: attrs[kAXPositionAttribute]),
      let winSize = size(from: attrs[kAXSizeAttribute]),
      winSize.width > 0, winSize.height > 0
    else { return nil }
    return CGRect(origin: origin, size: winSize)
  }

  private static func point(from raw: CFTypeRef?) -> CGPoint? {
    guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let ax = raw as! AXValue
    guard AXValueGetType(ax) == .cgPoint else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(ax, .cgPoint, &point) ? point : nil
  }

  private static func size(from raw: CFTypeRef?) -> CGSize? {
    guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let ax = raw as! AXValue
    guard AXValueGetType(ax) == .cgSize else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(ax, .cgSize, &size) ? size : nil
  }

  private static func boundsMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    abs(lhs.minX - rhs.minX) <= 6
      && abs(lhs.minY - rhs.minY) <= 6
      && abs(lhs.width - rhs.width) <= 6
      && abs(lhs.height - rhs.height) <= 6
  }

  private static func mostlyInside(_ window: CGRect, _ screen: CGRect) -> Bool {
    let area = window.width * window.height
    guard area > 0 else { return false }
    return overlapArea(window, screen) >= area * 0.5
  }

  private static func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let intersection = a.intersection(b)
    guard !intersection.isNull else { return 0 }
    return max(0, intersection.width) * max(0, intersection.height)
  }
}
