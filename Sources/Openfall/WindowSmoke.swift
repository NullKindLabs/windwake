#if DEBUG
  import AppKit
  import CoreGraphics
  import Foundation
  import OpenfallCore
  import os

  /// `--check-windows`: exercises `WindowArranger` against a fake `WindowSystem` covering
  /// refusing sizes, refused moves, full screen, minimized timeout, slow/parallel/hung apps,
  /// blocked apps, vanished windows, front window captured before open, separate undo identities,
  /// overlapping orders, two windows of one app, `.all`, and undo.
  @MainActor enum WindowSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-windows")

    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)
      Task { @MainActor in
        await runChecks()
        exit(0)
      }
      app.run()
    }

    private struct StateData: Sendable {
      var display = WindowDisplay(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875))
      var frontmost: (name: String, bundleID: String?)?
      var frontmostWindowOverride: WindowSnapshot?
      var apps: [String: String] = [:]
      var running: Set<String> = []
      var openedApps: [String] = []
      var readApps: [String] = []
      var visibleAllCalls = 0
      var windowsByApp: [String: [WindowSnapshot]] = [:]
      var visibleAll: [WindowSnapshot] = []
      var refusedApps: Set<String> = []
      var refusePositionApps: Set<String> = []
      var refuseResizeApps: Set<String> = []
      var minEnforcedWidth: [String: CGFloat] = [:]
      var vanishOnMove: Set<String> = []
      var exitFullScreenSucceeds: Set<String> = []
      var exitFullScreenReadsBeforeDone: [String: Int] = [:]
      var fullScreenReadCount: [String: Int] = [:]
      var stayMinimized: Set<String> = []
      var unminimized: [WindowRef] = []
      var exitedFullScreen: [WindowRef] = []
      var setFrameCalls: [(ref: WindowRef, target: CGRect)] = []
      var restoreFrameCalls: [(ref: WindowRef, target: CGRect)] = []
      var undoIDs: Set<WindowRef> = []
      var workingIDs: Set<WindowRef> = []
      var raised: [WindowRef] = []
      var focused: WindowRef?
      var slowApps: Set<String> = []
      var hungApps: Set<String> = []
      var switchFrontOnOpenTo: WindowSnapshot?
      var activeSlowCount = 0
      var maxParallelSlow = 0
      var inFlightSetFrame = 0
      var maxInFlightSetFrame = 0
      var sameWindowOverrides: Set<String> = []
      var trace: [String] = []
    }

    private final class FakeState: Sendable {
      let box = OSAllocatedUnfairLock(initialState: StateData())
      func withLock<R: Sendable>(_ body: @Sendable (inout StateData) -> R) -> R {
        box.withLock(body)
      }
    }

    private final class FakeClock: Sendable {
      let box = OSAllocatedUnfairLock(initialState: ContinuousClock.Instant.now)
      var now: ContinuousClock.Instant { box.withLock { $0 } }
      func advance(_ duration: Duration) {
        box.withLock { $0 = $0.advanced(by: duration) }
      }
    }

    private final class FakeWindowSystem: WindowSystem {
      let state: FakeState
      let openDelay: Duration
      let clock: FakeClock?
      init(_ state: FakeState, openDelay: Duration = .zero, clock: FakeClock? = nil) {
        self.state = state
        self.openDelay = openDelay
        self.clock = clock
      }

      func isBlocked(appName: String, bundleID: String?) -> Bool {
        AgentPolicy.isBlocked(app: appName) || AgentPolicy.isBlocked(bundleID: bundleID)
      }

      func isSameWindow(_ lhs: WindowRef, _ rhs: WindowRef) -> Bool {
        if let a = lhs.windowID, let b = rhs.windowID { return a == b }
        if state.withLock({ $0.sameWindowOverrides.contains("\(lhs.pid):\(lhs.windowIndex)|\(rhs.pid):\(rhs.windowIndex)") }) {
          return true
        }
        return lhs == rhs
      }

      func beginArrangement() {
        state.withLock { $0.workingIDs.removeAll() }
      }

      func commitUndoElements(_ refs: Set<WindowRef>) {
        state.withLock { s in
          var next: Set<WindowRef> = []
          for ref in refs {
            if s.workingIDs.contains(ref) || s.undoIDs.contains(ref) {
              next.insert(ref)
            }
          }
          s.undoIDs = next
        }
      }

      func activeDisplay() async -> WindowDisplay? {
        state.withLock { $0.display }
      }

      func frontmostApp() async -> (name: String, bundleID: String?)? {
        state.withLock { $0.frontmost }
      }

      func frontmostWindow(in display: WindowDisplay, deadline: ContinuousClock.Instant?) async -> WindowSnapshot? {
        state.withLock { s in
          if let snap = s.frontmostWindowOverride {
            s.workingIDs.insert(snap.ref)
            return snap
          }
          return s.visibleAll.first {
            !AgentPolicy.isBlocked(app: $0.ref.appName)
              && !AgentPolicy.isBlocked(bundleID: $0.ref.bundleID)
          }.map { snap in
            s.workingIDs.insert(snap.ref)
            return snap
          }
        }
      }

      func resolveAppName(_ raw: String) async -> String? {
        state.withLock { $0.apps[raw.lowercased()] }
      }

      func isAppRunning(_ appName: String) async -> Bool {
        state.withLock { $0.running.contains(appName) }
      }

      func openApp(_ appName: String) async throws {
        if isBlocked(appName: appName, bundleID: nil) {
          fatalError("Must never open blocked app \(appName)")
        }
        state.withLock { s in
          s.openedApps.append(appName)
          s.running.insert(appName)
          if s.windowsByApp[appName] == nil || s.windowsByApp[appName]?.isEmpty == true {
            let ref = WindowRef(
              pid: pid_t(500 + s.openedApps.count), appName: appName, windowID: CGWindowID(500 + s.openedApps.count))
            s.windowsByApp[appName] = [
              WindowSnapshot(ref: ref, frame: CGRect(x: 100, y: 100, width: 600, height: 500))
            ]
          }
          if let switched = s.switchFrontOnOpenTo {
            s.frontmostWindowOverride = switched
          }
        }
      }

      func windows(for appName: String, deadline: ContinuousClock.Instant?) async -> [WindowSnapshot] {
        if isBlocked(appName: appName, bundleID: nil) {
          fatalError("Must never read blocked app \(appName)")
        }
        let isHung = state.withLock { $0.hungApps.contains(appName) }
        if isHung {
          try? await Task.sleep(for: .milliseconds(250))
          return []
        }
        return state.withLock { s in
          s.readApps.append(appName)
          let list = s.windowsByApp[appName] ?? []
          for snap in list { s.workingIDs.insert(snap.ref) }
          return list
        }
      }

      func visibleWindowsOnActiveScreen(
        in display: WindowDisplay, limit: Int, deadline: ContinuousClock.Instant?
      ) async -> [WindowSnapshot] {
        state.withLock { s in
          s.visibleAllCalls += 1
          let picked = Array(s.visibleAll.filter {
            !AgentPolicy.isBlocked(app: $0.ref.appName) && !AgentPolicy.isBlocked(bundleID: $0.ref.bundleID)
          }.prefix(limit))
          for snap in picked { s.workingIDs.insert(snap.ref) }
          return picked
        }
      }

      func unminimize(_ ref: WindowRef) async -> Bool {
        state.withLock { s in
          s.unminimized.append(ref)
          if s.stayMinimized.contains(ref.appName) { return true }
          if var list = s.windowsByApp[ref.appName],
            let index = list.firstIndex(where: { $0.ref == ref })
          {
            let old = list[index]
            list[index] = WindowSnapshot(
              ref: old.ref, frame: old.frame, isMinimized: false,
              isFullScreen: old.isFullScreen, minimumSize: old.minimumSize)
            s.windowsByApp[ref.appName] = list
          }
          return true
        }
      }

      func exitFullScreen(_ ref: WindowRef) async -> Bool {
        state.withLock { s in
          s.exitedFullScreen.append(ref)
          return s.exitFullScreenSucceeds.contains(ref.appName)
        }
      }

      func readWindow(_ ref: WindowRef) async -> WindowSnapshot? {
        state.withLock { s in
          guard var list = s.windowsByApp[ref.appName],
            let index = list.firstIndex(where: { $0.ref == ref })
          else { return nil }
          let current = list[index]
          if current.isFullScreen, let needed = s.exitFullScreenReadsBeforeDone[ref.appName] {
            let count = (s.fullScreenReadCount[ref.appName] ?? 0) + 1
            s.fullScreenReadCount[ref.appName] = count
            if count >= needed {
              let updated = WindowSnapshot(
                ref: current.ref, frame: current.frame, isMinimized: current.isMinimized,
                isFullScreen: false, minimumSize: current.minimumSize)
              list[index] = updated
              s.windowsByApp[ref.appName] = list
              return updated
            }
          }
          return current
        }
      }

      func setFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome {
        if isBlocked(appName: ref.appName, bundleID: ref.bundleID) {
          fatalError("Must never move blocked app \(ref.appName)")
        }
        let isSlow = state.withLock { s -> Bool in
          s.inFlightSetFrame += 1
          s.maxInFlightSetFrame = max(s.maxInFlightSetFrame, s.inFlightSetFrame)
          return s.slowApps.contains(ref.appName)
        }
        if isSlow {
          state.withLock { s in
            s.activeSlowCount += 1
            s.maxParallelSlow = max(s.maxParallelSlow, s.activeSlowCount)
          }
          try? await Task.sleep(for: .milliseconds(60))
          state.withLock { $0.activeSlowCount -= 1 }
        }
        defer { state.withLock { $0.inFlightSetFrame -= 1 } }

        return state.withLock { s in
          s.setFrameCalls.append((ref, target))
          s.trace.append("move:\(ref.appName)")
          if s.vanishOnMove.contains(ref.appName) {
            s.windowsByApp[ref.appName]?.removeAll { $0.ref == ref }
            s.workingIDs.remove(ref)
            return .vanished
          }
          let original = s.windowsByApp[ref.appName]?.first { $0.ref == ref }?.frame ?? target
          var actual = target
          if s.refusedApps.contains(ref.appName) {
            actual = original
          } else if s.refusePositionApps.contains(ref.appName) {
            // Took the requested size, refused the requested origin.
            actual = CGRect(origin: original.origin, size: target.size)
          } else if s.refuseResizeApps.contains(ref.appName) {
            // Took the requested origin, refused the requested size.
            actual = CGRect(origin: target.origin, size: original.size)
          } else if let minW = s.minEnforcedWidth[ref.appName], actual.width < minW {
            actual.size.width = minW
          }
          if var list = s.windowsByApp[ref.appName],
            let index = list.firstIndex(where: { $0.ref == ref })
          {
            let old = list[index]
            list[index] = WindowSnapshot(
              ref: old.ref, frame: actual, isMinimized: old.isMinimized,
              isFullScreen: old.isFullScreen, minimumSize: old.minimumSize)
            s.windowsByApp[ref.appName] = list
          }
          return .moved(actual)
        }
      }

      func restoreFrame(_ ref: WindowRef, to target: CGRect) async -> WindowApplyOutcome {
        if isBlocked(appName: ref.appName, bundleID: ref.bundleID) {
          fatalError("Must never restore blocked app \(ref.appName)")
        }
        return state.withLock { s in
          s.restoreFrameCalls.append((ref, target))
          // Strictly honor saved undo identity; never guess another window if closed.
          guard s.undoIDs.contains(ref),
            var list = s.windowsByApp[ref.appName],
            let index = list.firstIndex(where: { $0.ref == ref })
          else {
            s.undoIDs.remove(ref)
            return .vanished
          }
          let old = list[index]
          list[index] = WindowSnapshot(
            ref: old.ref, frame: target, isMinimized: old.isMinimized,
            isFullScreen: old.isFullScreen, minimumSize: old.minimumSize)
          s.windowsByApp[ref.appName] = list
          return .moved(target)
        }
      }

      func raiseAndFocus(_ refs: [WindowRef], focusLast: WindowRef?) async {
        state.withLock { s in
          s.raised = refs
          s.focused = focusLast
        }
      }
    }

    private static func check(_ condition: Bool, _ message: String) {
      if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
      }
    }

    static func runChecks() async {
      // 1. Parallel placement of 3 open windows + focus on last named + undo restore
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        let safari = WindowRef(pid: 2, appName: "Safari", windowID: 2)
        let calendar = WindowRef(pid: 3, appName: "Calendar", windowID: 3)
        state.withLock { s in
          s.apps = ["notes": "Notes", "safari": "Safari", "calendar": "Calendar"]
          s.running = ["Notes", "Safari", "Calendar"]
          s.slowApps = ["Notes", "Safari", "Calendar"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 10, y: 40, width: 500, height: 400))],
            "Safari": [WindowSnapshot(ref: safari, frame: CGRect(x: 20, y: 50, width: 600, height: 500))],
            "Calendar": [WindowSnapshot(ref: calendar, frame: CGRect(x: 30, y: 60, width: 700, height: 600))],
          ]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Notes", place: .leftThird),
          WindowPlacement(app: "Safari", place: .middleThird),
          WindowPlacement(app: "Calendar", place: .rightThird),
        ]))
        check(result.isDone, "parallel 3 windows succeeds: \(result.text)")
        check(state.withLock { $0.maxParallelSlow } >= 2, "distinct apps move concurrently")
        check(state.withLock { $0.focused } == calendar, "last named app gets focus")

        let restored = await arranger.restore()
        check(restored.isDone, "restore succeeds: \(restored.text)")
        check(
          state.withLock { $0.windowsByApp["Notes"]?[0].frame } == CGRect(x: 10, y: 40, width: 500, height: 400),
          "Notes restored")
        check(!arranger.hasUndo, "undo cleared after restore")
      }

      // 2. Blocked app is never opened, read or moved; other window still placed
      do {
        let state = FakeState()
        let safari = WindowRef(pid: 2, appName: "Safari", windowID: 2)
        state.withLock { s in
          s.apps = ["terminal": "Terminal", "safari": "Safari"]
          s.running = ["Safari"]
          s.windowsByApp = [
            "Safari": [WindowSnapshot(ref: safari, frame: CGRect(x: 0, y: 25, width: 600, height: 600))],
          ]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Terminal", place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ]))
        check(!result.isDone, "partial when blocked app requested")
        check(result.text.contains("Terminal is off limits"), "reports blocked app: \(result.text)")
        check(state.withLock { !$0.openedApps.contains("Terminal") }, "never opens blocked app")
        check(state.withLock { !$0.readApps.contains("Terminal") }, "never reads blocked app")
        check(state.withLock { $0.focused } == safari, "still focuses allowed placed app")
      }

      // 3. Minimized timeout honesty + full screen wait + unmovable window failure
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        let safari = WindowRef(pid: 2, appName: "Safari", windowID: 2)
        let mail = WindowRef(pid: 3, appName: "Mail", windowID: 3)
        let clock = FakeClock()
        state.withLock { s in
          s.apps = ["notes": "Notes", "safari": "Safari", "mail": "Mail"]
          s.running = ["Notes", "Safari", "Mail"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 0, y: 25, width: 500, height: 500), isMinimized: true)],
            "Safari": [WindowSnapshot(ref: safari, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isFullScreen: true)],
            "Mail": [WindowSnapshot(ref: mail, frame: CGRect(x: 20, y: 40, width: 900, height: 600))],
          ]
          s.stayMinimized = ["Notes"]
          s.exitFullScreenSucceeds = ["Safari"]
          s.exitFullScreenReadsBeforeDone = ["Safari": 2]
          s.refusedApps = ["Mail"]
        }
        let arranger = WindowArranger(
          system: FakeWindowSystem(state),
          sleeper: { d in clock.advance(d) },
          clock: { clock.now })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Notes", place: .leftThird),
          WindowPlacement(app: "Safari", place: .middleThird),
          WindowPlacement(app: "Mail", place: .rightThird),
        ]))
        check(!result.isDone, "reports failures honestly: \(result.text)")
        check(state.withLock { $0.unminimized.contains(notes) }, "tried to restore minimized Notes")
        check(result.text.contains("Notes could not be opened"), "stuck minimized is not moved blindly: \(result.text)")
        check(state.withLock { !$0.setFrameCalls.contains { $0.ref == notes } }, "did not move still-minimized window")
        check(state.withLock { $0.exitedFullScreen.contains(safari) }, "full screen exited")
        let mailCalls = state.withLock { $0.setFrameCalls.filter { $0.ref == mail }.count }
        check(mailCalls == 2, "retried once on unmovable window (got \(mailCalls))")
        check(result.text.contains("Mail did not move"), "mentions Mail did not move: \(result.text)")
      }

      // 4. Hidden minimum width reflow (both narrower-neighbours and overlap)
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        let music = WindowRef(pid: 2, appName: "Music", windowID: 2)
        state.withLock { s in
          s.apps = ["notes": "Notes", "music": "Music"]
          s.running = ["Notes", "Music"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 0, y: 25, width: 700, height: 600))],
            "Music": [WindowSnapshot(ref: music, frame: CGRect(x: 200, y: 50, width: 900, height: 600))],
          ]
          s.minEnforcedWidth = ["Music": 900]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Notes", place: .left),
          WindowPlacement(app: "Music", place: .right),
        ]))
        check(result.isDone, "reflow succeeds honestly: \(result.text)")
        check(result.text.contains("Music needs more room"), "mentions Music needs more room: \(result.text)")
        let musicFrame = state.withLock { $0.windowsByApp["Music"]![0].frame }
        let notesFrame = state.withLock { $0.windowsByApp["Notes"]![0].frame }
        check(musicFrame.maxX == 1440 && musicFrame.width == 900, "Music stays inside right edge: \(musicFrame)")
        check(notesFrame.minX == 0 && notesFrame.width == 540, "Notes shrinks to share the rest: \(notesFrame)")
      }
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        let music = WindowRef(pid: 2, appName: "Music", windowID: 2)
        state.withLock { s in
          s.apps = ["notes": "Notes", "music": "Music"]
          s.running = ["Notes", "Music"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 0, y: 25, width: 900, height: 600))],
            "Music": [WindowSnapshot(ref: music, frame: CGRect(x: 200, y: 50, width: 900, height: 600))],
          ]
          s.minEnforcedWidth = ["Notes": 850, "Music": 850]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Notes", place: .left),
          WindowPlacement(app: "Music", place: .right),
        ]))
        check(result.isDone, "overlap reflow succeeds honestly: \(result.text)")
        check(result.text.contains("overlaps a little"), "mentions overlap honestly: \(result.text)")
        let musicFrame = state.withLock { $0.windowsByApp["Music"]![0].frame }
        let notesFrame = state.withLock { $0.windowsByApp["Notes"]![0].frame }
        check(notesFrame.minX == 0 && musicFrame.maxX == 1440, "both keep their sides inside screen")
      }

      // 5. Partial move refused (size ok, origin refused) & partial resize refused (origin ok, size refused)
      do {
        let state = FakeState()
        let safari = WindowRef(pid: 2, appName: "Safari", windowID: 2)
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        state.withLock { s in
          s.apps = ["safari": "Safari", "notes": "Notes"]
          s.running = ["Safari", "Notes"]
          s.windowsByApp = [
            "Safari": [WindowSnapshot(ref: safari, frame: CGRect(x: 50, y: 100, width: 500, height: 400))],
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 60, y: 100, width: 900, height: 400))],
          ]
          s.refusePositionApps = ["Safari"]
          s.refuseResizeApps = ["Notes"]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Safari", place: .right),
          WindowPlacement(app: "Notes", place: .left),
        ]))
        check(!result.isDone, "partial move/resize is NOT done: \(result.text)")
        check(result.text.contains("Safari could not be moved there"), "reports refused move honestly: \(result.text)")
        check(arranger.hasUndo, "keeps undo frames for partially moved windows")
      }

      // 6. Front window captured BEFORE opening another app + real identity dedupe + front-only avoids scanning all
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 101)
        let newSafari = WindowRef(pid: 501, appName: "Safari", windowID: 501)
        state.withLock { s in
          s.apps = ["notes": "Notes", "safari": "Safari"]
          s.running = ["Notes"]
          s.frontmost = ("Notes", "com.apple.Notes")
          s.frontmostWindowOverride = WindowSnapshot(ref: notes, frame: CGRect(x: 20, y: 50, width: 600, height: 500))
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 20, y: 50, width: 600, height: 500))],
          ]
          s.switchFrontOnOpenTo = WindowSnapshot(ref: newSafari, frame: CGRect(x: 100, y: 100, width: 600, height: 500))
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: nil, place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ]))
        check(result.isDone, "front + closed app succeeds: \(result.text)")
        check(state.withLock { $0.visibleAllCalls == 0 }, "did not scan all visible apps for front window")
        let movedNotes = state.withLock { $0.setFrameCalls.contains { $0.ref == notes && $0.target.minX == 0 } }
        let movedSafari = state.withLock { $0.setFrameCalls.contains { $0.ref.appName == "Safari" && $0.target.maxX == 1440 } }
        check(movedNotes && movedSafari, "kept original front window even after Safari opened")

        // Same real window named via front and app name (different WindowRef titles, same windowID)
        let state2 = FakeState()
        let frontSafari = WindowRef(pid: 2, appName: "Safari", windowIndex: 0, title: "Old", windowID: 222)
        let namedSafari = WindowRef(pid: 2, appName: "Safari", windowIndex: 0, title: "New", windowID: 222)
        state2.withLock { s in
          s.apps = ["safari": "Safari"]
          s.running = ["Safari"]
          s.frontmost = ("Safari", "com.apple.Safari")
          s.frontmostWindowOverride = WindowSnapshot(ref: frontSafari, frame: CGRect(x: 0, y: 25, width: 700, height: 600))
          s.windowsByApp = [
            "Safari": [WindowSnapshot(ref: namedSafari, frame: CGRect(x: 0, y: 25, width: 700, height: 600))],
          ]
        }
        let arranger2 = WindowArranger(system: FakeWindowSystem(state2), sleeper: { _ in })
        let dedupeResult = await arranger2.arrange(.these([
          WindowPlacement(app: nil, place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ]))
        check(!dedupeResult.isDone, "does not move the same real window twice: \(dedupeResult.text)")
        check(state2.withLock { $0.setFrameCalls.count == 1 }, "moved Safari only once")
      }

      // 7. Original window closed before undo refuses instead of guessing another window with same title
      do {
        let state = FakeState()
        let original = WindowRef(pid: 1, appName: "Notes", windowIndex: 0, title: "Untitled", windowID: 11)
        let replacement = WindowRef(pid: 1, appName: "Notes", windowIndex: 0, title: "Untitled", windowID: 12)
        state.withLock { s in
          s.apps = ["notes": "Notes"]
          s.running = ["Notes"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: original, frame: CGRect(x: 10, y: 40, width: 500, height: 400))],
          ]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let placed = await arranger.arrange(.these([WindowPlacement(app: "Notes", place: .left)]))
        check(placed.isDone, "initial move succeeds")

        // A failing arrangement must NOT erase the undo identity.
        state.withLock { $0.apps["missing"] = nil }
        let failed = await arranger.arrange(.these([WindowPlacement(app: "MissingApp", place: .right)]))
        check(!failed.isDone && arranger.hasUndo, "failed arrangement keeps undo")

        // Original window closes and another window with the same title takes index 0.
        state.withLock { s in
          s.windowsByApp["Notes"] = [
            WindowSnapshot(ref: replacement, frame: CGRect(x: 500, y: 100, width: 400, height: 400))
          ]
        }
        let restored = await arranger.restore()
        check(!restored.isDone, "undo refuses when original element is gone: \(restored.text)")
        check(restored.text.contains("closed before restoring"), "honest undo failure: \(restored.text)")
        check(
          state.withLock { $0.windowsByApp["Notes"]![0].frame } == CGRect(x: 500, y: 100, width: 400, height: 400),
          "did not touch the replacement window")
      }

      // "This window" is the one with the cursor, then the main one, and never one in the Dock.
      do {
        func pick(_ focused: Int?, _ main: Int?, _ listed: [Int], minimized: Set<Int> = [], away: Set<Int> = []) -> Int? {
          SystemWindowBackend.pickFrontmostWindow(
            focused: focused, main: main, listed: listed, isUsable: { !minimized.contains($0) },
            isOnDisplay: { !away.contains($0) })
        }
        check(pick(2, 1, [1, 2]) == 2 && pick(nil, 1, [2, 1]) == 1, "focused before main")
        check(pick(2, 1, [1, 2, 3], minimized: [1, 2]) == 3, "not a minimized one")
        check(pick(nil, nil, [1, 2], away: [1]) == 2, "the one on this screen")
        check(pick(nil, 1, [1, 2], away: [1]) == 2, "no main window of another screen")
        check(pick(nil, nil, [1], minimized: [1]) == nil && pick(nil, nil, [1], away: [1]) == nil, "else none")
        let start = ContinuousClock.now
        var reads = 0
        let read = SystemWindowBackend.readItemsUntilDeadline(
          Array(0..<100), deadline: start + .seconds(1), clock: { start + .milliseconds(400 * reads) },
          transform: { reads += 1; return $1 })
        check(read.count == 3, "stops reading windows at the deadline, read \(read.count)")
      }

      // 8. Overlapping orders serialize + hung app does not stall parallel peer
      do {
        let state = FakeState()
        let notes = WindowRef(pid: 1, appName: "Notes", windowID: 1)
        let safari = WindowRef(pid: 2, appName: "Safari", windowID: 2)
        state.withLock { s in
          s.apps = ["notes": "Notes", "safari": "Safari", "hungapp": "HungApp"]
          s.running = ["Notes", "Safari", "HungApp"]
          s.slowApps = ["Notes"]
          s.hungApps = ["HungApp"]
          s.windowsByApp = [
            "Notes": [WindowSnapshot(ref: notes, frame: CGRect(x: 10, y: 40, width: 500, height: 400))],
            "Safari": [WindowSnapshot(ref: safari, frame: CGRect(x: 20, y: 50, width: 600, height: 500))],
          ]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        async let first = arranger.arrange(.these([WindowPlacement(app: "Notes", place: .left)]))
        async let second = arranger.arrange(.these([WindowPlacement(app: "Safari", place: .right)]))
        let (r1, r2) = await (first, second)
        check(state.withLock { $0.maxInFlightSetFrame } == 1, "overlapping orders never overlap setFrame")
        check(r1.isDone && r2.isDone, "both overlapping orders are carried out: \(r1.text) / \(r2.text)")
        check(arranger.hasUndo, "undo reflects last completed move")

        let hungClock = FakeClock()
        let hungArranger = WindowArranger(
          system: FakeWindowSystem(state),
          launchTimeout: .milliseconds(120),
          launchPoll: .milliseconds(40),
          arrangementTimeout: .milliseconds(500),
          sleeper: { d in hungClock.advance(d) },
          clock: { hungClock.now })
        let hungResult = await hungArranger.arrange(.these([
          WindowPlacement(app: "HungApp", place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ]))
        check(!hungResult.isDone, "hung app reports partial failure: \(hungResult.text)")
        check(
          state.withLock { $0.setFrameCalls.contains { $0.ref == safari } },
          "parallel peer Safari still placed despite hung app")
      }

      // 9. Running app with zero windows triggers openApp + .all caps at 9 and skips blocked
      do {
        let state = FakeState()
        state.withLock { s in
          s.apps = ["notes": "Notes"]
          s.running = ["Notes"]
          s.windowsByApp = ["Notes": []]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let openResult = await arranger.arrange(.these([WindowPlacement(app: "Notes", place: .left)]))
        check(openResult.isDone && state.withLock { $0.openedApps.contains("Notes") }, "windowless running app opened")

        let blocked = WindowRef(pid: 99, appName: "Terminal", bundleID: "com.apple.Terminal", windowID: 99)
        var list = [WindowSnapshot(ref: blocked, frame: CGRect(x: 0, y: 25, width: 800, height: 600))]
        for i in 0..<11 {
          let ref = WindowRef(pid: pid_t(200 + i), appName: "App\(i)", windowID: CGWindowID(200 + i))
          list.append(WindowSnapshot(ref: ref, frame: CGRect(x: 0, y: 25, width: 400, height: 400)))
        }
        let finalList = list
        state.withLock { s in
          s.setFrameCalls.removeAll()
          s.visibleAll = finalList
        }
        let allResult = await arranger.arrange(.all(.grid))
        check(allResult.isDone, ".all grid succeeds: \(allResult.text)")
        check(state.withLock { $0.setFrameCalls.count == 9 }, ".all caps at 9")
        check(state.withLock { !$0.setFrameCalls.contains { $0.ref == blocked } }, ".all skips blocked")
      }

      // 10. Vanished window while moving + two windows of same app
      do {
        let state = FakeState()
        let win1 = WindowRef(pid: 10, appName: "Safari", windowIndex: 0, title: "Docs", windowID: 1001)
        let win2 = WindowRef(pid: 10, appName: "Safari", windowIndex: 1, title: "Inbox", windowID: 1002)
        let preview = WindowRef(pid: 20, appName: "Preview", windowID: 2001)
        state.withLock { s in
          s.apps = ["safari": "Safari", "preview": "Preview", "notes": "Notes"]
          s.running = ["Safari", "Preview"]
          s.windowsByApp = [
            "Safari": [
              WindowSnapshot(ref: win1, frame: CGRect(x: 0, y: 25, width: 600, height: 600)),
              WindowSnapshot(ref: win2, frame: CGRect(x: 100, y: 25, width: 600, height: 600)),
            ],
            "Preview": [WindowSnapshot(ref: preview, frame: CGRect(x: 50, y: 50, width: 500, height: 500))],
          ]
          s.vanishOnMove = ["Preview"]
        }
        let arranger = WindowArranger(system: FakeWindowSystem(state), sleeper: { _ in })
        let result = await arranger.arrange(.these([
          WindowPlacement(app: "Safari", window: "Docs", place: .left),
          WindowPlacement(app: "Safari", window: "Inbox", place: .right),
          WindowPlacement(app: "Preview", place: .topLeft),
          WindowPlacement(app: "Notes", place: .bottomRight),
        ]))
        check(!result.isDone, "partial when Preview vanishes")
        check(state.withLock { $0.openedApps.contains("Notes") }, "opens closed allowed app")
        check(result.text.contains("Preview closed"), "reports vanished window: \(result.text)")
        let safariPlaced = state.withLock { $0.setFrameCalls.filter { $0.ref.appName == "Safari" }.map(\.ref) }
        check(safariPlaced.contains(win1) && safariPlaced.contains(win2), "places both Safari windows")
      }

      print("WindowSmoke passed all 10 checks.")
    }
  }
#endif
